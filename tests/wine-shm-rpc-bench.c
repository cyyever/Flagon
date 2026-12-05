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

    /* 3d. Hardlink FILE_FLAG_DELETE_ON_CLOSE safety check (guards F_GETPATH nlink<=1) */
    {
        const WCHAR *hl_orig = L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\hl_orig.txt";
        const WCHAR *hl_link = L"C:\\flagon_bench_d1\\d2\\d3\\d4\\d5\\hl_link.txt";
        DeleteFileW(hl_orig);
        DeleteFileW(hl_link);
        HANDLE ho = CreateFileW(hl_orig, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (ho == INVALID_HANDLE_VALUE) { printf("FAIL create hl_orig err=%lu\n", GetLastError()); return 1; }
        DWORD w = 0;
        const char hl_payload[] = "keep-orig-intact";
        WriteFile(ho, hl_payload, sizeof(hl_payload), &w, NULL);
        CloseHandle(ho);

        if (!CreateHardLinkW(hl_link, hl_orig, NULL))
        {
            printf("FAIL CreateHardLinkW err=%lu\n", GetLastError());
            DeleteFileW(hl_orig);
            return 1;
        }

        /* Open hl_link with FILE_FLAG_DELETE_ON_CLOSE and close it: ONLY hl_link may be removed */
        HANDLE hd = CreateFileW(hl_link, GENERIC_READ | DELETE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                NULL, OPEN_EXISTING, FILE_FLAG_DELETE_ON_CLOSE, NULL);
        if (hd == INVALID_HANDLE_VALUE)
        {
            printf("FAIL open hl_link DELETE_ON_CLOSE err=%lu\n", GetLastError());
            DeleteFileW(hl_link);
            DeleteFileW(hl_orig);
            return 1;
        }
        CloseHandle(hd);

        if (GetFileAttributesW(hl_link) != INVALID_FILE_ATTRIBUTES)
        {
            printf("FAIL hl_link still exists after DELETE_ON_CLOSE\n");
            DeleteFileW(hl_link);
            DeleteFileW(hl_orig);
            return 1;
        }
        HANDLE hv = CreateFileW(hl_orig, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hv == INVALID_HANDLE_VALUE)
        {
            printf("FAIL hl_orig was wrongly deleted! (hardlink F_GETPATH bug)\n");
            return 1;
        }
        char vbuf[64] = {0};
        DWORD vr = 0;
        ReadFile(hv, vbuf, sizeof(vbuf), &vr, NULL);
        CloseHandle(hv);
        if (vr != sizeof(hl_payload) || memcmp(vbuf, hl_payload, sizeof(hl_payload)) != 0)
        {
            printf("FAIL hl_orig content corrupted\n");
            DeleteFileW(hl_orig);
            return 1;
        }

        /* Benchmark open+close on single-link existing file (exercises F_GETPATH) */
        const int OPEN_N = 4000;
        t0 = now_us();
        for (int i = 0; i < OPEN_N; i++)
        {
            HANDLE h = CreateFileW(hl_orig, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
            if (h == INVALID_HANDLE_VALUE) { printf("FAIL CreateFileW bench at %d\n", i); return 1; }
            CloseHandle(h);
        }
        t1 = now_us();
        printf("  %-36s %8.2f ms  (%5.2f us/op,   %6.1f k/s)\n",
               "1T CreateFileW+Close exist (4k)", (double)(t1 - t0) / 1000.0,
               (double)(t1 - t0) / (double)OPEN_N, (double)OPEN_N / ((double)(t1 - t0) / 1000.0));

        /* Benchmark GetFileAttributesW on existing file (exercises coalesced listxattr) */
        t0 = now_us();
        for (int i = 0; i < N; i++)
        {
            DWORD a = GetFileAttributesW(hl_orig);
            if (a == INVALID_FILE_ATTRIBUTES || (a & FILE_ATTRIBUTE_DIRECTORY))
            {
                printf("FAIL GetFileAttributesW exist at %d\n", i);
                return 1;
            }
        }
        t1 = now_us();
        printf("  %-36s %8.2f ms  (%5.2f us/call, %6.1f k/s)\n",
               "1T GetFileAttributesW exist (20k)", (double)(t1 - t0) / 1000.0,
               (double)(t1 - t0) / (double)N, (double)N / ((double)(t1 - t0) / 1000.0));
        DeleteFileW(hl_orig);
        printf("  Hardlink DELETE_ON_CLOSE safety: PASS\n");
    }

    /* 3e. Directory enumeration (getattrlistbulk + xattr fidelity + benchmark) */
    {
        const WCHAR *scan_dir = L"C:\\flagon_bench_d1\\scan_dir";
        const WCHAR *scan_sub = L"C:\\flagon_bench_d1\\scan_dir\\sub_dir";
        const WCHAR *ro_file  = L"C:\\flagon_bench_d1\\scan_dir\\readonly_item.bin";
        const WCHAR *hid_file = L"C:\\flagon_bench_d1\\scan_dir\\hidden_item.bin";
        const WCHAR *dot_file = L"C:\\flagon_bench_d1\\scan_dir\\.dot_hidden";
        CreateDirectoryW(scan_dir, NULL);
        CreateDirectoryW(scan_sub, NULL);

        /* Create special-attribute test files */
        SetFileAttributesW(ro_file, FILE_ATTRIBUTE_NORMAL);
        HANDLE hro = CreateFileW(ro_file, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hro == INVALID_HANDLE_VALUE) { printf("FAIL create ro_file\n"); return 1; }
        DWORD w = 0;
        BYTE payload13[13] = {1,2,3,4,5,6,7,8,9,10,11,12,13};
        WriteFile(hro, payload13, sizeof(payload13), &w, NULL);
        CloseHandle(hro);
        if (!SetFileAttributesW(ro_file, FILE_ATTRIBUTE_READONLY))
        {
            printf("FAIL SetFileAttributesW READONLY err=%lu\n", GetLastError());
            return 1;
        }

        HANDLE hhid = CreateFileW(hid_file, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hhid == INVALID_HANDLE_VALUE) { printf("FAIL create hid_file\n"); return 1; }
        WriteFile(hhid, payload13, 5, &w, NULL);
        CloseHandle(hhid);
        if (!SetFileAttributesW(hid_file, FILE_ATTRIBUTE_HIDDEN))
        {
            printf("FAIL SetFileAttributesW HIDDEN err=%lu\n", GetLastError());
            return 1;
        }

        HANDLE hdot = CreateFileW(dot_file, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hdot == INVALID_HANDLE_VALUE) { printf("FAIL create dot_file\n"); return 1; }
        CloseHandle(hdot);

        /* Populate 300 regular files for bulk scan benchmark */
        const int DIR_FILES = 300;
        WCHAR fpath[MAX_PATH];
        for (int i = 0; i < DIR_FILES; i++)
        {
            swprintf(fpath, MAX_PATH, L"%ls\\asset_%04d.dat", scan_dir, i);
            HANDLE hf2 = CreateFileW(fpath, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
            if (hf2 == INVALID_HANDLE_VALUE) { printf("FAIL create scan file %d\n", i); return 1; }
            WriteFile(hf2, payload13, sizeof(payload13), &w, NULL);
            CloseHandle(hf2);
        }

        /* Verify FindFirstFileW / FindNextFileW fidelity */
        WIN32_FIND_DATAW fd;
        HANDLE hfind = FindFirstFileW(L"C:\\flagon_bench_d1\\scan_dir\\*", &fd);
        if (hfind == INVALID_HANDLE_VALUE) { printf("FAIL FindFirstFileW err=%lu\n", GetLastError()); return 1; }
        int total_seen = 0, saw_sub = 0, saw_ro = 0, saw_hid = 0, saw_dot = 0, saw_reg = 0;
        do
        {
            total_seen++;
            if (wcscmp(fd.cFileName, L"sub_dir") == 0)
            {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY))
                { printf("FAIL sub_dir missing DIRECTORY attr=%#lx\n", fd.dwFileAttributes); return 1; }
                saw_sub = 1;
            }
            else if (wcscmp(fd.cFileName, L"readonly_item.bin") == 0)
            {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_READONLY) || fd.nFileSizeLow != 13 ||
                    (fd.ftLastWriteTime.dwLowDateTime == 0 && fd.ftLastWriteTime.dwHighDateTime == 0))
                { printf("FAIL ro_file attr=%#lx size=%lu\n", fd.dwFileAttributes, fd.nFileSizeLow); return 1; }
                saw_ro = 1;
            }
            else if (wcscmp(fd.cFileName, L"hidden_item.bin") == 0)
            {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_HIDDEN) || fd.nFileSizeLow != 5)
                { printf("FAIL hid_file attr=%#lx size=%lu\n", fd.dwFileAttributes, fd.nFileSizeLow); return 1; }
                saw_hid = 1;
            }
            else if (wcscmp(fd.cFileName, L".dot_hidden") == 0)
            {
                /* CreateFileW(..., FILE_ATTRIBUTE_NORMAL) explicitly writes DOSATTRIB=0x0,
                 * so verify FindFirstFileW matches GetFileAttributesW and size==0. */
                if (fd.nFileSizeLow != 0 || fd.dwFileAttributes != GetFileAttributesW(dot_file))
                { printf("FAIL dot_file attr=%#lx expected=%#lx size=%lu\n",
                         fd.dwFileAttributes, GetFileAttributesW(dot_file), fd.nFileSizeLow); return 1; }
                saw_dot = 1;
            }
            else if (wcsncmp(fd.cFileName, L"asset_", 6) == 0)
            {
                if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || fd.nFileSizeLow != 13)
                { printf("FAIL asset attr=%#lx size=%lu\n", fd.dwFileAttributes, fd.nFileSizeLow); return 1; }
                saw_reg++;
            }
        } while (FindNextFileW(hfind, &fd));
        FindClose(hfind);

        if (!saw_sub || !saw_ro || !saw_hid || !saw_dot || saw_reg != DIR_FILES)
        {
            printf("FAIL dir scan mismatch sub=%d ro=%d hid=%d dot=%d reg=%d (total=%d)\n",
                   saw_sub, saw_ro, saw_hid, saw_dot, saw_reg, total_seen);
            return 1;
        }
        /* Verify GetFileAttributesW on hidden & readonly files too (xattr_query_info parity) */
        DWORD ga_hid = GetFileAttributesW(hid_file);
        DWORD ga_ro  = GetFileAttributesW(ro_file);
        if (ga_hid == INVALID_FILE_ATTRIBUTES || !(ga_hid & FILE_ATTRIBUTE_HIDDEN) ||
            ga_ro == INVALID_FILE_ATTRIBUTES || !(ga_ro & FILE_ATTRIBUTE_READONLY))
        {
            printf("FAIL GetFileAttributesW xattr parity hid=%#lx ro=%#lx\n", ga_hid, ga_ro);
            return 1;
        }

        /* Benchmark 30 full directory scans (~306 entries each = ~9,180 entries) */
        const int SCAN_ITERS = 30;
        t0 = now_us();
        for (int it = 0; it < SCAN_ITERS; it++)
        {
            HANDLE hf_b = FindFirstFileW(L"C:\\flagon_bench_d1\\scan_dir\\*", &fd);
            if (hf_b == INVALID_HANDLE_VALUE) { printf("FAIL FindFirstFileW bench\n"); return 1; }
            int cnt = 0;
            do { cnt++; } while (FindNextFileW(hf_b, &fd));
            FindClose(hf_b);
            if (cnt != total_seen) { printf("FAIL scan count drift %d != %d\n", cnt, total_seen); return 1; }
        }
        t1 = now_us();
        printf("  %-36s %8.2f ms  (%5.2f ms/scan, %5.1f kent/s)\n",
               "1T FindFirst/Next (306x30)", (double)(t1 - t0) / 1000.0,
               (double)(t1 - t0) / (SCAN_ITERS * 1000.0),
               (double)(SCAN_ITERS * total_seen) / ((double)(t1 - t0) / 1000.0));
        printf("  Dir getattrlistbulk/xattr/RO/Hidden: PASS\n");

        /* Cleanup */
        SetFileAttributesW(ro_file, FILE_ATTRIBUTE_NORMAL);
        DeleteFileW(ro_file);
        DeleteFileW(hid_file);
        DeleteFileW(dot_file);
        for (int i = 0; i < DIR_FILES; i++)
        {
            swprintf(fpath, MAX_PATH, L"%ls\\asset_%04d.dat", scan_dir, i);
            DeleteFileW(fpath);
        }
        RemoveDirectoryW(scan_sub);
        RemoveDirectoryW(scan_dir);
    }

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
