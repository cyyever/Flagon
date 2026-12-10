/* Exercise msync_abi.h generation/alive helpers, REAL msync_try_grab /
 * msync_ungrab wakeup + abandoned-rollback semantics (C1), REAL msync_wait_all
 * / msync_wait_objects duplicate-shm_idx rejection + zero-timeout rollback
 * termination (M3), and concurrent abandon vs release mutex ownership under
 * ASan+UBSan and TSan. */
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "wine/msync_abi.h"

/* Minimal Win32/ntdll host doubles for verbatim msync_private.h & msync_select.c */
typedef uint32_t DWORD;
typedef uint64_t ULONGLONG;
typedef int64_t LONGLONG;
typedef int32_t NTSTATUS;
typedef uint8_t BOOLEAN;
typedef void *HANDLE;

typedef union {
    LONGLONG QuadPart;
} LARGE_INTEGER;

#define TRUE 1
#define FALSE 0
#define MAXIMUM_WAIT_OBJECTS 64
#define SYNCHRONIZE 0x00100000u
#define TIMEOUT_INFINITE ((LONGLONG)0x8000000000000000LL)
#define TICKSPERSEC 10000000LL

#define STATUS_SUCCESS              ((NTSTATUS)0x00000000)
#define STATUS_ABANDONED            ((NTSTATUS)0x00000080)
#define STATUS_ABANDONED_WAIT_0     ((NTSTATUS)0x00000080)
#define STATUS_USER_APC             ((NTSTATUS)0x000000C0)
#define STATUS_TIMEOUT              ((NTSTATUS)0x00000102)
#define STATUS_PENDING              ((NTSTATUS)0x00000103)
#define STATUS_INVALID_PARAMETER    ((NTSTATUS)0xC000000D)
#define STATUS_ACCESS_DENIED        ((NTSTATUS)0xC0000022)
#define STATUS_OBJECT_TYPE_MISMATCH ((NTSTATUS)0xC0000024)

#define TRACE(...) ((void)0)
#define ERR(...) ((void)0)
#define TRACE_ON(ch) 0

struct sim_slot
{
    atomic_int word0;
    atomic_int word1;
    atomic_int alive_gen;
    atomic_int regcount;
};
static_assert(sizeof(struct sim_slot) == MSYNC_SHM_SLOT_SIZE);

static atomic_int g_wake_calls;
static atomic_int g_slot_wakes[64];
static pthread_mutex_t g_wait_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wait_cv = PTHREAD_COND_INITIALIZER;
static _Thread_local DWORD g_current_tid = 0x10;

static void sim_signal_all(struct sim_slot *slot)
{
    (void)slot;
    atomic_fetch_add_explicit(&g_wake_calls, 1, memory_order_seq_cst);
}

static DWORD GetCurrentThreadId(void)
{
    return g_current_tid;
}

static void NtQuerySystemTime(LARGE_INTEGER *now)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    now->QuadPart = (LONGLONG)ts.tv_sec * TICKSPERSEC + (LONGLONG)(ts.tv_nsec / 100);
}

#include "msync-ops-part1.inc"

/* Test double for msync_signal_all_obj: records wakes and notifies waiting threads. */
static inline void msync_signal_all_obj(const struct msync *obj)
{
    atomic_fetch_add_explicit(&g_wake_calls, 1, memory_order_seq_cst);
    if (obj->shm_idx < 64u)
        atomic_fetch_add_explicit(&g_slot_wakes[obj->shm_idx], 1, memory_order_seq_cst);
    pthread_mutex_lock(&g_wait_mu);
    pthread_cond_broadcast(&g_wait_cv);
    pthread_mutex_unlock(&g_wait_mu);
}

#include "msync-ops-part2.inc"

/* Mock handle table for msync_wait_objects tests */
static struct msync g_handle_table[64];
static bool g_handle_valid[64];
static atomic_int g_wait_any_calls;
static atomic_int g_single_wait_calls;

static void reset_handle_table(void)
{
    memset(g_handle_table, 0, sizeof(g_handle_table));
    memset(g_handle_valid, 0, sizeof(g_handle_valid));
    atomic_store(&g_wait_any_calls, 0);
    atomic_store(&g_single_wait_calls, 0);
}

static HANDLE register_handle(unsigned int slot_handle_id, const struct msync *obj)
{
    assert(slot_handle_id > 0 && slot_handle_id < 64);
    g_handle_table[slot_handle_id] = *obj;
    g_handle_valid[slot_handle_id] = true;
    return (HANDLE)(uintptr_t)slot_handle_id;
}

static NTSTATUS msync_get_object(HANDLE handle, struct msync *out)
{
    uintptr_t id = (uintptr_t)handle;
    if (id == 0 || id >= 64 || !g_handle_valid[id])
        return STATUS_INVALID_PARAMETER;
    *out = g_handle_table[id];
    return STATUS_SUCCESS;
}

static bool init_apc_obj(struct msync *apc_obj)
{
    (void)apc_obj;
    return false;
}

static NTSTATUS msync_wait_user_apc(void)
{
    return STATUS_USER_APC;
}

static NTSTATUS msync_wait_any(
    DWORD count, const HANDLE *handles, struct msync **objs, struct msync *apc_obj,
    BOOLEAN alertable, const LARGE_INTEGER *timeout, ULONGLONG end, int current_tid)
{
    (void)handles; (void)apc_obj; (void)alertable; (void)timeout; (void)end;
    atomic_fetch_add_explicit(&g_wait_any_calls, 1, memory_order_relaxed);
    for (DWORD i = 0; i < count; i++)
    {
        if (!objs[i]) continue;
        NTSTATUS st = msync_try_grab(objs[i], current_tid);
        if (st == STATUS_SUCCESS) return (NTSTATUS)i;
        if (st == STATUS_ABANDONED) return (NTSTATUS)(STATUS_ABANDONED_WAIT_0 + i);
    }
    return STATUS_TIMEOUT;
}

static NTSTATUS msync_do_single_wait(
    struct msync *obj, struct msync *apc_obj, ULONGLONG *end, BOOLEAN alertable, int tid)
{
    (void)apc_obj; (void)alertable;
    atomic_fetch_add_explicit(&g_single_wait_calls, 1, memory_order_relaxed);
    if (msync_ready(obj, tid))
        return STATUS_PENDING;
    if (end)
    {
        LARGE_INTEGER now;
        NtQuerySystemTime(&now);
        if ((ULONGLONG)now.QuadPart >= *end)
            return STATUS_TIMEOUT;
    }
    sched_yield();
    return STATUS_PENDING;
}

#include "msync-select.inc"

/* =========================================================================
 * Original tests: alive_gen lifecycle, semaphore CAS, abandon-vs-release
 * ========================================================================= */

static void test_alive_gen_lifecycle(void)
{
    struct sim_slot slot = {};
    uint32_t g1 = msync_next_alive_gen(0);
    assert(msync_alive_is_live(g1));
    assert(msync_alive_gen(g1) == 1u);
    atomic_store_explicit(&slot.alive_gen, (int)g1, memory_order_seq_cst);

    /* Destroy: clear bit 0, preserve generation (IOCP close-before-wake semantics). */
    atomic_fetch_and_explicit(&slot.alive_gen, ~(int)MSYNC_ALIVE_BIT, memory_order_seq_cst);
    uint32_t dead1 = (uint32_t)atomic_load_explicit(&slot.alive_gen, memory_order_acquire);
    assert(!msync_alive_is_live(dead1));
    assert(msync_alive_gen(dead1) == msync_alive_gen(g1));

    /* Reallocate: generation advances so stale handle (g1) cannot match g2. */
    uint32_t g2 = msync_next_alive_gen(dead1);
    assert(msync_alive_is_live(g2));
    assert(msync_alive_gen(g2) == 2u);
    assert(msync_alive_gen(g2) != msync_alive_gen(g1));
}

struct sem_ctx
{
    struct sim_slot *slot;
    atomic_int *guarded;
    atomic_int *acquired;
    int iters;
};

static void *sem_worker(void *arg)
{
    struct sem_ctx *c = arg;
    for (int i = 0; i < c->iters; i++)
    {
        int cur = atomic_load_explicit(&c->slot->word0, memory_order_relaxed);
        bool got = false;
        while (cur > 0)
        {
            if (atomic_compare_exchange_weak_explicit(
                    &c->slot->word0, &cur, cur - 1,
                    memory_order_acq_rel, memory_order_relaxed))
            {
                got = true;
                break;
            }
        }
        if (got)
        {
            int v = atomic_load_explicit(c->guarded, memory_order_relaxed);
            atomic_store_explicit(c->guarded, v + 1, memory_order_relaxed);
            atomic_fetch_add_explicit(c->acquired, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&c->slot->word0, 1, memory_order_seq_cst);
        }
    }
    return NULL;
}

static void test_semaphore_grab_retry_and_ordering(void)
{
    struct sim_slot slot = {};
    atomic_store_explicit(&slot.word0, 1, memory_order_seq_cst);
    atomic_store_explicit(&slot.alive_gen, (int)msync_next_alive_gen(0), memory_order_seq_cst);

    const int nthreads = 4;
    const int iters = 20000;
    atomic_int guarded_data = 0;
    atomic_int acquired_total = 0;
    struct sem_ctx ctx = { &slot, &guarded_data, &acquired_total, iters };

    pthread_t th[4];
    for (int t = 0; t < nthreads; t++)
        assert(pthread_create(&th[t], NULL, sem_worker, &ctx) == 0);
    for (int t = 0; t < nthreads; t++)
        pthread_join(th[t], NULL);

    assert(atomic_load(&slot.word0) == 1);
    assert(atomic_load(&guarded_data) == atomic_load(&acquired_total));
    assert(atomic_load(&acquired_total) > 0);
}

struct abandon_ctx
{
    struct sim_slot *slot;
    atomic_int active_owners;
    atomic_int violations;
    atomic_int start;
};

static void *abandon_victim_thread(void *arg)
{
    struct abandon_ctx *c = arg;
    const int tid = 0x10;
    while (!atomic_load_explicit(&c->start, memory_order_acquire)) {}
    for (int i = 0; i < 10000; i++)
    {
        int owner = 0;
        if (!atomic_compare_exchange_strong_explicit(&c->slot->word0, &owner, tid,
                                                     memory_order_acq_rel, memory_order_relaxed))
        {
            if (owner != ~0 || !atomic_compare_exchange_strong_explicit(
                    &c->slot->word0, &owner, tid, memory_order_acq_rel, memory_order_relaxed))
                continue;
        }
        atomic_store_explicit(&c->slot->word1, 1, memory_order_release);
        if (atomic_fetch_add_explicit(&c->active_owners, 1, memory_order_seq_cst) != 0)
            atomic_fetch_add_explicit(&c->violations, 1, memory_order_relaxed);
        atomic_fetch_sub_explicit(&c->active_owners, 1, memory_order_seq_cst);
        int expected = tid;
        if (atomic_compare_exchange_strong_explicit(&c->slot->word0, &expected, 0,
                                                    memory_order_seq_cst, memory_order_relaxed))
            sim_signal_all(c->slot);
    }
    return NULL;
}

static void *abandon_server_thread(void *arg)
{
    struct abandon_ctx *c = arg;
    const int victim_tid = 0x10;
    while (!atomic_load_explicit(&c->start, memory_order_acquire)) {}
    for (int i = 0; i < 10000; i++)
    {
        int expected = victim_tid;
        if (atomic_compare_exchange_strong_explicit(&c->slot->word0, &expected, ~0,
                                                    memory_order_seq_cst, memory_order_relaxed))
            sim_signal_all(c->slot);
    }
    return NULL;
}

static void *abandon_competitor_thread(void *arg)
{
    struct abandon_ctx *c = arg;
    const int tid = 0x20;
    while (!atomic_load_explicit(&c->start, memory_order_acquire)) {}
    for (int i = 0; i < 10000; i++)
    {
        int owner = 0;
        if (!atomic_compare_exchange_strong_explicit(&c->slot->word0, &owner, tid,
                                                     memory_order_acq_rel, memory_order_relaxed))
        {
            if (owner != ~0 || !atomic_compare_exchange_strong_explicit(
                    &c->slot->word0, &owner, tid, memory_order_acq_rel, memory_order_relaxed))
                continue;
        }
        atomic_store_explicit(&c->slot->word1, 1, memory_order_release);
        assert(atomic_load_explicit(&c->slot->word1, memory_order_acquire) == 1);
        int expected = tid;
        assert(atomic_compare_exchange_strong_explicit(&c->slot->word0, &expected, 0,
                                                       memory_order_seq_cst, memory_order_relaxed));
        sim_signal_all(c->slot);
    }
    return NULL;
}

static void test_abandon_vs_release_mutex(void)
{
    struct sim_slot slot = {};
    atomic_store_explicit(&slot.alive_gen, (int)msync_next_alive_gen(0), memory_order_seq_cst);
    struct abandon_ctx ctx = { .slot = &slot };
    pthread_t t_victim, t_srv, t_comp;
    assert(pthread_create(&t_victim, NULL, abandon_victim_thread, &ctx) == 0);
    assert(pthread_create(&t_srv, NULL, abandon_server_thread, &ctx) == 0);
    assert(pthread_create(&t_comp, NULL, abandon_competitor_thread, &ctx) == 0);
    atomic_store_explicit(&ctx.start, 1, memory_order_release);
    pthread_join(t_victim, NULL);
    pthread_join(t_srv, NULL);
    pthread_join(t_comp, NULL);
    assert(atomic_load(&ctx.violations) == 0);
}

/* =========================================================================
 * C1: Real msync_ungrab rollback on auto-reset event, semaphore, and
 *     abandoned mutex — verifies signal_all wakeup fires AND abandoned ~0
 *     is preserved on rollback, plus multi-threaded WaitAll rollback stress.
 * ========================================================================= */

static struct msync make_obj(struct sim_slot *slot, enum msync_type type, unsigned int shm_idx)
{
    uint32_t gen = msync_next_alive_gen(0);
    atomic_store_explicit(&slot->alive_gen, (int)gen, memory_order_seq_cst);
    atomic_store_explicit(&slot->regcount, 1, memory_order_seq_cst);
    struct msync obj = {
        .shm = slot,
        .type = type,
        .shm_idx = shm_idx,
        .access = SYNCHRONIZE,
        .alive_gen = gen,
    };
    return obj;
}

static void test_msync_ungrab_wakeup_and_abandoned_rollback(void)
{
    /* 1. Auto-reset event: grab consumes signal, ungrab restores + signals wake */
    {
        struct sim_slot slot = {};
        atomic_store_explicit(&slot.word0, 1, memory_order_seq_cst);
        struct msync ev = make_obj(&slot, MSYNC_AUTO_EVENT, 1);
        atomic_store(&g_slot_wakes[1], 0);

        assert(msync_try_grab(&ev, 0x10) == STATUS_SUCCESS);
        assert(atomic_load(&slot.word0) == 0);

        msync_ungrab(&ev, 0x10, false);
        assert(atomic_load(&slot.word0) == 1);
        assert(atomic_load(&g_slot_wakes[1]) == 1);
    }

    /* 2. Semaphore: grab decrements count, ungrab increments + signals wake */
    {
        struct sim_slot slot = {};
        atomic_store_explicit(&slot.word0, 1, memory_order_seq_cst);
        atomic_store_explicit(&slot.word1, 4, memory_order_seq_cst);
        struct msync sem = make_obj(&slot, MSYNC_SEMAPHORE, 2);
        atomic_store(&g_slot_wakes[2], 0);

        assert(msync_try_grab(&sem, 0x10) == STATUS_SUCCESS);
        assert(atomic_load(&slot.word0) == 0);

        msync_ungrab(&sem, 0x10, false);
        assert(atomic_load(&slot.word0) == 1);
        assert(atomic_load(&g_slot_wakes[2]) == 1);
    }

    /* 3. Normal & recursive mutex: recursive ungrab decrements count without wake;
     *    final ungrab releases tid -> 0 and fires signal_all wake. */
    {
        struct sim_slot slot = {};
        struct msync mtx = make_obj(&slot, MSYNC_MUTEX, 3);
        atomic_store(&g_slot_wakes[3], 0);

        assert(msync_try_grab(&mtx, 0x10) == STATUS_SUCCESS);
        assert(msync_try_grab(&mtx, 0x10) == STATUS_SUCCESS);
        assert(atomic_load(&slot.word0) == 0x10 && atomic_load(&slot.word1) == 2);

        msync_ungrab(&mtx, 0x10, false);
        assert(atomic_load(&slot.word0) == 0x10 && atomic_load(&slot.word1) == 1);
        assert(atomic_load(&g_slot_wakes[3]) == 0);

        msync_ungrab(&mtx, 0x10, false);
        assert(atomic_load(&slot.word0) == 0);
        assert(atomic_load(&g_slot_wakes[3]) == 1);
    }

    /* 4. Abandoned mutex (C1): try_grab returns STATUS_ABANDONED; ungrab with
     *    was_abandoned=true MUST restore tid=~0 (NOT 0!) AND fire signal_all wake. */
    {
        struct sim_slot slot = {};
        atomic_store_explicit(&slot.word0, ~0, memory_order_seq_cst);
        atomic_store_explicit(&slot.word1, 0, memory_order_seq_cst);
        struct msync mtx = make_obj(&slot, MSYNC_MUTEX, 4);
        atomic_store(&g_slot_wakes[4], 0);

        assert(msync_try_grab(&mtx, 0x10) == STATUS_ABANDONED);
        assert(atomic_load(&slot.word0) == 0x10 && atomic_load(&slot.word1) == 1);

        msync_ungrab(&mtx, 0x10, true);
        assert(atomic_load(&slot.word0) == ~0);
        assert(atomic_load(&g_slot_wakes[4]) == 1);

        /* Next waiter must STILL observe STATUS_ABANDONED! */
        assert(msync_try_grab(&mtx, 0x20) == STATUS_ABANDONED);
        assert(atomic_load(&slot.word0) == 0x20);
        msync_ungrab(&mtx, 0x20, false);
        assert(atomic_load(&slot.word0) == 0);
    }

    /* 5. Stale generation: ungrab must NOT mutate a reallocated slot or wake */
    {
        struct sim_slot slot = {};
        struct msync ev = make_obj(&slot, MSYNC_AUTO_EVENT, 5);
        atomic_store_explicit(&slot.word0, 0, memory_order_seq_cst);
        /* Advance slot generation as if closed & reallocated */
        uint32_t next_gen = msync_next_alive_gen(ev.alive_gen);
        atomic_store_explicit(&slot.alive_gen, (int)next_gen, memory_order_seq_cst);
        atomic_store(&g_slot_wakes[5], 0);

        msync_ungrab(&ev, 0x10, false);
        assert(atomic_load(&slot.word0) == 0);
        assert(atomic_load(&g_slot_wakes[5]) == 0);
    }
}

/* =========================================================================
 * M3: Duplicate underlying shm_idx rejection in WaitAll + zero-timeout
 *     rollback termination + multi-threaded rollback wakeup verification.
 * ========================================================================= */

struct waitall_race_ctx
{
    struct sim_slot ev_slot;
    struct sim_slot sem_slot;
    struct sim_slot mtx_slot;
    struct sim_slot blocker_slot;
    struct msync ev_obj;
    struct msync sem_obj;
    struct msync mtx_obj;
    struct msync blocker_obj;
    atomic_bool stop;
    atomic_int rollbacks_observed;
    atomic_int waiter_saw_abandoned;
};

static void *blocker_stealer_thread(void *arg)
{
    struct waitall_race_ctx *c = arg;
    /* Rapidly toggle blocker_slot between signaled (1) and unsignaled (0) so
     * msync_wait_all passes the msync_ready() check and then fails to grab
     * blocker_slot, triggering msync_ungrab rollback on ev/sem/abandoned-mtx! */
    while (!atomic_load_explicit(&c->stop, memory_order_acquire))
    {
        atomic_store_explicit(&c->blocker_slot.word0, 1, memory_order_seq_cst);
        atomic_store_explicit(&c->blocker_slot.word0, 0, memory_order_seq_cst);
    }
    return NULL;
}

static void *abandoned_observer_thread(void *arg)
{
    struct waitall_race_ctx *c = arg;
    g_current_tid = 0x30;
    /* Wait for wakeups from msync_ungrab on mtx_obj and verify that whenever
     * we acquire mtx_obj after a rollback, it is STILL abandoned (~0)! */
    for (int i = 0; i < 64 && !atomic_load_explicit(&c->stop, memory_order_acquire); i++)
    {
        int prev_wakes = atomic_load_explicit(&g_slot_wakes[12], memory_order_acquire);
        pthread_mutex_lock(&g_wait_mu);
        while (atomic_load_explicit(&g_slot_wakes[12], memory_order_acquire) == prev_wakes &&
               !atomic_load_explicit(&c->stop, memory_order_acquire))
        {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_nsec += 2000000L; /* 2ms */
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
            pthread_cond_timedwait(&g_wait_cv, &g_wait_mu, &ts);
        }
        pthread_mutex_unlock(&g_wait_mu);
        if (atomic_load_explicit(&c->stop, memory_order_acquire)) break;

        NTSTATUS st = msync_try_grab(&c->mtx_obj, 0x30);
        if (st == STATUS_ABANDONED)
        {
            atomic_fetch_add_explicit(&c->waiter_saw_abandoned, 1, memory_order_relaxed);
            /* Restore abandoned state so the stress loop can keep testing */
            msync_ungrab(&c->mtx_obj, 0x30, true);
        }
        else if (st == STATUS_SUCCESS)
        {
            /* Must NEVER observe non-abandoned (~0 lost) during this test! */
            assert(0 && "abandoned mutex lost ~0 state on rollback!");
        }
    }
    return NULL;
}

static void test_wait_all_duplicate_shm_idx_and_zero_timeout_rollback(void)
{
    reset_handle_table();
    g_current_tid = 0x10;

    /* Part A: Duplicate handle and duplicate underlying shm_idx rejection in WaitAll (M3) */
    struct sim_slot slot_a = {}, slot_b = {};
    atomic_store(&slot_a.word0, 1);
    atomic_store(&slot_b.word0, 1);
    struct msync obj_a = make_obj(&slot_a, MSYNC_AUTO_EVENT, 20);
    struct msync obj_a_dup = obj_a; /* distinct HANDLE, SAME underlying shm_idx=20 */
    struct msync obj_b = make_obj(&slot_b, MSYNC_AUTO_EVENT, 21);

    HANDLE h_a1 = register_handle(1, &obj_a);
    HANDLE h_a2 = register_handle(2, &obj_a_dup);
    HANDLE h_b  = register_handle(3, &obj_b);

    LARGE_INTEGER zero_to = { .QuadPart = 0 };

    /* 1. Identical handle duplicated in WaitAll -> STATUS_INVALID_PARAMETER */
    HANDLE dup_same[2] = { h_a1, h_a1 };
    assert(msync_wait_objects(2, dup_same, FALSE, FALSE, &zero_to) == STATUS_INVALID_PARAMETER);
    /* Must NOT have consumed slot_a */
    assert(atomic_load(&slot_a.word0) == 1);

    /* 2. Distinct handles sharing underlying shm_idx in WaitAll -> STATUS_INVALID_PARAMETER */
    HANDLE dup_shm[3] = { h_a1, h_b, h_a2 };
    assert(msync_wait_objects(3, dup_shm, FALSE, FALSE, &zero_to) == STATUS_INVALID_PARAMETER);
    assert(atomic_load(&slot_a.word0) == 1 && atomic_load(&slot_b.word0) == 1);

    /* 3. Distinct handles sharing shm_idx in WaitAny -> ALLOWED (succeeds on index 0) */
    assert(msync_wait_objects(2, (HANDLE[]){ h_a1, h_a2 }, TRUE, FALSE, &zero_to) == STATUS_SUCCESS);
    assert(atomic_load(&g_wait_any_calls) == 1);
    assert(atomic_load(&slot_a.word0) == 0);

    /* Part B: Zero-timeout WaitAll rollback termination + C1 abandoned & wakeup stress */
    struct waitall_race_ctx ctx = {};
    atomic_store(&ctx.ev_slot.word0, 1);
    atomic_store(&ctx.sem_slot.word0, 1);
    atomic_store(&ctx.sem_slot.word1, 1);
    atomic_store(&ctx.mtx_slot.word0, ~0);
    atomic_store(&ctx.blocker_slot.word0, 0);

    ctx.ev_obj      = make_obj(&ctx.ev_slot,      MSYNC_AUTO_EVENT, 10);
    ctx.sem_obj     = make_obj(&ctx.sem_slot,     MSYNC_SEMAPHORE,  11);
    ctx.mtx_obj     = make_obj(&ctx.mtx_slot,     MSYNC_MUTEX,      12);
    ctx.blocker_obj = make_obj(&ctx.blocker_slot, MSYNC_AUTO_EVENT, 13);

    atomic_store(&g_slot_wakes[10], 0);
    atomic_store(&g_slot_wakes[11], 0);
    atomic_store(&g_slot_wakes[12], 0);

    HANDLE h_ev  = register_handle(10, &ctx.ev_obj);
    HANDLE h_sem = register_handle(11, &ctx.sem_obj);
    HANDLE h_mtx = register_handle(12, &ctx.mtx_obj);
    HANDLE h_blk = register_handle(13, &ctx.blocker_obj);
    HANDLE all_handles[4] = { h_ev, h_sem, h_mtx, h_blk };

    /* First verify deterministic zero-timeout when blocker is unsignaled -> immediate STATUS_TIMEOUT */
    assert(msync_wait_objects(4, all_handles, FALSE, FALSE, &zero_to) == STATUS_TIMEOUT);
    assert(atomic_load(&ctx.ev_slot.word0) == 1);
    assert(atomic_load(&ctx.sem_slot.word0) == 1);
    assert(atomic_load(&ctx.mtx_slot.word0) == ~0);

    /* Now race blocker_stealer_thread + abandoned_observer_thread against zero-timeout WaitAll.
     * Every WaitAll with zero_to MUST terminate immediately (never spin-hang!), and whenever
     * rollback happens on ev/sem/mtx, wakes fire and abandoned ~0 is preserved! */
    pthread_t t_steal, t_obs;
    assert(pthread_create(&t_steal, NULL, blocker_stealer_thread, &ctx) == 0);
    assert(pthread_create(&t_obs, NULL, abandoned_observer_thread, &ctx) == 0);

    int successes = 0, timeouts = 0;
    for (int iter = 0; iter < 4000; iter++)
    {
        int w_before = atomic_load_explicit(&g_slot_wakes[12], memory_order_acquire);
        NTSTATUS st = msync_wait_objects(4, all_handles, FALSE, FALSE, &zero_to);
        if (st == STATUS_ABANDONED)
        {
            successes++;
            /* Restore all grabbed objects (keeping mtx abandoned for next iter) */
            msync_ungrab(&ctx.ev_obj, 0x10, false);
            msync_ungrab(&ctx.sem_obj, 0x10, false);
            msync_ungrab(&ctx.mtx_obj, 0x10, true);
        }
        else
        {
            assert(st == STATUS_TIMEOUT);
            timeouts++;
            if (atomic_load_explicit(&g_slot_wakes[12], memory_order_acquire) > w_before)
                atomic_fetch_add_explicit(&ctx.rollbacks_observed, 1, memory_order_relaxed);
        }
        if (atomic_load(&ctx.rollbacks_observed) >= 20 && timeouts >= 200)
            break;
    }

    atomic_store_explicit(&ctx.stop, true, memory_order_release);
    pthread_mutex_lock(&g_wait_mu);
    pthread_cond_broadcast(&g_wait_cv);
    pthread_mutex_unlock(&g_wait_mu);
    pthread_join(t_steal, NULL);
    pthread_join(t_obs, NULL);

    /* Final state invariant: ev=1, sem=1, mtx=~0 (never corrupted to 0!) */
    assert(atomic_load(&ctx.ev_slot.word0) == 1);
    assert(atomic_load(&ctx.sem_slot.word0) == 1);
    assert(atomic_load(&ctx.mtx_slot.word0) == ~0);
    assert(timeouts > 0);
    /* If we actually hit mid-grab rollbacks (not just pre-grab ready fails), wakes must match */
    if (atomic_load(&ctx.rollbacks_observed) > 0)
    {
        assert(atomic_load(&g_slot_wakes[10]) > 0);
        assert(atomic_load(&g_slot_wakes[11]) > 0);
        assert(atomic_load(&g_slot_wakes[12]) > 0);
    }
    (void)successes;

    /* Part C: Expired positive absolute timeout after rollback terminates cleanly */
    LARGE_INTEGER now, past;
    NtQuerySystemTime(&now);
    past.QuadPart = now.QuadPart - TICKSPERSEC; /* already in the past */
    atomic_store(&ctx.blocker_slot.word0, 0);
    assert(msync_wait_objects(4, all_handles, FALSE, FALSE, &past) == STATUS_TIMEOUT);
}

int main(void)
{
    alarm(60);
    test_alive_gen_lifecycle();
    test_semaphore_grab_retry_and_ordering();
    test_abandon_vs_release_mutex();
    test_msync_ungrab_wakeup_and_abandoned_rollback();
    test_wait_all_duplicate_shm_idx_and_zero_timeout_rollback();
    puts("PASS: MSync alive_gen, semaphore CAS, abandon-vs-release, ungrab wakeup/abandoned (C1), and WaitAll dup/zero-timeout rollback (M3)");
    return 0;
}
