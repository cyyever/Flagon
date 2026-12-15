/*
 * tests/proton-races-host-test.c
 *
 * Host sanitizer (ASan+UBSan+LSan AND TSan) regression suite directly compiling
 * and stress-testing extracted production code from vendor/proton-wine for
 * Wave 1-3 concurrency fixes:
 *   - H6:     ntdll/thread.c RtlFlsFree / RtlFlsAlloc / RtlProcessFlsData
 *   - H8:     ntdll/unix/virtual.c prefer_native_warn_mutex saturation
 *   - C2:     winecoreaudio.drv/coreaudio.c ca_device_alive_cb vs release
 *   - M9:     winemac.drv/cocoa_app.m cached_using_input_method gen+CAS
 *   - L4:     winemac.drv/dllmain.c quit_callback reentrant quit_reply(FALSE)
 *   - C3/H13: winebus.sys/bus_sdl.c sdl_device_stop vs event thread & haptics
 */

#include <assert.h>
#include <mach/mach.h>
#include <mach/semaphore.h>
#include <os/lock.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* =========================================================================
 * Common Win32 / Wine host doubles
 * ========================================================================= */

typedef int BOOL;
typedef uint8_t BYTE;
typedef uint16_t WCHAR;
typedef uint16_t USHORT;
typedef uint16_t USAGE;
typedef unsigned int UINT;
typedef uint32_t DWORD;
typedef uint32_t ULONG;
typedef int32_t LONG;
typedef int32_t INT32;
typedef uintptr_t ULONG_PTR;
typedef uintptr_t WPARAM;
typedef intptr_t LPARAM;
typedef intptr_t LRESULT;
typedef int32_t NTSTATUS;
typedef void *HANDLE;

#define WINAPI
#define CALLBACK
#define DECLSPEC_HOTPATCH
#define TRUE 1
#define FALSE 0

#define STATUS_SUCCESS              ((NTSTATUS)0x00000000)
#define STATUS_INVALID_PARAMETER    ((NTSTATUS)0xC000000D)
#define STATUS_NO_MEMORY            ((NTSTATUS)0xC0000017)
#define STATUS_NOT_SUPPORTED        ((NTSTATUS)0xC00000BB)
#define STATUS_DEVICE_NOT_CONNECTED ((NTSTATUS)0xC000009D)
#define HEAP_ZERO_MEMORY            0x00000008u

#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
#define CONTAINING_RECORD(addr, type, field) ((type *)((char *)(addr) - offsetof(type, field)))
#define max(a, b) ((a) > (b) ? (a) : (b))

#define TRACE(...) ((void)0)
#define WARN(...)  ((void)0)
#define ERR(...)   ((void)0)
#define FIXME(...) ((void)0)
#define TRACE_(ch) TRACE
#define FIXME_(ch) FIXME

/* =========================================================================
 * SECTION 1 (H6): ntdll/thread.c — RtlFlsFree / RtlFlsAlloc / RtlProcessFlsData
 * ========================================================================= */

typedef struct _LIST_ENTRY
{
    struct _LIST_ENTRY *Flink;
    struct _LIST_ENTRY *Blink;
} LIST_ENTRY;

static inline void InsertTailList(LIST_ENTRY *head, LIST_ENTRY *entry)
{
    entry->Flink = head;
    entry->Blink = head->Blink;
    head->Blink->Flink = entry;
    head->Blink = entry;
}

typedef void (WINAPI *PFLS_CALLBACK_FUNCTION)(void *);

typedef struct _FLS_CALLBACK
{
    PFLS_CALLBACK_FUNCTION callback;
} FLS_CALLBACK;

typedef struct _FLS_INFO_CHUNK
{
    ULONG count;
    FLS_CALLBACK callbacks[1];
} FLS_INFO_CHUNK;

typedef struct _GLOBAL_FLS_DATA
{
    FLS_INFO_CHUNK *fls_callback_chunks[8];
    LIST_ENTRY fls_list_head;
    ULONG fls_high_index;
} GLOBAL_FLS_DATA;

typedef struct _TEB_FLS_DATA
{
    LIST_ENTRY fls_list_entry;
    void **fls_data_chunks[8];
} TEB_FLS_DATA;

struct fls_test_teb
{
    TEB_FLS_DATA *FlsSlots;
};

static _Thread_local struct fls_test_teb g_fls_teb;
static struct fls_test_teb *NtCurrentTeb(void) { return &g_fls_teb; }

static GLOBAL_FLS_DATA fls_data = {
    { NULL },
    { &fls_data.fls_list_head, &fls_data.fls_list_head },
    0,
};

#define MAX_FLS_DATA_COUNT 0xff0

static pthread_mutex_t g_fls_mutex;

static void fls_init_mutex(void)
{
    pthread_mutexattr_t attr;
    assert(pthread_mutexattr_init(&attr) == 0);
    assert(pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE) == 0);
    assert(pthread_mutex_init(&g_fls_mutex, &attr) == 0);
    pthread_mutexattr_destroy(&attr);
}

static void lock_fls_data(void)   { assert(pthread_mutex_lock(&g_fls_mutex) == 0); }
static void unlock_fls_data(void) { assert(pthread_mutex_unlock(&g_fls_mutex) == 0); }

static HANDLE fls_heap_handle(void) { return (HANDLE)(uintptr_t)0xF150; }
#define GetProcessHeap fls_heap_handle

static void *RtlAllocateHeap(HANDLE heap, ULONG flags, size_t size)
{
    (void)heap;
    if (flags & HEAP_ZERO_MEMORY)
        return calloc(1, size ? size : 1);
    return malloc(size ? size : 1);
}

static BOOL RtlFreeHeap(HANDLE heap, ULONG flags, void *ptr)
{
    (void)heap;
    (void)flags;
    free(ptr);
    return TRUE;
}

#include "fls.inc"
#undef GetProcessHeap

static void fls_cleanup_global_chunks(void)
{
    lock_fls_data();
    assert(fls_data.fls_list_head.Flink == &fls_data.fls_list_head);
    assert(fls_data.fls_list_head.Blink == &fls_data.fls_list_head);
    for (unsigned int i = 0; i < ARRAY_SIZE(fls_data.fls_callback_chunks); i++)
    {
        if (fls_data.fls_callback_chunks[i])
        {
            unsigned int expected_count = (i == 0) ? 1u : 0u;
            assert(fls_data.fls_callback_chunks[i]->count == expected_count);
            for (unsigned int j = expected_count; j < fls_chunk_size(i); j++)
                assert(fls_data.fls_callback_chunks[i]->callbacks[j].callback == NULL);
            free(fls_data.fls_callback_chunks[i]);
            fls_data.fls_callback_chunks[i] = NULL;
        }
    }
    fls_data.fls_high_index = 0;
    unlock_fls_data();
}

/* Reentrant FLS test state */
static ULONG g_reent_slot = 0;
static TEB_FLS_DATA *g_reent_extra_fls = NULL;
static atomic_int g_reent_cb_calls = 0;
static atomic_int g_reent_aux_cb_calls = 0;

static void WINAPI reent_aux_cb(void *arg)
{
    assert(arg == (void *)(uintptr_t)0xBEEFu);
    atomic_fetch_add_explicit(&g_reent_aux_cb_calls, 1, memory_order_seq_cst);
}

static void WINAPI reent_fls_cb(void *arg)
{
    assert(arg == (void *)(uintptr_t)0xCAFEu);
    int call_no = atomic_fetch_add_explicit(&g_reent_cb_calls, 1, memory_order_seq_cst);
    assert(call_no == 0); /* MUST NOT be invoked twice or on stale extra_fls! */

    /* 1. Recursive RtlFlsFree on the SAME slot must be rejected by fls_callback_freeing */
    assert(RtlFlsFree(g_reent_slot) == STATUS_INVALID_PARAMETER);

    /* 2. Reentrant RtlFlsAlloc must NOT reuse g_reent_slot while freeing */
    ULONG aux_slot = 0;
    assert(RtlFlsAlloc(reent_aux_cb, &aux_slot) == STATUS_SUCCESS);
    assert(aux_slot != 0 && aux_slot != g_reent_slot);
    assert(RtlFlsSetValue(aux_slot, (void *)(uintptr_t)0xBEEFu) == STATUS_SUCCESS);

    /* 3. Reentrant RtlProcessFlsData on another fiber that ALSO held g_reent_slot
     *    must NOT invoke reent_fls_cb (blocked by fls_callback_freeing) */
    if (g_reent_extra_fls)
    {
        TEB_FLS_DATA *extra = g_reent_extra_fls;
        g_reent_extra_fls = NULL;
        RtlProcessFlsData(extra, 3);
    }

    assert(RtlFlsFree(aux_slot) == STATUS_SUCCESS);
    assert(atomic_load(&g_reent_aux_cb_calls) == 1);
}

struct fls_token
{
    atomic_int calls;
    ULONG slot;
    bool test_reentrant_free;
};

static void WINAPI stress_fls_cb(void *arg)
{
    struct fls_token *tok = (struct fls_token *)arg;
    int prev = atomic_fetch_add_explicit(&tok->calls, 1, memory_order_seq_cst);
    assert(prev == 0); /* Every token's callback MUST run AT MOST ONCE! */

    ULONG my_slot = tok->slot;
    if (tok->test_reentrant_free)
    {
        /* Recursive RtlFlsFree on the slot currently being freed must fail cleanly,
         * and reentrant RtlFlsAlloc from inside unlocked callback must NEVER reuse my_slot. */
        assert(RtlFlsFree(my_slot) == STATUS_INVALID_PARAMETER);
        ULONG tmp = 0;
        assert(RtlFlsAlloc(NULL, &tmp) == STATUS_SUCCESS);
        assert(tmp != my_slot);
        assert(RtlFlsFree(tmp) == STATUS_SUCCESS);
    }
    free(tok);
}

#define FLS_STRESS_THREADS 4
#define FLS_STRESS_ROUNDS  150

struct fls_round_state
{
    atomic_uint active_slot;
    atomic_int free_winners;
    atomic_int ready_count;
    atomic_int go_flag;
    TEB_FLS_DATA *shared_fiber;
};

struct fls_worker_arg
{
    struct fls_round_state *st;
    int tid;
};

static void *fls_stress_worker(void *arg)
{
    struct fls_worker_arg *a = (struct fls_worker_arg *)arg;
    struct fls_round_state *st = a->st;
    g_fls_teb.FlsSlots = NULL;

    for (int r = 0; r < FLS_STRESS_ROUNDS; r++)
    {
        /* Wait for round publication */
        while (atomic_load_explicit(&st->go_flag, memory_order_acquire) != r + 1)
            sched_yield();

        ULONG slot = atomic_load_explicit(&st->active_slot, memory_order_acquire);

        /* Thread 0 races RtlProcessFlsData on a freshly populated fiber while
         * all 4 threads race RtlFlsFree(slot)! */
        if (a->tid == 0)
        {
            TEB_FLS_DATA *fib = st->shared_fiber;
            if (fib) RtlProcessFlsData(fib, 3);
        }

        /* All 4 threads race to free the exact same slot -> exactly ONE succeeds! */
        NTSTATUS rc = RtlFlsFree(slot);
        if (rc == STATUS_SUCCESS)
            atomic_fetch_add_explicit(&st->free_winners, 1, memory_order_seq_cst);
        else
            assert(rc == STATUS_INVALID_PARAMETER);

        atomic_fetch_add_explicit(&st->ready_count, 1, memory_order_release);
    }

    if (g_fls_teb.FlsSlots)
    {
        RtlProcessFlsData(g_fls_teb.FlsSlots, 3);
        g_fls_teb.FlsSlots = NULL;
    }
    return NULL;
}

struct fls_multichunk_ctx
{
    atomic_int warmed;
    atomic_int go;
};

static void *fls_multichunk_worker(void *arg)
{
    struct fls_multichunk_ctx *mc = (struct fls_multichunk_ctx *)arg;
    g_fls_teb.FlsSlots = NULL;

    /* Pre-warm chunks 0 and 1 on this thread before racing sibling RtlFlsFree
     * calls (upstream Wine's RtlFlsSetValue lazily publishes fls_data_chunks[i]
     * without fls_section; pre-warming isolates H6's callback/freeing races). */
    assert(RtlFlsSetValue(1, NULL) == STATUS_SUCCESS);
    assert(RtlFlsSetValue(0x10, NULL) == STATUS_SUCCESS);
    assert(RtlFlsSetValue(0x30, NULL) == STATUS_SUCCESS);
    atomic_fetch_add_explicit(&mc->warmed, 1, memory_order_release);
    while (!atomic_load_explicit(&mc->go, memory_order_acquire))
        sched_yield();

    ULONG slots[12];
    for (int iter = 0; iter < 120; iter++)
    {
        /* Hold 12 slots simultaneously per thread (48 across 4 threads -> spills across chunks 0 & 1) */
        for (int k = 0; k < 12; k++)
        {
            assert(RtlFlsAlloc(stress_fls_cb, &slots[k]) == STATUS_SUCCESS);
            struct fls_token *tok = calloc(1, sizeof(*tok));
            assert(tok != NULL);
            tok->slot = slots[k];
            tok->test_reentrant_free = true;
            assert(RtlFlsSetValue(slots[k], tok) == STATUS_SUCCESS);
        }
        for (int k = 0; k < 12; k++)
        {
            assert(RtlFlsFree(slots[k]) == STATUS_SUCCESS);
        }
    }
    if (g_fls_teb.FlsSlots)
    {
        RtlProcessFlsData(g_fls_teb.FlsSlots, 3);
        g_fls_teb.FlsSlots = NULL;
    }
    return NULL;
}

static ULONG g_rearm_slot_a;
static ULONG g_rearm_slot_b;
static _Atomic int g_rearm_calls_a;
static _Atomic int g_rearm_calls_b;

static void WINAPI rearm_fls_cb_a(void *arg)
{
    (void)arg;
    int n = atomic_fetch_add_explicit(&g_rearm_calls_a, 1, memory_order_relaxed) + 1;
    assert(n <= 2); /* fail fast if RtlProcessFlsData/RtlFlsFree spins infinitely */
    /* Mimic Chromium ThreadLocalStorage::OnThreadExit writing a non-NULL sentinel */
    assert(RtlFlsSetValue(g_rearm_slot_a, (void *)(uintptr_t)0x1u) == STATUS_SUCCESS);
}

static void WINAPI rearm_fls_cb_b(void *arg)
{
    (void)arg;
    int n = atomic_fetch_add_explicit(&g_rearm_calls_b, 1, memory_order_relaxed) + 1;
    assert(n <= 2);
    /* Write sentinel to both earlier slot_a and own slot_b */
    assert(RtlFlsSetValue(g_rearm_slot_a, (void *)(uintptr_t)0x2u) == STATUS_SUCCESS);
    assert(RtlFlsSetValue(g_rearm_slot_b, (void *)(uintptr_t)0x3u) == STATUS_SUCCESS);
}

static void test_h6_fls_reentrancy_and_concurrency(void)
{
    fls_init_mutex();
    g_fls_teb.FlsSlots = NULL;

    /* Part A: Deterministic reentrancy (recursive free, realloc-while-freeing,
     *         RtlProcessFlsData seeing fls_callback_freeing) */
    g_reent_slot = 0;
    atomic_store(&g_reent_cb_calls, 0);
    atomic_store(&g_reent_aux_cb_calls, 0);

    assert(RtlFlsAlloc(reent_fls_cb, &g_reent_slot) == STATUS_SUCCESS);
    assert(RtlFlsSetValue(g_reent_slot, (void *)(uintptr_t)0xCAFEu) == STATUS_SUCCESS);

    /* Create a second fiber with a value in the same g_reent_slot */
    TEB_FLS_DATA *saved = g_fls_teb.FlsSlots;
    g_fls_teb.FlsSlots = NULL;
    assert(RtlFlsSetValue(g_reent_slot, (void *)(uintptr_t)0xCAFEu) == STATUS_SUCCESS);
    g_reent_extra_fls = g_fls_teb.FlsSlots;
    g_fls_teb.FlsSlots = saved;

    assert(RtlFlsFree(g_reent_slot) == STATUS_SUCCESS);
    assert(atomic_load(&g_reent_cb_calls) == 1);
    assert(g_reent_extra_fls == NULL);

    RtlProcessFlsData(g_fls_teb.FlsSlots, 3);
    g_fls_teb.FlsSlots = NULL;
    fls_cleanup_global_chunks();

    /* Part B: 4-thread concurrent RtlFlsFree race vs RtlProcessFlsData + reentrant callback */
    struct fls_round_state st;
    memset(&st, 0, sizeof(st));

    pthread_t th[FLS_STRESS_THREADS];
    struct fls_worker_arg args[FLS_STRESS_THREADS];
    for (int t = 0; t < FLS_STRESS_THREADS; t++)
    {
        args[t] = (struct fls_worker_arg){ .st = &st, .tid = t };
        assert(pthread_create(&th[t], NULL, fls_stress_worker, &args[t]) == 0);
    }

    for (int r = 0; r < FLS_STRESS_ROUNDS; r++)
    {
        ULONG slot = 0;
        assert(RtlFlsAlloc(stress_fls_cb, &slot) == STATUS_SUCCESS);

        /* Populate a fresh fiber with a heap token on `slot` before releasing workers */
        TEB_FLS_DATA *main_saved = g_fls_teb.FlsSlots;
        g_fls_teb.FlsSlots = NULL;
        struct fls_token *tok = calloc(1, sizeof(*tok));
        assert(tok != NULL);
        tok->slot = slot;
        tok->test_reentrant_free = false; /* may run under RtlProcessFlsData where slot isn't freeing yet */
        assert(RtlFlsSetValue(slot, tok) == STATUS_SUCCESS);
        st.shared_fiber = g_fls_teb.FlsSlots;
        g_fls_teb.FlsSlots = main_saved;

        atomic_store_explicit(&st.free_winners, 0, memory_order_relaxed);
        atomic_store_explicit(&st.ready_count, 0, memory_order_relaxed);
        atomic_store_explicit(&st.active_slot, slot, memory_order_release);
        atomic_store_explicit(&st.go_flag, r + 1, memory_order_release);

        while (atomic_load_explicit(&st.ready_count, memory_order_acquire) < FLS_STRESS_THREADS)
            sched_yield();

        /* Exactly ONE of the 4 racing threads won RtlFlsFree(slot)! */
        assert(atomic_load_explicit(&st.free_winners, memory_order_acquire) == 1);
    }

    for (int t = 0; t < FLS_STRESS_THREADS; t++)
        pthread_join(th[t], NULL);

    /* Part C: 4-thread concurrent multi-chunk alloc / set / free / reentrant-callback stress */
    struct fls_multichunk_ctx mc = {};
    for (int t = 0; t < FLS_STRESS_THREADS; t++)
        assert(pthread_create(&th[t], NULL, fls_multichunk_worker, &mc) == 0);
    while (atomic_load_explicit(&mc.warmed, memory_order_acquire) < FLS_STRESS_THREADS)
        sched_yield();
    atomic_store_explicit(&mc.go, 1, memory_order_release);
    for (int t = 0; t < FLS_STRESS_THREADS; t++)
        pthread_join(th[t], NULL);

    /* Part D: Chromium-style FLS destructor that writes a non-NULL sentinel back
     *         via FlsSetValue() during teardown must NOT infinite-loop in
     *         RtlProcessFlsData() or RtlFlsFree() (reproduces 99.9% CPU hang in
     *         EpicWebHelper.exe VideoCaptureService). */
    g_rearm_slot_a = 0;
    g_rearm_slot_b = 0;
    atomic_store(&g_rearm_calls_a, 0);
    atomic_store(&g_rearm_calls_b, 0);
    assert(RtlFlsAlloc(rearm_fls_cb_a, &g_rearm_slot_a) == STATUS_SUCCESS);
    assert(RtlFlsAlloc(rearm_fls_cb_b, &g_rearm_slot_b) == STATUS_SUCCESS);
    assert(RtlFlsSetValue(g_rearm_slot_a, (void *)(uintptr_t)0xAAAAu) == STATUS_SUCCESS);
    assert(RtlFlsSetValue(g_rearm_slot_b, (void *)(uintptr_t)0xBBBBu) == STATUS_SUCCESS);

    RtlProcessFlsData(g_fls_teb.FlsSlots, 3);
    g_fls_teb.FlsSlots = NULL;
    assert(atomic_load(&g_rearm_calls_a) == 1);
    assert(atomic_load(&g_rearm_calls_b) == 1);

    /* Same check for RtlFlsFree() on calling thread */
    atomic_store(&g_rearm_calls_a, 0);
    atomic_store(&g_rearm_calls_b, 0);
    assert(RtlFlsSetValue(g_rearm_slot_a, (void *)(uintptr_t)0xCCCCu) == STATUS_SUCCESS);
    assert(RtlFlsFree(g_rearm_slot_a) == STATUS_SUCCESS);
    assert(atomic_load(&g_rearm_calls_a) == 1);
    assert(RtlFlsFree(g_rearm_slot_b) == STATUS_SUCCESS);

    if (g_fls_teb.FlsSlots)
    {
        RtlProcessFlsData(g_fls_teb.FlsSlots, 3);
        g_fls_teb.FlsSlots = NULL;
    }
    fls_cleanup_global_chunks();
    pthread_mutex_destroy(&g_fls_mutex);
    puts("PASS H6: RtlFlsFree concurrent free / realloc / callback reentrancy + self-rearming teardown");
}

/* =========================================================================
 * SECTION 2 (H8): ntdll/unix/virtual.c — prefer_native_warn_mutex saturation
 * ========================================================================= */

typedef struct
{
    uint16_t Length;
    uint16_t MaximumLength;
    WCHAR *Buffer;
} UNICODE_STRING;

static int wcsicmp(const WCHAR *a, const WCHAR *b)
{
    while (*a && *b)
    {
        WCHAR ca = *a++, cb = *b++;
        if (ca >= 'A' && ca <= 'Z') ca += 'a' - 'A';
        if (cb >= 'A' && cb <= 'Z') cb += 'a' - 'A';
        if (ca != cb) return (int)ca - (int)cb;
    }
    return (int)*a - (int)*b;
}

static WCHAR *wcscpy(WCHAR *dst, const WCHAR *src)
{
    WCHAR *p = dst;
    while ((*p++ = *src++) != 0) {}
    return dst;
}

static const WCHAR *debugstr_w(const WCHAR *s) { return s; }

static pthread_mutex_t g_warn_verify_mu = PTHREAD_MUTEX_INITIALIZER;
static WCHAR g_warn_recorded[64][64];
static unsigned int g_warn_recorded_count = 0;

static void virtual_warn_record(const char *fmt, const WCHAR *a, const WCHAR *b)
{
    (void)fmt;
    assert(a != NULL && b != NULL);
    pthread_mutex_lock(&g_warn_verify_mu);
    for (unsigned int i = 0; i < g_warn_recorded_count; i++)
        assert(wcsicmp(g_warn_recorded[i], a) != 0); /* No duplicate warning for same DLL */
    assert(g_warn_recorded_count < ARRAY_SIZE(g_warn_recorded));
    wcscpy(g_warn_recorded[g_warn_recorded_count++], a);
    pthread_mutex_unlock(&g_warn_verify_mu);
}

#define ERR_(ch) virtual_warn_record
static void run_prefer_native_warn_block(UNICODE_STRING nt_name)
{
#include "virtual-warn.inc"
}
#undef ERR_

struct h8_worker_arg
{
    int tid;
    atomic_int *start;
};

static void *h8_warn_worker(void *arg)
{
    struct h8_worker_arg *a = (struct h8_worker_arg *)arg;
    while (!atomic_load_explicit(a->start, memory_order_acquire))
        sched_yield();

    /* Each of 8 threads registers all 64 distinct DLL names (in shifted order + mixed case),
     * using exact-size non-NUL-terminated heap buffers so ASan catches any OOB read! */
    for (unsigned int pass = 0; pass < 3; pass++)
    {
        for (unsigned int k = 0; k < 64; k++)
        {
            unsigned int idx = (k + (unsigned int)a->tid * 7u + pass * 13u) % 64u;
            char ascii[128];
            int n;
            if (idx == 63)
                n = snprintf(ascii, sizeof(ascii),
                             "\\??\\C:\\windows\\system32\\very_long_native_override_dll_name_exceeding_sixty_four_chars_%02u.dll",
                             idx);
            else if (pass & 1)
                n = snprintf(ascii, sizeof(ascii), "\\??\\C:\\windows\\system32\\NATIVE_%02u.DLL", idx);
            else
                n = snprintf(ascii, sizeof(ascii), "\\??\\C:\\windows\\system32\\native_%02u.dll", idx);

            /* Deliberately allocate exact `n * sizeof(WCHAR)` bytes with NO trailing NUL! */
            WCHAR *buf = malloc((size_t)n * sizeof(WCHAR));
            assert(buf != NULL);
            for (int i = 0; i < n; i++) buf[i] = (unsigned char)ascii[i];

            UNICODE_STRING us = {
                .Length = (uint16_t)((size_t)n * sizeof(WCHAR)),
                .MaximumLength = (uint16_t)((size_t)n * sizeof(WCHAR)),
                .Buffer = buf,
            };
            run_prefer_native_warn_block(us);
            free(buf);
        }
    }
    return NULL;
}

static void test_h8_prefer_native_warn_saturation(void)
{
    atomic_int start = 0;
    pthread_t th[8];
    struct h8_worker_arg args[8];
    for (int t = 0; t < 8; t++)
    {
        args[t] = (struct h8_worker_arg){ .tid = t, .start = &start };
        assert(pthread_create(&th[t], NULL, h8_warn_worker, &args[t]) == 0);
    }
    atomic_store_explicit(&start, 1, memory_order_release);
    for (int t = 0; t < 8; t++)
        pthread_join(th[t], NULL);

    /* Table capacity is exactly 32 slots: saturates cleanly with zero OOB writes and zero duplicates */
    assert(g_warn_recorded_count == 32);
    puts("PASS H8: virtual_map_builtin_module prefer_native_warn_mutex 8-thread 64-DLL saturation");
}

/* =========================================================================
 * SECTION 3 (C2): winecoreaudio.drv/coreaudio.c — ca_device_alive_cb vs release
 * ========================================================================= */

typedef int32_t OSStatus;
typedef uint32_t AudioObjectID;
typedef uint32_t UInt32;
typedef struct { UInt32 mSelector, mScope, mElement; } AudioObjectPropertyAddress;

#define noErr ((OSStatus)0)

static const AudioObjectPropertyAddress ca_device_alive_addr = { 1, 2, 3 };

struct coreaudio_stream
{
    struct coreaudio_stream *alive_next;
    os_unfair_lock lock;
    _Atomic BOOL invalidated;
    _Atomic BOOL playing;
    BOOL cb_sem_valid;
    _Atomic BOOL cb_pending;
    semaphore_t cb_sem;
};

static OSStatus AudioObjectGetPropertyData(AudioObjectID obj, const AudioObjectPropertyAddress *addr,
                                           UInt32 qsz, const void *qdata, UInt32 *data_size, void *out)
{
    (void)obj; (void)addr; (void)qsz; (void)qdata;
    assert(*data_size == sizeof(UInt32));
    *(UInt32 *)out = 0; /* report device dead -> forces ca_alive_list lookup + semaphore_signal */
    return noErr;
}

#include "coreaudio-alive.inc"

#define CA_SLOTS 4
struct ca_stress_ctx
{
    _Atomic uintptr_t published[CA_SLOTS];
    atomic_bool stop;
    atomic_int cb_invocations;
};

struct ca_worker_arg
{
    struct ca_stress_ctx *ctx;
    int slot;
};

static void *ca_creator_releaser_worker(void *arg)
{
    struct ca_worker_arg *a = (struct ca_worker_arg *)arg;
    struct ca_stress_ctx *ctx = a->ctx;

    for (int i = 0; i < 400; i++)
    {
        struct coreaudio_stream *s = calloc(1, sizeof(*s));
        assert(s != NULL);
        s->lock = OS_UNFAIR_LOCK_INIT;
        s->playing = TRUE;
        assert(semaphore_create(mach_task_self(), &s->cb_sem, SYNC_POLICY_FIFO, 0) == KERN_SUCCESS);
        s->cb_sem_valid = TRUE;

        ca_alive_list_add(s);
        /* Publish raw pointer so simulated HAL threads hammer ca_device_alive_cb with it,
         * including AFTER ca_alive_list_remove + semaphore_destroy + free(s)! */
        atomic_store_explicit(&ctx->published[a->slot], (uintptr_t)s, memory_order_release);

        sched_yield();

        /* Exact unix_release_stream teardown order from coreaudio.c */
        ca_alive_list_remove(s);
        semaphore_destroy(mach_task_self(), s->cb_sem);
        free(s);
    }
    return NULL;
}

static void *ca_hal_callback_worker(void *arg)
{
    struct ca_worker_arg *a = (struct ca_worker_arg *)arg;
    struct ca_stress_ctx *ctx = a->ctx;

    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire))
    {
        uintptr_t ptr = atomic_load_explicit(&ctx->published[a->slot], memory_order_acquire);
        if (ptr)
        {
            ca_device_alive_cb(42, 1, &ca_device_alive_addr, (void *)ptr);
            atomic_fetch_add_explicit(&ctx->cb_invocations, 1, memory_order_relaxed);
        }
        else
        {
            sched_yield();
        }
    }
    return NULL;
}

static void test_c2_coreaudio_alive_cb_vs_release(void)
{
    /* Deterministic check: live stream gets invalidated + semaphore signaled;
     * removed & freed stream is ignored without dereference or semaphore_signal. */
    {
        struct coreaudio_stream *s = calloc(1, sizeof(*s));
        assert(s != NULL);
        s->lock = OS_UNFAIR_LOCK_INIT;
        s->playing = TRUE;
        assert(semaphore_create(mach_task_self(), &s->cb_sem, SYNC_POLICY_FIFO, 0) == KERN_SUCCESS);
        s->cb_sem_valid = TRUE;

        ca_alive_list_add(s);
        assert(ca_device_alive_cb(1, 1, &ca_device_alive_addr, s) == noErr);
        assert(s->invalidated == TRUE && s->playing == FALSE && s->cb_pending == TRUE);
        mach_timespec_t wait_ts = { 1, 0 };
        assert(semaphore_timedwait(s->cb_sem, wait_ts) == KERN_SUCCESS);

        ca_alive_list_remove(s);
        semaphore_destroy(mach_task_self(), s->cb_sem);
        void *stale_ptr = s;
        free(s);
        /* Stale pointer after free MUST NOT dereference or crash under ASan! */
        assert(ca_device_alive_cb(1, 1, &ca_device_alive_addr, stale_ptr) == noErr);
    }

    /* Multi-threaded stress: 4 creator/releaser threads vs 4 HAL callback threads */
    struct ca_stress_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));

    pthread_t creators[CA_SLOTS], callbacks[CA_SLOTS];
    struct ca_worker_arg cargs[CA_SLOTS], hargs[CA_SLOTS];
    for (int i = 0; i < CA_SLOTS; i++)
    {
        cargs[i] = (struct ca_worker_arg){ .ctx = &ctx, .slot = i };
        hargs[i] = (struct ca_worker_arg){ .ctx = &ctx, .slot = i };
        assert(pthread_create(&callbacks[i], NULL, ca_hal_callback_worker, &hargs[i]) == 0);
        assert(pthread_create(&creators[i], NULL, ca_creator_releaser_worker, &cargs[i]) == 0);
    }
    for (int i = 0; i < CA_SLOTS; i++)
        pthread_join(creators[i], NULL);
    atomic_store_explicit(&ctx.stop, true, memory_order_release);
    for (int i = 0; i < CA_SLOTS; i++)
        pthread_join(callbacks[i], NULL);

    assert(ca_alive_list == NULL);
    assert(atomic_load(&ctx.cb_invocations) > 0);
    puts("PASS C2: winecoreaudio ca_device_alive_cb registry vs unix_release_stream (zero UAF, zero Mach sem race)");
}

/* =========================================================================
 * SECTION 4 (M9): winemac.drv/cocoa_app.m — cached_using_input_method gen+CAS
 * ========================================================================= */

#include "winemac-ime-cache.inc"

static pthread_mutex_t g_ime_main_mu = PTHREAD_MUTEX_INITIALIZER;
static atomic_bool g_ime_ground_truth = false;
static atomic_bool g_ime_stop = false;

static bool sim_macdrv_using_input_method(void)
{
    uint64_t cached = atomic_load_explicit(&cached_using_input_method, memory_order_acquire);
    uint64_t state = cached & 3ULL;
    if (state)
        return state == 2ULL;

    /* Mirrors OnMainThread populate path in cocoa_app.m lines 2714-2724 */
    pthread_mutex_lock(&g_ime_main_mu);
    uint64_t before = atomic_load_explicit(&cached_using_input_method, memory_order_acquire);
    bool ret = atomic_load_explicit(&g_ime_ground_truth, memory_order_acquire);
    if ((before & 3ULL) == 0ULL)
    {
        uint64_t expected = before;
        uint64_t desired = (before & ~3ULL) | (ret ? 2ULL : 1ULL);
        atomic_compare_exchange_strong_explicit(&cached_using_input_method, &expected, desired,
                                                memory_order_release, memory_order_relaxed);
    }
    pthread_mutex_unlock(&g_ime_main_mu);
    return ret;
}

static void *ime_invalidator_worker(void *arg)
{
    int id = (int)(intptr_t)arg;
    for (int i = 0; i < 8000; i++)
    {
        bool next_val = ((i + id) & 1) != 0;
        atomic_store_explicit(&g_ime_ground_truth, next_val, memory_order_release);
        invalidate_using_input_method_cache();
        if ((i & 63) == 0) sched_yield();
    }
    return NULL;
}

static void *ime_reader_worker(void *arg)
{
    (void)arg;
    int reads = 0;
    while (!atomic_load_explicit(&g_ime_stop, memory_order_acquire))
    {
        (void)sim_macdrv_using_input_method();
        reads++;
    }
    assert(reads > 0);
    return NULL;
}

static void test_m9_winemac_cached_using_input_method(void)
{
    /* Part A: Deterministic stale-overwrite prevention */
    atomic_store_explicit(&cached_using_input_method, 0ULL, memory_order_seq_cst);
    atomic_store_explicit(&g_ime_ground_truth, true, memory_order_seq_cst);

    uint64_t before = atomic_load_explicit(&cached_using_input_method, memory_order_acquire);
    bool stale_ret = atomic_load_explicit(&g_ime_ground_truth, memory_order_acquire);
    assert(stale_ret == true && (before & 3ULL) == 0ULL);

    /* Concurrent invalidation flips ground truth to false and bumps generation */
    atomic_store_explicit(&g_ime_ground_truth, false, memory_order_release);
    invalidate_using_input_method_cache();

    /* Stale populate CAS MUST fail so stale `true` is NOT cached! */
    uint64_t expected = before;
    uint64_t desired = (before & ~3ULL) | (stale_ret ? 2ULL : 1ULL);
    assert(!atomic_compare_exchange_strong_explicit(&cached_using_input_method, &expected, desired,
                                                    memory_order_release, memory_order_relaxed));
    assert((atomic_load(&cached_using_input_method) & 3ULL) == 0ULL);
    assert((atomic_load(&cached_using_input_method) >> 2) == 1ULL);

    /* Fresh lookup populates `false` (state == 1) cleanly */
    assert(sim_macdrv_using_input_method() == false);
    assert((atomic_load(&cached_using_input_method) & 3ULL) == 1ULL);

    /* Part B: Multi-threaded invalidation vs populate stress under TSan */
    atomic_store_explicit(&g_ime_stop, false, memory_order_release);
    pthread_t inv[2], rdr[4];
    for (int i = 0; i < 4; i++)
        assert(pthread_create(&rdr[i], NULL, ime_reader_worker, NULL) == 0);
    for (int i = 0; i < 2; i++)
        assert(pthread_create(&inv[i], NULL, ime_invalidator_worker, (void *)(intptr_t)i) == 0);
    for (int i = 0; i < 2; i++)
        pthread_join(inv[i], NULL);
    atomic_store_explicit(&g_ime_stop, true, memory_order_release);
    for (int i = 0; i < 4; i++)
        pthread_join(rdr[i], NULL);

    /* Once invalidators settle on a known value + invalidate, cache MUST match ground truth */
    atomic_store_explicit(&g_ime_ground_truth, true, memory_order_release);
    invalidate_using_input_method_cache();
    assert(sim_macdrv_using_input_method() == true);
    assert(sim_macdrv_using_input_method() == true);
    atomic_store_explicit(&g_ime_ground_truth, false, memory_order_release);
    invalidate_using_input_method_cache();
    assert(sim_macdrv_using_input_method() == false);
    assert(sim_macdrv_using_input_method() == false);

    puts("PASS M9: winemac cached_using_input_method generation+CAS (zero stale overwrite, zero race)");
}

/* =========================================================================
 * SECTION 5 (L4): winemac.drv/dllmain.c — quit_callback reentrant quit_reply
 * ========================================================================= */

struct l4_window;
typedef struct l4_window *HWND;
typedef void (*SENDASYNCPROC)(HWND, UINT, ULONG_PTR, LRESULT);

#define WM_QUERYENDSESSION 0x0011
#define WM_ENDSESSION      0x0016
#define ERROR_INVALID_WINDOW_HANDLE 1400
#define MACDRV_CALL(name, args) l4_mock_##name(args)

struct app_quit_request_params { DWORD flags; };
struct quit_result_params { int result; };

struct l4_window
{
    DWORD pid;
    BOOL exists;
    BOOL deferred_query;
    BOOL accept;
    unsigned queries;
    unsigned ends;
    WPARAM end_result;
};

struct l4_pending_cb
{
    SENDASYNCPROC cb;
    HWND hwnd;
    UINT msg;
    ULONG_PTR data;
    LRESULT result;
};

static struct l4_window g_l4_wins[2];
static struct l4_pending_cb g_l4_pending[4];
static UINT g_l4_pending_count = 0;
static unsigned g_l4_allocs = 0;
static unsigned g_l4_replies = 0;
static BOOL g_l4_reply_val = TRUE;
static unsigned g_l4_terminations = 0;
static BOOL g_l4_reenter_on_reply = FALSE;

static HANDLE l4_GetProcessHeap(void) { return (HANDLE)(uintptr_t)1; }
static HANDLE GetCurrentProcess(void) { return (HANDLE)(uintptr_t)2; }
static DWORD GetCurrentProcessId(void) { return 7; }
static DWORD RtlGetLastWin32Error(void) { return 0; }
static BOOL IsWindow(HWND hwnd) { return hwnd->exists; }

static void *HeapAlloc(HANDLE h, DWORD flags, size_t sz)
{
    (void)h; (void)flags;
    void *p = malloc(sz);
    assert(p != NULL);
    g_l4_allocs++;
    return p;
}

static void *HeapReAlloc(HANDLE h, DWORD flags, void *mem, size_t sz)
{
    (void)h; (void)flags;
    void *p = realloc(mem, sz);
    assert(p != NULL);
    return p;
}

static BOOL HeapFree(HANDLE h, DWORD flags, void *mem)
{
    (void)h; (void)flags;
    if (mem)
    {
        assert(g_l4_allocs > 0);
        g_l4_allocs--;
        free(mem);
    }
    return TRUE;
}

static DWORD NtUserGetWindowThread(HWND hwnd, DWORD *pid)
{
    *pid = hwnd->pid;
    return 1;
}

static BOOL EnumWindows(BOOL (*cb)(HWND, LPARAM), LPARAM lp)
{
    for (UINT i = 0; i < ARRAY_SIZE(g_l4_wins); i++)
        if (!cb(&g_l4_wins[i], lp)) return FALSE;
    return TRUE;
}

static BOOL TerminateProcess(HANDLE p, UINT code)
{
    (void)p; (void)code;
    g_l4_terminations++;
    return TRUE;
}

static void l4_mock_quit_result(const struct quit_result_params *params)
{
    g_l4_replies++;
    g_l4_reply_val = params->result;

    /* Simulate quit_reply(FALSE) pumping QUERY_EVENTs and re-entering quit_callback
     * on the remaining window, which completes WM_ENDSESSION synchronously and FREES qi! */
    if (g_l4_reenter_on_reply && g_l4_pending_count > 0)
    {
        g_l4_reenter_on_reply = FALSE;
        struct l4_pending_cb call = g_l4_pending[--g_l4_pending_count];
        call.cb(call.hwnd, call.msg, call.data, call.result);
        /* Verify qi and qi->wins were ALREADY freed synchronously inside quit_reply! */
        assert(g_l4_allocs == 0);
    }
}

static BOOL SendMessageCallbackW(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                                 SENDASYNCPROC cb, ULONG_PTR data)
{
    (void)lp;
    if (msg == WM_QUERYENDSESSION)
    {
        hwnd->queries++;
        if (hwnd->deferred_query)
        {
            assert(g_l4_pending_count < ARRAY_SIZE(g_l4_pending));
            g_l4_pending[g_l4_pending_count++] =
                (struct l4_pending_cb){ cb, hwnd, msg, data, hwnd->accept };
        }
        else
        {
            cb(hwnd, msg, data, hwnd->accept);
        }
    }
    else
    {
        assert(msg == WM_ENDSESSION);
        hwnd->ends++;
        hwnd->end_result = wp;
        /* Synchronous WM_ENDSESSION completion frees qi on the final window */
        cb(hwnd, msg, data, 0);
    }
    return TRUE;
}

#define GetProcessHeap l4_GetProcessHeap
#include "winemac-quit.inc"
#undef GetProcessHeap

static void test_l4_winemac_quit_callback_reentrant_reply(void)
{
    memset(g_l4_wins, 0, sizeof(g_l4_wins));
    g_l4_pending_count = 0;
    g_l4_allocs = 0;
    g_l4_replies = 0;
    g_l4_reply_val = TRUE;
    g_l4_terminations = 0;
    g_l4_reenter_on_reply = TRUE;

    g_l4_wins[0] = (struct l4_window){ .pid = 7, .exists = TRUE, .deferred_query = TRUE, .accept = FALSE };
    g_l4_wins[1] = (struct l4_window){ .pid = 7, .exists = TRUE, .deferred_query = TRUE, .accept = TRUE };

    struct app_quit_request_params params = { .flags = 0x5678 };
    assert(macdrv_app_quit_request(&params, sizeof(params)) == STATUS_SUCCESS);
    assert(g_l4_pending_count == 2 && g_l4_allocs == 2);

    /* Deliver win[0]'s veto FIRST (done=1 < count=2):
     * quit_callback calls quit_reply(FALSE), which re-enters quit_callback for win[1]
     * (done=2 == count=2), drives synchronous WM_ENDSESSION, and FREES qi before
     * quit_reply(FALSE) returns to outer quit_callback! */
    struct l4_pending_cb first = g_l4_pending[0];
    g_l4_pending[0] = g_l4_pending[1];
    g_l4_pending_count = 1;
    first.cb(first.hwnd, first.msg, first.data, first.result);

    assert(g_l4_pending_count == 0);
    assert(g_l4_allocs == 0);
    assert(g_l4_replies == 1 && g_l4_reply_val == FALSE);
    assert(g_l4_terminations == 0);
    assert(g_l4_wins[0].ends == 1 && g_l4_wins[0].end_result == FALSE);
    assert(g_l4_wins[1].ends == 1 && g_l4_wins[1].end_result == FALSE);
    puts("PASS L4: winemac quit_callback reentrant quit_reply(FALSE) synchronous qi free (zero UAF)");
}

/* =========================================================================
 * SECTION 6 (C3, H13): winebus.sys/bus_sdl.c — sdl_device_stop vs event & haptics
 * ========================================================================= */

struct list
{
    struct list *next;
    struct list *prev;
};

static inline void list_init(struct list *head) { head->next = head->prev = head; }
static inline void list_add_tail(struct list *head, struct list *elem)
{
    elem->next = head;
    elem->prev = head->prev;
    head->prev->next = elem;
    head->prev = elem;
}
static inline void list_remove(struct list *elem)
{
    elem->next->prev = elem->prev;
    elem->prev->next = elem->next;
    elem->next = elem->prev = elem;
}

#define WINE_LIST_ENTRY(elem, type, field) ((type *)((char *)(elem) - offsetof(type, field)))
#define LIST_FOR_EACH_ENTRY(elem, list_head, type, field) \
    for ((elem) = WINE_LIST_ENTRY((list_head)->next, type, field); \
         &(elem)->field != (list_head); \
         (elem) = WINE_LIST_ENTRY((elem)->field.next, type, field))

#define SDL_MAGIC_JOY  0x5D100001u
#define SDL_MAGIC_CTRL 0x5D100002u
#define SDL_MAGIC_HAPT 0x5D100003u

typedef int32_t SDL_JoystickID;
typedef struct { uint32_t magic; atomic_int ops; } SDL_Joystick;
typedef struct { uint32_t magic; atomic_int ops; } SDL_GameController;
typedef struct { uint32_t magic; atomic_int ops; atomic_int next_id; } SDL_Haptic;

typedef struct { uint16_t type; int32_t dir[3]; } SDL_HapticDirection;
typedef struct { uint16_t type; SDL_HapticDirection direction; uint32_t length; uint16_t delay, button, interval, period; int16_t magnitude, offset; uint16_t phase, attack_length, attack_level, fade_length, fade_level; } SDL_HapticPeriodic;
typedef struct { uint16_t type; SDL_HapticDirection direction; uint32_t length; uint16_t delay, button, interval; uint16_t right_sat[3], left_sat[3]; int16_t right_coeff[3], left_coeff[3]; uint16_t deadband[3]; int16_t center[3]; } SDL_HapticCondition;
typedef struct { uint16_t type; SDL_HapticDirection direction; uint32_t length; uint16_t delay, button, interval; int16_t level; uint16_t attack_length, attack_level, fade_length, fade_level; } SDL_HapticConstant;
typedef struct { uint16_t type; SDL_HapticDirection direction; uint32_t length; uint16_t delay, button, interval; int16_t start, end; uint16_t attack_length, attack_level, fade_length, fade_level; } SDL_HapticRamp;
typedef struct { uint16_t type; uint32_t length; uint16_t large_magnitude, small_magnitude; } SDL_HapticLeftRight;
typedef union {
    uint16_t type;
    SDL_HapticPeriodic periodic;
    SDL_HapticCondition condition;
    SDL_HapticConstant constant;
    SDL_HapticRamp ramp;
    SDL_HapticLeftRight leftright;
} SDL_HapticEffect;

typedef struct { uint32_t type; SDL_JoystickID which; uint8_t button, state; } SDL_JoyButtonEvent;
typedef struct { uint32_t type; SDL_JoystickID which; uint8_t axis; int16_t value; } SDL_JoyAxisEvent;
typedef struct { uint32_t type; SDL_JoystickID which; uint8_t ball; int16_t xrel, yrel; } SDL_JoyBallEvent;
typedef struct { uint32_t type; SDL_JoystickID which; uint8_t hat, value; } SDL_JoyHatEvent;
typedef union {
    uint32_t type;
    SDL_JoyButtonEvent jbutton;
    SDL_JoyAxisEvent jaxis;
    SDL_JoyBallEvent jball;
    SDL_JoyHatEvent jhat;
} SDL_Event;

#define SDL_JOYAXISMOTION 0x600
#define SDL_JOYBALLMOTION 0x601
#define SDL_JOYHATMOTION  0x602
#define SDL_JOYBUTTONDOWN 0x603
#define SDL_JOYBUTTONUP   0x604

#define SDL_HAPTIC_CONSTANT     (1u << 0)
#define SDL_HAPTIC_SINE         (1u << 1)
#define SDL_HAPTIC_LEFTRIGHT    (1u << 2)
#define SDL_HAPTIC_TRIANGLE     (1u << 3)
#define SDL_HAPTIC_SAWTOOTHUP   (1u << 4)
#define SDL_HAPTIC_SAWTOOTHDOWN (1u << 5)
#define SDL_HAPTIC_RAMP         (1u << 6)
#define SDL_HAPTIC_SPRING       (1u << 7)
#define SDL_HAPTIC_DAMPER       (1u << 8)
#define SDL_HAPTIC_INERTIA      (1u << 9)
#define SDL_HAPTIC_FRICTION     (1u << 10)
#define SDL_HAPTIC_CUSTOM       (1u << 11)
#define SDL_HAPTIC_STATUS       (1u << 14)
#define SDL_HAPTIC_SPHERICAL    1u
#define SDL_HAPTIC_INFINITY     4294967295u

#define WINE_SDL_JOYSTICK_RUMBLE (1u << 28)
#define WINE_SDL_HAPTIC_RUMBLE   (1u << 29)
#define EFFECT_SUPPORT_HAPTICS   (WINE_SDL_JOYSTICK_RUMBLE | SDL_HAPTIC_LEFTRIGHT | WINE_SDL_HAPTIC_RUMBLE)
#define EFFECT_SUPPORT_PHYSICAL  (SDL_HAPTIC_SINE | SDL_HAPTIC_CONSTANT)

#define EFFECT_STATE_EFFECT_PLAYING    0x01u
#define EFFECT_STATE_ACTUATORS_ENABLED 0x02u
#define EFFECT_STATE_DEVICE_PAUSED     0x04u

enum {
    PID_USAGE_UNDEFINED = 0,
    PID_USAGE_ET_CONSTANT_FORCE = 0x26,
    PID_USAGE_ET_RAMP,
    PID_USAGE_ET_CUSTOM_FORCE_DATA,
    PID_USAGE_ET_SQUARE,
    PID_USAGE_ET_SINE,
    PID_USAGE_ET_TRIANGLE,
    PID_USAGE_ET_SAWTOOTH_UP,
    PID_USAGE_ET_SAWTOOTH_DOWN,
    PID_USAGE_ET_SPRING,
    PID_USAGE_ET_DAMPER,
    PID_USAGE_ET_INERTIA,
    PID_USAGE_ET_FRICTION,
    PID_USAGE_OP_EFFECT_START = 0x79,
    PID_USAGE_OP_EFFECT_START_SOLO,
    PID_USAGE_OP_EFFECT_STOP,
    PID_USAGE_DC_ENABLE_ACTUATORS = 0x97,
    PID_USAGE_DC_DISABLE_ACTUATORS,
    PID_USAGE_DC_STOP_ALL_EFFECTS,
    PID_USAGE_DC_DEVICE_RESET,
    PID_USAGE_DC_DEVICE_PAUSE,
    PID_USAGE_DC_DEVICE_CONTINUE,
};

struct hid_device_state { BYTE report_buf[16]; UINT report_len; USHORT abs_axis_count; };
struct hid_effect_state { BYTE report_buf[16]; UINT report_len; };
struct hid_physical { struct hid_effect_state effect_state; };
struct unix_device {
    struct list entry;
    struct hid_device_state hid_device_state;
    struct hid_physical hid_physical;
};

struct effect_params {
    USAGE effect_type;
    UINT duration;
    UINT start_delay;
    BYTE trigger_button;
    UINT trigger_repeat_interval;
    INT32 direction[2];
    UINT gain_percent;
    struct { UINT attack_time, attack_level, fade_time, fade_level; } envelope;
    struct { UINT period; INT32 magnitude, offset; UINT phase; } periodic;
    struct { INT32 magnitude; } constant_force;
    struct { INT32 ramp_start, ramp_end; } ramp_force;
    int condition_count;
    struct { UINT positive_saturation, negative_saturation; INT32 positive_coefficient, negative_coefficient; UINT dead_band; INT32 center_point_offset; } condition[3];
};

struct sdl_device
{
    struct unix_device unix_device;

    SDL_Joystick *sdl_joystick;
    SDL_GameController *sdl_controller;
    SDL_JoystickID id;
    BOOL started;

    DWORD effect_support;
    SDL_Haptic *sdl_haptic;
    int haptic_effect_id;
    int effect_ids[256];
    int effect_state[256];
    LONG effect_flags;
    int axis_offset;
};

static inline struct sdl_device *impl_from_unix_device(struct unix_device *iface)
{
    return CONTAINING_RECORD(iface, struct sdl_device, unix_device);
}

static inline LONG InterlockedOr(LONG *dest, LONG mask)
{
    return __atomic_fetch_or(dest, mask, __ATOMIC_ACQ_REL);
}

static inline LONG InterlockedAnd(LONG *dest, LONG mask)
{
    return __atomic_fetch_and(dest, mask, __ATOMIC_ACQ_REL);
}

static pthread_mutex_t sdl_cs = PTHREAD_MUTEX_INITIALIZER;
static struct list device_list = { &device_list, &device_list };
static int event_queue;
static atomic_uint g_sdl_ticks = 0;

/* Heap-backed SDL mocks: assert magic on every call, poison & free on Close! */
static void pSDL_JoystickClose(SDL_Joystick *j)
{
    assert(j && j->magic == SDL_MAGIC_JOY);
    j->magic = 0xDEADDEADu;
    free(j);
}
static void pSDL_GameControllerClose(SDL_GameController *c)
{
    assert(c && c->magic == SDL_MAGIC_CTRL);
    c->magic = 0xDEADDEADu;
    free(c);
}
static void pSDL_HapticClose(SDL_Haptic *h)
{
    assert(h && h->magic == SDL_MAGIC_HAPT);
    h->magic = 0xDEADDEADu;
    free(h);
}
static int pSDL_JoystickRumble(SDL_Joystick *j, uint16_t lo, uint16_t hi, uint32_t ms)
{
    (void)lo; (void)hi; (void)ms;
    assert(j && j->magic == SDL_MAGIC_JOY);
    atomic_fetch_add_explicit(&j->ops, 1, memory_order_relaxed);
    return 0;
}
static int mock_SDL_JoystickRumbleTriggers(SDL_Joystick *j, uint16_t l, uint16_t r, uint32_t ms)
{
    (void)l; (void)r; (void)ms;
    assert(j && j->magic == SDL_MAGIC_JOY);
    atomic_fetch_add_explicit(&j->ops, 1, memory_order_relaxed);
    return 0;
}
static int (*pSDL_JoystickRumbleTriggers)(SDL_Joystick *, uint16_t, uint16_t, uint32_t) =
    mock_SDL_JoystickRumbleTriggers;
static void pSDL_HapticDestroyEffect(SDL_Haptic *h, int id)
{
    (void)id;
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
}
static int pSDL_HapticNewEffect(SDL_Haptic *h, SDL_HapticEffect *eff)
{
    (void)eff;
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return atomic_fetch_add_explicit(&h->next_id, 1, memory_order_relaxed) & 7;
}
static int pSDL_HapticUpdateEffect(SDL_Haptic *h, int id, SDL_HapticEffect *eff)
{
    (void)id; (void)eff;
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticRunEffect(SDL_Haptic *h, int id, uint32_t iters)
{
    (void)id; (void)iters;
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticStopEffect(SDL_Haptic *h, int id)
{
    (void)id;
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticStopAll(SDL_Haptic *h)
{
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticRumblePlay(SDL_Haptic *h, float mag, uint32_t ms)
{
    (void)mag; (void)ms;
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticRumbleStop(SDL_Haptic *h)
{
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticSetGain(SDL_Haptic *h, int gain)
{
    (void)gain;
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticPause(SDL_Haptic *h)
{
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticUnpause(SDL_Haptic *h)
{
    assert(h && h->magic == SDL_MAGIC_HAPT);
    atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed);
    return 0;
}
static int pSDL_HapticGetEffectStatus(SDL_Haptic *h, int id)
{
    assert(h && h->magic == SDL_MAGIC_HAPT);
    return (atomic_fetch_add_explicit(&h->ops, 1, memory_order_relaxed) + id) & 1;
}
static UINT pSDL_GetTicks(void)
{
    return atomic_fetch_add_explicit(&g_sdl_ticks, 20u, memory_order_relaxed);
}

static void hid_device_set_effect_state(struct unix_device *iface, UINT idx, ULONG flags)
{
    iface->hid_physical.effect_state.report_buf[0] = (BYTE)idx;
    iface->hid_physical.effect_state.report_buf[1] = (BYTE)flags;
    iface->hid_physical.effect_state.report_len = 2;
}
static void hid_device_set_button(struct unix_device *iface, UINT btn, BYTE state)
{
    iface->hid_device_state.report_buf[0] = (BYTE)btn;
    iface->hid_device_state.report_buf[1] = state;
    iface->hid_device_state.report_len = 2;
}
static BOOL hid_device_set_abs_axis(struct unix_device *iface, UINT axis, int val)
{
    iface->hid_device_state.report_buf[0] = (BYTE)axis;
    iface->hid_device_state.report_buf[1] = (BYTE)(val & 0xFF);
    iface->hid_device_state.report_len = 2;
    return TRUE;
}
static BOOL hid_device_set_rel_axis(struct unix_device *iface, UINT axis, int val)
{
    (void)iface; (void)axis; (void)val;
    return TRUE;
}
static void set_hat_value(struct unix_device *iface, UINT hat, BYTE val)
{
    (void)iface; (void)hat; (void)val;
}
static void bus_event_queue_input_report(int *q, struct unix_device *iface, const BYTE *buf, UINT len)
{
    (void)q; (void)iface; (void)buf; (void)len;
}

#ifndef min
#define min(a, b) ((a) < (b) ? (a) : (b))
#endif

#include "winebus-sdl.inc"

struct sdl_race_ctx
{
    struct sdl_device *dev;
    SDL_JoystickID id;
    atomic_bool stop_workers;
};

static void *sdl_event_poll_worker(void *arg)
{
    struct sdl_race_ctx *ctx = (struct sdl_race_ctx *)arg;
    SDL_Event ev;
    int i = 0;
    while (!atomic_load_explicit(&ctx->stop_workers, memory_order_acquire))
    {
        pthread_mutex_lock(&sdl_cs);
        struct sdl_device *impl = find_device_from_id(ctx->id);
        if (impl && impl->started)
        {
            memset(&ev, 0, sizeof(ev));
            if (i & 1)
            {
                ev.type = SDL_JOYBUTTONDOWN;
                ev.jbutton.which = ctx->id;
                ev.jbutton.button = (uint8_t)(i & 7);
                ev.jbutton.state = 1;
            }
            else
            {
                ev.type = SDL_JOYAXISMOTION;
                ev.jaxis.which = ctx->id;
                ev.jaxis.axis = (uint8_t)(i & 3);
                ev.jaxis.value = (int16_t)(i * 123);
            }
            set_report_from_joystick_event(impl, &ev);
        }
        pthread_mutex_unlock(&sdl_cs);

        check_all_devices_effects_state();
        i++;
    }
    return NULL;
}

static void *sdl_haptics_control_worker(void *arg)
{
    struct sdl_race_ctx *ctx = (struct sdl_race_ctx *)arg;
    struct unix_device *iface = &ctx->dev->unix_device;
    struct effect_params ep;
    memset(&ep, 0, sizeof(ep));
    ep.effect_type = PID_USAGE_ET_SINE;
    ep.duration = 100;
    ep.gain_percent = 80;
    ep.periodic.period = 20;
    ep.periodic.magnitude = 10000;

    int i = 0;
    while (!atomic_load_explicit(&ctx->stop_workers, memory_order_acquire))
    {
        switch (i % 7)
        {
        case 0: sdl_device_haptics_start(iface, 50, 10000, 5000, 1000, 1000); break;
        case 1: sdl_device_haptics_stop(iface); break;
        case 2: sdl_device_physical_device_control(iface, PID_USAGE_DC_ENABLE_ACTUATORS); break;
        case 3: sdl_device_physical_device_control(iface, PID_USAGE_DC_DEVICE_PAUSE); break;
        case 4: sdl_device_physical_device_set_gain(iface, 75); break;
        case 5: sdl_device_physical_effect_update(iface, (BYTE)(i & 3), &ep); break;
        case 6: sdl_device_physical_effect_control(iface, (BYTE)(i & 3), PID_USAGE_OP_EFFECT_START, 1); break;
        }
        i++;
    }
    return NULL;
}

static void test_c3_h13_winebus_sdl_stop_vs_events_and_haptics(void)
{
    for (int iter = 0; iter < 80; iter++)
    {
        struct sdl_device *dev = calloc(1, sizeof(*dev));
        assert(dev != NULL);
        list_init(&dev->unix_device.entry);
        dev->id = 100 + iter;
        dev->haptic_effect_id = -1;
        for (unsigned int k = 0; k < ARRAY_SIZE(dev->effect_ids); k++)
            dev->effect_ids[k] = -1;

        /* Alternate between joystick rumble and SDL_Haptic leftright modes */
        dev->effect_support = ((iter & 1) ? WINE_SDL_JOYSTICK_RUMBLE : SDL_HAPTIC_LEFTRIGHT) |
                              SDL_HAPTIC_SINE | SDL_HAPTIC_STATUS;

        dev->sdl_joystick = calloc(1, sizeof(*dev->sdl_joystick));
        dev->sdl_haptic   = calloc(1, sizeof(*dev->sdl_haptic));
        assert(dev->sdl_joystick && dev->sdl_haptic);
        dev->sdl_joystick->magic = SDL_MAGIC_JOY;
        dev->sdl_haptic->magic   = SDL_MAGIC_HAPT;

        pthread_mutex_lock(&sdl_cs);
        list_add_tail(&device_list, &dev->unix_device.entry);
        pthread_mutex_unlock(&sdl_cs);

        assert(sdl_device_start(&dev->unix_device) == STATUS_SUCCESS);

        struct sdl_race_ctx ctx = { .dev = dev, .id = dev->id };
        atomic_store(&ctx.stop_workers, false);

        pthread_t t_ev, t_hap;
        assert(pthread_create(&t_ev, NULL, sdl_event_poll_worker, &ctx) == 0);
        assert(pthread_create(&t_hap, NULL, sdl_haptics_control_worker, &ctx) == 0);

        /* Let event & haptics threads hammer the device before stopping concurrently */
        for (int spin = 0; spin < 20; spin++) sched_yield();

        /* Real sdl_device_stop: detaches & NULLs handles under sdl_cs, then frees them! */
        sdl_device_stop(&dev->unix_device);

        /* Keep hammering briefly AFTER stop to ensure post-stop haptics/events see NULL/!started */
        for (int spin = 0; spin < 20; spin++) sched_yield();

        atomic_store_explicit(&ctx.stop_workers, true, memory_order_release);
        pthread_join(t_ev, NULL);
        pthread_join(t_hap, NULL);

        assert(dev->started == FALSE);
        assert(dev->sdl_joystick == NULL && dev->sdl_controller == NULL && dev->sdl_haptic == NULL);
        free(dev);
    }

    assert(device_list.next == &device_list);
    puts("PASS C3/H13: winebus sdl_device_stop vs SDL event thread + HID haptics (zero UAF, zero race)");
}

/* =========================================================================
 * Main entry point
 * ========================================================================= */

int main(void)
{
    alarm(60);
    test_h6_fls_reentrancy_and_concurrency();
    test_h8_prefer_native_warn_saturation();
    test_c2_coreaudio_alive_cb_vs_release();
    test_m9_winemac_cached_using_input_method();
    test_l4_winemac_quit_callback_reentrant_reply();
    test_c3_h13_winebus_sdl_stop_vs_events_and_haptics();
    puts("ALL PROTON RACE REGRESSION TESTS PASSED");
    return 0;
}
