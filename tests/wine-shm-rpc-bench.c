/*
 * tests/wine-shm-rpc-bench.c — End-to-end Win32 benchmark & correctness test
 * for Wine's wineserver RPC transport (WINESHMRPC=0 pipe vs WINESHMRPC=1 macOS
 * SHM + os_sync_wait_on_address ulock + EVFILT_MACHPORT).
 */
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static uint64_t now_us(void)
{
    LARGE_INTEGER f, t;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&t);
    return (uint64_t)(t.QuadPart * 1000000ULL / f.QuadPart);
}

typedef struct {
    int iters;
    int mode; /* 0 = CreateEvent+CloseHandle, 1 = RegQueryValueExW */
    HKEY key;
} worker_arg_t;

static DWORD WINAPI worker_thread(LPVOID param)
{
    worker_arg_t *arg = (worker_arg_t *)param;
    if (arg->mode == 0)
    {
        for (int i = 0; i < arg->iters; i++)
        {
            HANDLE ev = CreateEventW(NULL, FALSE, FALSE, NULL);
            if (!ev) return 1;
            CloseHandle(ev);
        }
    }
    else
    {
        WCHAR buf[128];
        for (int i = 0; i < arg->iters; i++)
        {
            DWORD sz = sizeof(buf), type = 0;
            if (RegQueryValueExW(arg->key, L"TestKey", NULL, &type, (BYTE *)buf, &sz) != ERROR_SUCCESS)
                return 2;
        }
    }
    return 0;
}

static int run_mt_bench(int nthreads, int iters_per_thread, int mode, HKEY key, const char *label, int rpcs_per_iter)
{
    HANDLE th[16];
    worker_arg_t args[16];
    uint64_t t0 = now_us();
    for (int i = 0; i < nthreads; i++)
    {
        args[i].iters = iters_per_thread;
        args[i].mode = mode;
        args[i].key = key;
        th[i] = CreateThread(NULL, 0, worker_thread, &args[i], 0, NULL);
        if (!th[i]) { printf("FAIL CreateThread %d\n", i); return 1; }
    }
    WaitForMultipleObjects(nthreads, th, TRUE, INFINITE);
    uint64_t t1 = now_us();
    for (int i = 0; i < nthreads; i++)
    {
        DWORD code = 99;
        GetExitCodeThread(th[i], &code);
        CloseHandle(th[i]);
        if (code != 0) { printf("FAIL %s worker %d code=%lu\n", label, i, code); return 1; }
    }
    double total_rpcs = (double)nthreads * iters_per_thread * rpcs_per_iter;
    double elapsed_ms = (double)(t1 - t0) / 1000.0;
    printf("  %-36s %8.2f ms  (%5.2f us/RPC, %7.1f kRPC/s)\n",
           label, elapsed_ms, (double)(t1 - t0) / total_rpcs, total_rpcs / (elapsed_ms));
    return 0;
}

int main(void)
{
    const int N = 20000;
    uint64_t t0, t1;

    /* 1. Handle create/close */
    t0 = now_us();
    for (int i = 0; i < N; i++)
    {
        HANDLE ev = CreateEventW(NULL, FALSE, FALSE, NULL);
        if (!ev) { printf("FAIL CreateEventW\n"); return 1; }
        CloseHandle(ev);
    }
    t1 = now_us();
    printf("  %-36s %8.2f ms  (%5.2f us/RPC, %7.1f kRPC/s)\n",
           "1T CreateEvent+CloseHandle (40k)", (double)(t1 - t0) / 1000.0,
           (double)(t1 - t0) / (N * 2.0), (N * 2.0) / ((double)(t1 - t0) / 1000.0));

    /* 2. Variable-length request + reply (Registry query) */
    HKEY key = NULL;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, L"Software\\FlagonShmRpcBench", 0, NULL, 0,
                        KEY_ALL_ACCESS, NULL, &key, NULL) != ERROR_SUCCESS)
    {
        printf("FAIL RegCreateKeyExW\n");
        return 1;
    }
    const WCHAR val[] = L"HelloMacOSShmRpcBenchmark";
    RegSetValueExW(key, L"TestKey", 0, REG_SZ, (const BYTE *)val, sizeof(val));
    WCHAR buf[128];
    t0 = now_us();
    for (int i = 0; i < N; i++)
    {
        DWORD sz = sizeof(buf), type = 0;
        if (RegQueryValueExW(key, L"TestKey", NULL, &type, (BYTE *)buf, &sz) != ERROR_SUCCESS)
        {
            printf("FAIL RegQueryValueExW at %d\n", i);
            return 1;
        }
    }
    t1 = now_us();
    printf("  %-36s %8.2f ms  (%5.2f us/RPC, %7.1f kRPC/s)\n",
           "1T RegQueryValueExW (20k)", (double)(t1 - t0) / 1000.0,
           (double)(t1 - t0) / (double)N, (double)N / ((double)(t1 - t0) / 1000.0));

    /* 3. Win32 window property IPC (NtUserGetProp -> wineserver) */
    HWND hwnd = CreateWindowExW(0, L"STATIC", L"bench", 0, 0, 0, 10, 10, NULL, NULL, NULL, NULL);
    if (!hwnd) { printf("FAIL CreateWindowExW\n"); return 1; }
    SetPropW(hwnd, L"FlagonBenchProp", (HANDLE)(INT_PTR)0x1234);
    t0 = now_us();
    for (int i = 0; i < N; i++)
    {
        if (GetPropW(hwnd, L"FlagonBenchProp") != (HANDLE)(INT_PTR)0x1234)
        {
            printf("FAIL GetPropW mismatch at %d\n", i);
            return 1;
        }
    }
    t1 = now_us();
    printf("  %-36s %8.2f ms  (%5.2f us/RPC, %7.1f kRPC/s)\n",
           "1T GetPropW (20k)", (double)(t1 - t0) / 1000.0,
           (double)(t1 - t0) / (double)N, (double)N / ((double)(t1 - t0) / 1000.0));
    DestroyWindow(hwnd);

    /* 3b. GetCursorPos (winemac.drv CGEventGetLocation vs OnMainThread) */
    POINT pt;
    t0 = now_us();
    for (int i = 0; i < N; i++)
    {
        if (!GetCursorPos(&pt))
        {
            printf("FAIL GetCursorPos at %d\n", i);
            return 1;
        }
    }
    t1 = now_us();
    printf("  %-36s %8.2f ms  (%5.2f us/call, %6.1f k/s)\n",
           "1T GetCursorPos (20k)", (double)(t1 - t0) / 1000.0,
           (double)(t1 - t0) / (double)N, (double)N / ((double)(t1 - t0) / 1000.0));

    /* 3c. Deep missing-file probe on APFS (NtQueryFullAttributesFile ENOENT) + correctness tests */
    CreateDirectoryW(L"C:\\flagon_bench_d1", NULL);
    CreateDirectoryW(L"C:\\flagon_bench_d1\\d2", NULL);
    CreateDirectoryW(L"C:\\flagon_bench_d1\\d2\\d3", NULL);
    CreateDirectoryW(L"C:\\flagon_bench_d1\\d2\\d3\\d4", NULL);
    CreateDirectoryW(L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5", NULL);

    /* Correctness 1: missing file in existing dir -> ERROR_FILE_NOT_FOUND */
    SetLastError(0);
    if (GetFileAttributesW(L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\missing_asset.dll") != INVALID_FILE_ATTRIBUTES ||
        GetLastError() != ERROR_FILE_NOT_FOUND)
    {
        printf("FAIL expected ERROR_FILE_NOT_FOUND, got err=%lu\n", GetLastError());
        return 1;
    }

    /* Correctness 2: missing intermediate dir -> ERROR_PATH_NOT_FOUND */
    SetLastError(0);
    if (GetFileAttributesW(L"C:\\flagon_bench_d1\\d2\\no_such_dir\\d4\\missing.dll") != INVALID_FILE_ATTRIBUTES ||
        GetLastError() != ERROR_PATH_NOT_FOUND)
    {
        printf("FAIL expected ERROR_PATH_NOT_FOUND, got err=%lu\n", GetLastError());
        return 1;
    }

    /* Correctness 3: CREATE_NEW (STATUS_NO_SUCH_FILE fast path) + mixed-case read + ERROR_FILE_EXISTS */
    DeleteFileW(L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\mixed_case.txt");
    HANDLE hf = CreateFileW(L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\mixed_case.txt",
                            GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE)
    {
        printf("FAIL CreateFileW CREATE_NEW err=%lu\n", GetLastError());
        return 1;
    }
    DWORD written = 0;
    const char sample_data[] = "APFS-fast-path-ok";
    WriteFile(hf, sample_data, sizeof(sample_data), &written, NULL);
    CloseHandle(hf);

    /* Second CREATE_NEW must fail with ERROR_FILE_EXISTS */
    SetLastError(0);
    HANDLE hf_dup = CreateFileW(L"C:\\flagon_bench_d1\\D2\\d3\\D4\\d5\\MiXeD_CaSe.TxT",
                                GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf_dup != INVALID_HANDLE_VALUE || GetLastError() != ERROR_FILE_EXISTS)
    {
        printf("FAIL CREATE_NEW duplicate expected ERROR_FILE_EXISTS, got err=%lu\n", GetLastError());
        return 1;
    }

    /* Mixed-case OPEN_EXISTING must read exact bytes */
    HANDLE hf_rd = CreateFileW(L"C:\\flagon_bench_d1\\D2\\d3\\D4\\d5\\MiXeD_CaSe.TxT",
                               GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf_rd == INVALID_HANDLE_VALUE)
    {
        printf("FAIL mixed-case OPEN_EXISTING err=%lu\n", GetLastError());
        return 1;
    }
    char rd_buf[64] = {0};
    DWORD rd_len = 0;
    ReadFile(hf_rd, rd_buf, sizeof(rd_buf), &rd_len, NULL);
    CloseHandle(hf_rd);
    if (rd_len != sizeof(sample_data) || memcmp(rd_buf, sample_data, sizeof(sample_data)) != 0)
    {
        printf("FAIL mixed-case content mismatch\n");
        return 1;
    }

    /* Correctness 4: trailing backslash on existing dir */
    DWORD dir_attr = GetFileAttributesW(L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\");
    if (dir_attr == INVALID_FILE_ATTRIBUTES || !(dir_attr & FILE_ATTRIBUTE_DIRECTORY))
    {
        printf("FAIL trailing backslash dir attr=%#lx\n", dir_attr);
        return 1;
    }

    /* Correctness 5: Wine 8.3 short-name lookup (~ at index 4) must still work */
    {
        const WCHAR *long_path = L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\very_long_filename_for_8dot3_test.txt";
        WCHAR short_path[MAX_PATH] = {0};
        HANDLE h83 = CreateFileW(long_path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (h83 == INVALID_HANDLE_VALUE)
        {
            printf("FAIL create 8.3 test file err=%lu\n", GetLastError());
            return 1;
        }
        CloseHandle(h83);
        DWORD slen = GetShortPathNameW(long_path, short_path, MAX_PATH);
        if (!slen || slen >= MAX_PATH || GetFileAttributesW(short_path) == INVALID_FILE_ATTRIBUTES)
        {
            printf("FAIL 8.3 short-name lookup err=%lu\n", GetLastError());
            DeleteFileW(long_path);
            return 1;
        }
        DeleteFileW(long_path);
    }
    DeleteFileW(L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\mixed_case.txt");

    t0 = now_us();
    for (int i = 0; i < N; i++)
    {
        if (GetFileAttributesW(L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\missing_asset.dll") != INVALID_FILE_ATTRIBUTES)
        {
            printf("FAIL missing_asset unexpectedly existed\n");
            return 1;
        }
    }
    t1 = now_us();
    printf("  %-36s %8.2f ms  (%5.2f us/call, %6.1f k/s)\n",
           "1T GetFileAttributesW ENOENT (20k)", (double)(t1 - t0) / 1000.0,
           (double)(t1 - t0) / (double)N, (double)N / ((double)(t1 - t0) / 1000.0));
    printf("  APFS ENOENT/CREATE_NEW/8.3/MixedCase: PASS\n");

    /* 4. Oversized 8KB payload fallback verification */
    BYTE big_in[8192], big_out[8192];
    for (int i = 0; i < (int)sizeof(big_in); i++) big_in[i] = (BYTE)((i * 73 + 19) & 0xFF);
    if (RegSetValueExW(key, L"BigVal", 0, REG_BINARY, big_in, sizeof(big_in)) != ERROR_SUCCESS)
    {
        printf("FAIL RegSetValueExW BigVal\n");
        return 1;
    }
    DWORD bsz = sizeof(big_out), btype = 0;
    if (RegQueryValueExW(key, L"BigVal", NULL, &btype, big_out, &bsz) != ERROR_SUCCESS ||
        bsz != sizeof(big_in) || memcmp(big_in, big_out, sizeof(big_in)) != 0)
    {
        printf("FAIL BigVal 8KB roundtrip\n");
        return 1;
    }

    /* 5. Multi-threaded contention (4T & 8T) */
    if (run_mt_bench(4, 5000, 0, NULL, "4T CreateEvent+CloseHandle (40k)", 2)) return 1;
    if (run_mt_bench(4, 10000, 1, key, "4T RegQueryValueExW (40k)", 1)) return 1;
    if (run_mt_bench(8, 5000, 1, key, "8T RegQueryValueExW (40k)", 1)) return 1;

    RegCloseKey(key);
    printf("  Oversized 8KB fallback: PASS\n");
    return 0;
}
