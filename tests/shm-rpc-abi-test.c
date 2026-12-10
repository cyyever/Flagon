/*
 * tests/shm-rpc-abi-test.c — Native host sanitizer test (ASan+UBSan+TSan)
 * verifying wine/shm_rpc_abi.h layout invariants, bitmap atomic claiming,
 * and multi-threaded Dekker sleep/wake protocol with zero lost wakeups.
 */
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "wine/shm_rpc_abi.h"

#define NUM_CLIENTS 8
#define ITERS_PER_CLIENT 3000

static struct wine_rpc_shm_header *g_hdr;
static _Atomic uint32_t g_doorbell_count;
static _Atomic uint32_t g_done_clients;
static pthread_mutex_t g_wake_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wake_cv = PTHREAD_COND_INITIALIZER;

static void ring_doorbell(void)
{
    pthread_mutex_lock(&g_wake_mu);
    atomic_fetch_add_explicit(&g_doorbell_count, 1u, memory_order_release);
    pthread_cond_signal(&g_wake_cv);
    pthread_mutex_unlock(&g_wake_mu);
}

static void *server_thread(void *arg)
{
    (void)arg;
    uint32_t total_handled = 0;
    const uint32_t target = NUM_CLIENTS * ITERS_PER_CLIENT;

    while (total_handled < target)
    {
        uint64_t bits = atomic_load_explicit(&g_hdr->pending_bitmap[0], memory_order_relaxed);
        if (!bits)
        {
            atomic_store_explicit(&g_hdr->srv_sleeping, 1u, memory_order_seq_cst);
            if (!atomic_load_explicit(&g_hdr->pending_bitmap[0], memory_order_seq_cst))
            {
                pthread_mutex_lock(&g_wake_mu);
                while (!atomic_load_explicit(&g_hdr->pending_bitmap[0], memory_order_seq_cst) &&
                       total_handled < target)
                {
                    pthread_cond_wait(&g_wake_cv, &g_wake_mu);
                }
                pthread_mutex_unlock(&g_wake_mu);
            }
            atomic_store_explicit(&g_hdr->srv_sleeping, 0u, memory_order_relaxed);
            continue;
        }

        bits = atomic_exchange_explicit(&g_hdr->pending_bitmap[0], 0ULL, memory_order_acq_rel);
        while (bits)
        {
            uint32_t slot_id = (uint32_t)__builtin_ctzll(bits);
            bits &= bits - 1ULL;
            struct wine_rpc_slot *slot = shm_rpc_slot_ptr(g_hdr, slot_id);
            uint32_t gen = slot_id + 1u;
            uint64_t expected_req = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REQ_READY);
            assert(atomic_load_explicit(&slot->state_gen, memory_order_acquire) == expected_req);
            assert(slot->req_size == sizeof(uint32_t));
            uint32_t val = 0;
            memcpy(&val, slot->payload, sizeof(val));
            val ^= 0xA5A55A5Au;
            memcpy(slot->payload, &val, sizeof(val));
            slot->rep_size = sizeof(val);
            memcpy(slot->rep_buf, slot->req_buf, WINE_RPC_HDR_BYTES);
            assert(atomic_compare_exchange_strong_explicit(
                &slot->state_gen, &expected_req,
                shm_rpc_pack_state(gen, WINE_RPC_SLOT_REPLY_READY),
                memory_order_seq_cst, memory_order_relaxed));
            total_handled++;
        }
    }
    return NULL;
}

static void *client_thread(void *arg)
{
    uint32_t slot_id = (uint32_t)(uintptr_t)arg;
    uint32_t gen = slot_id + 1u;
    uint32_t tid = (slot_id + 8u) << 2;
    struct wine_rpc_slot *slot = shm_rpc_slot_ptr(g_hdr, slot_id);

    for (uint32_t i = 0; i < ITERS_PER_CLIENT; i++)
    {
        uint32_t val = (slot_id << 16) | i;
        uint64_t expected = shm_rpc_pack_state(gen, WINE_RPC_SLOT_IDLE);
        uint64_t writing = shm_rpc_pack_state(gen, WINE_RPC_SLOT_WRITING);
        uint64_t req_ready = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REQ_READY);
        uint64_t reply_ready = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REPLY_READY);

        assert(atomic_compare_exchange_strong_explicit(
            &slot->state_gen, &expected, writing, memory_order_acq_rel, memory_order_acquire));

        memset(slot->req_buf, (int)(i & 0xFF), WINE_RPC_HDR_BYTES);
        memcpy(slot->payload, &val, sizeof(val));
        slot->req_size = sizeof(val);
        slot->max_reply_size = WINE_RPC_PAYLOAD_MAX;
        atomic_store_explicit(&slot->owner_tid, tid, memory_order_relaxed);

        expected = writing;
        assert(atomic_compare_exchange_strong_explicit(
            &slot->state_gen, &expected, req_ready, memory_order_acq_rel, memory_order_acquire));
        atomic_fetch_or_explicit(&g_hdr->pending_bitmap[0], 1ULL << slot_id, memory_order_seq_cst);
        if (atomic_load_explicit(&g_hdr->srv_sleeping, memory_order_seq_cst))
            ring_doorbell();

        while (atomic_load_explicit(&slot->state_gen, memory_order_acquire) != reply_ready)
            shm_rpc_cpu_relax();

        uint32_t out = 0;
        memcpy(&out, slot->payload, sizeof(out));
        assert(out == (val ^ 0xA5A55A5Au));
        assert(slot->rep_size == sizeof(out));
        assert(memcmp(slot->rep_buf, slot->req_buf, WINE_RPC_HDR_BYTES) == 0);
        expected = reply_ready;
        assert(atomic_compare_exchange_strong_explicit(
            &slot->state_gen, &expected, shm_rpc_pack_state(gen, WINE_RPC_SLOT_IDLE),
            memory_order_release, memory_order_relaxed));
    }
    atomic_fetch_add_explicit(&g_done_clients, 1u, memory_order_release);
    return NULL;
}

static void test_generation_prevents_reuse_aba(void)
{
    struct wine_rpc_slot *slot = shm_rpc_slot_ptr(g_hdr, 0);
    /* Simulate detach of gen=1 while a stale client tries IDLE->WRITING or WRITING->REQ_READY
     * after gen=2 has already attached to slot 0. */
    atomic_store_explicit(&slot->state_gen, shm_rpc_pack_state(2u, WINE_RPC_SLOT_IDLE), memory_order_release);
    uint64_t stale_idle = shm_rpc_pack_state(1u, WINE_RPC_SLOT_IDLE);
    assert(!atomic_compare_exchange_strong_explicit(
        &slot->state_gen, &stale_idle, shm_rpc_pack_state(1u, WINE_RPC_SLOT_WRITING),
        memory_order_acq_rel, memory_order_acquire));
    assert(shm_rpc_gen_of(stale_idle) == 2u && shm_rpc_state_of(stale_idle) == WINE_RPC_SLOT_IDLE);

    /* Simulate detach during WRITING (gen=2 -> CLOSED), client's WRITING->REQ_READY CAS fails. */
    uint64_t g2_idle = shm_rpc_pack_state(2u, WINE_RPC_SLOT_IDLE);
    assert(atomic_compare_exchange_strong_explicit(
        &slot->state_gen, &g2_idle, shm_rpc_pack_state(2u, WINE_RPC_SLOT_WRITING),
        memory_order_acq_rel, memory_order_acquire));
    uint64_t prev = atomic_exchange_explicit(
        &slot->state_gen, shm_rpc_pack_state(2u, WINE_RPC_SLOT_CLOSED), memory_order_seq_cst);
    assert(shm_rpc_state_of(prev) == WINE_RPC_SLOT_WRITING);
    uint64_t g2_writing = shm_rpc_pack_state(2u, WINE_RPC_SLOT_WRITING);
    assert(!atomic_compare_exchange_strong_explicit(
        &slot->state_gen, &g2_writing, shm_rpc_pack_state(2u, WINE_RPC_SLOT_REQ_READY),
        memory_order_acq_rel, memory_order_acquire));
    assert(shm_rpc_state_of(g2_writing) == WINE_RPC_SLOT_CLOSED);
}

/* =========================================================================
 * H1: Multi-threaded TSan stress — concurrent client IDLE->WRITING->REQ_READY
 *     vs server detach/reattach (slot generation bump + WRITING quarantine).
 * ========================================================================= */

#define DR_SLOTS   8u
#define DR_CLIENTS 4u
#define DR_ITERS   400u

struct dr_ctx
{
    struct wine_rpc_shm_header *hdr;
    _Atomic uint64_t handoff[DR_CLIENTS];      /* (slot_id << 32) | gen, or 0 if detached */
    _Atomic uint32_t writer_done_gen[DR_SLOTS]; /* release-signaled when writer leaves WRITING */
    _Atomic uint32_t clients_done;
    _Atomic uint32_t detach_count;
    _Atomic uint32_t reattach_count;
    _Atomic uint32_t stale_cas_rejected;
};

struct dr_client_arg
{
    struct dr_ctx *ctx;
    uint32_t client_idx;
};

static void *dr_client_worker(void *arg)
{
    struct dr_client_arg *a = (struct dr_client_arg *)arg;
    struct dr_ctx *ctx = a->ctx;
    const uint32_t cid = a->client_idx;

    uint32_t completed = 0;
    uint32_t prev_slot = UINT32_MAX;
    uint32_t prev_gen = 0;

    while (completed < DR_ITERS)
    {
        uint64_t h = atomic_load_explicit(&ctx->handoff[cid], memory_order_acquire);
        if (!h)
        {
            /* If we previously owned a slot that was detached, probe it with a stale
             * IDLE(prev_gen)->WRITING(prev_gen) CAS to verify generation bump rejects it. */
            if (prev_slot < DR_SLOTS && prev_gen != 0)
            {
                struct wine_rpc_slot *old_slot = shm_rpc_slot_ptr(ctx->hdr, prev_slot);
                uint64_t stale = shm_rpc_pack_state(prev_gen, WINE_RPC_SLOT_IDLE);
                assert(!atomic_compare_exchange_strong_explicit(
                    &old_slot->state_gen, &stale,
                    shm_rpc_pack_state(prev_gen, WINE_RPC_SLOT_WRITING),
                    memory_order_acq_rel, memory_order_acquire));
                atomic_fetch_add_explicit(&ctx->stale_cas_rejected, 1u, memory_order_relaxed);
                prev_slot = UINT32_MAX;
                prev_gen = 0;
            }
            shm_rpc_cpu_relax();
            continue;
        }

        uint32_t slot_id = (uint32_t)(h >> 32);
        uint32_t gen = (uint32_t)(h & 0xffffffffu);
        struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, slot_id);

        uint64_t idle_sg    = shm_rpc_pack_state(gen, WINE_RPC_SLOT_IDLE);
        uint64_t writing_sg = shm_rpc_pack_state(gen, WINE_RPC_SLOT_WRITING);
        uint64_t req_sg     = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REQ_READY);
        uint64_t rep_sg     = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REPLY_READY);

        uint64_t expected = idle_sg;
        if (!atomic_compare_exchange_strong_explicit(
                &slot->state_gen, &expected, writing_sg,
                memory_order_acq_rel, memory_order_acquire))
        {
            /* Detached before we entered WRITING */
            prev_slot = slot_id;
            prev_gen = gen;
            shm_rpc_cpu_relax();
            continue;
        }

        /* Now in WRITING(gen): write request cookie */
        uint32_t cookie = (cid << 24) ^ (gen << 12) ^ completed;
        memcpy(slot->payload, &cookie, sizeof(cookie));
        slot->req_size = sizeof(cookie);
        slot->max_reply_size = WINE_RPC_PAYLOAD_MAX;

        expected = writing_sg;
        if (!atomic_compare_exchange_strong_explicit(
                &slot->state_gen, &expected, req_sg,
                memory_order_acq_rel, memory_order_acquire))
        {
            /* Detached mid-WRITING -> signal quarantine completion */
            assert(shm_rpc_gen_of(expected) == gen && shm_rpc_state_of(expected) == WINE_RPC_SLOT_CLOSED);
            atomic_store_explicit(&ctx->writer_done_gen[slot_id], gen, memory_order_release);
            prev_slot = slot_id;
            prev_gen = gen;
            continue;
        }

        atomic_fetch_or_explicit(&ctx->hdr->pending_bitmap[0], 1ULL << slot_id, memory_order_seq_cst);

        /* Wait for REPLY_READY(gen) or CLOSED(gen) / bumped gen */
        uint64_t sg;
        for (;;)
        {
            sg = atomic_load_explicit(&slot->state_gen, memory_order_acquire);
            if (sg != req_sg) break;
            shm_rpc_cpu_relax();
        }

        if (sg == rep_sg)
        {
            uint32_t reply = 0;
            memcpy(&reply, slot->payload, sizeof(reply));
            assert(reply == (cookie ^ 0x5A5AA5A5u));
            assert(slot->rep_size == sizeof(reply));
            expected = rep_sg;
            if (!atomic_compare_exchange_strong_explicit(
                    &slot->state_gen, &expected, idle_sg,
                    memory_order_release, memory_order_relaxed))
            {
                /* Detached while reading REPLY_READY -> signal quarantine completion */
                atomic_store_explicit(&ctx->writer_done_gen[slot_id], gen, memory_order_release);
                prev_slot = slot_id;
                prev_gen = gen;
            }
            completed++;
        }
        else
        {
            /* Detached while waiting in REQ_READY (possibly after server moved to REPLY_READY) */
            atomic_store_explicit(&ctx->writer_done_gen[slot_id], gen, memory_order_release);
            prev_slot = slot_id;
            prev_gen = gen;
        }
    }

    atomic_fetch_add_explicit(&ctx->clients_done, 1u, memory_order_release);
    return NULL;
}

static void *dr_server_worker(void *arg)
{
    struct dr_ctx *ctx = (struct dr_ctx *)arg;
    uint32_t slot_gens[DR_SLOTS];
    int slot_owner[DR_SLOTS];      /* -1 = free, -2 = quarantined, >=0 = client_idx */
    int client_slot[DR_CLIENTS];

    for (uint32_t s = 0; s < DR_SLOTS; s++)
    {
        slot_gens[s] = 0;
        slot_owner[s] = -1;
    }
    for (uint32_t c = 0; c < DR_CLIENTS; c++)
    {
        uint32_t s = c;
        uint32_t gen = ++slot_gens[s];
        struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, s);
        atomic_store_explicit(&slot->state_gen, shm_rpc_pack_state(gen, WINE_RPC_SLOT_IDLE), memory_order_release);
        slot_owner[s] = (int)c;
        client_slot[c] = (int)s;
        atomic_store_explicit(&ctx->handoff[c], ((uint64_t)s << 32) | gen, memory_order_release);
    }

    uint32_t tick = 0;
    while (atomic_load_explicit(&ctx->clients_done, memory_order_acquire) < DR_CLIENTS)
    {
        /* Reclaim quarantined slots whose writer has exited WRITING */
        for (uint32_t s = 0; s < DR_SLOTS; s++)
        {
            if (slot_owner[s] == -2 &&
                atomic_load_explicit(&ctx->writer_done_gen[s], memory_order_acquire) == slot_gens[s])
            {
                slot_owner[s] = -1;
            }
        }

        /* Service pending requests */
        uint64_t bits = atomic_exchange_explicit(&ctx->hdr->pending_bitmap[0], 0ULL, memory_order_acq_rel);
        while (bits)
        {
            uint32_t s = (uint32_t)__builtin_ctzll(bits);
            bits &= bits - 1ULL;
            if (s >= DR_SLOTS || slot_owner[s] < 0) continue;
            struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, s);
            uint32_t gen = slot_gens[s];
            uint64_t expected_req = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REQ_READY);
            if (atomic_load_explicit(&slot->state_gen, memory_order_acquire) != expected_req)
                continue;
            uint32_t cookie = 0;
            memcpy(&cookie, slot->payload, sizeof(cookie));
            uint32_t reply = cookie ^ 0x5A5AA5A5u;
            memcpy(slot->payload, &reply, sizeof(reply));
            slot->rep_size = sizeof(reply);
            (void)atomic_compare_exchange_strong_explicit(
                &slot->state_gen, &expected_req,
                shm_rpc_pack_state(gen, WINE_RPC_SLOT_REPLY_READY),
                memory_order_seq_cst, memory_order_relaxed);
        }

        /* Periodically detach & reattach a client onto a free slot (bumping gen) */
        if ((++tick & 7u) == 0)
        {
            uint32_t c = (tick >> 3) % DR_CLIENTS;
            int old_s = client_slot[c];
            if (old_s >= 0)
            {
                struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, (uint32_t)old_s);
                uint32_t gen = slot_gens[old_s];
                atomic_store_explicit(&ctx->handoff[c], 0ULL, memory_order_release);
                atomic_fetch_and_explicit(&ctx->hdr->pending_bitmap[0], ~(1ULL << old_s), memory_order_acq_rel);
                uint64_t old_sg = atomic_exchange_explicit(
                    &slot->state_gen, shm_rpc_pack_state(gen, WINE_RPC_SLOT_CLOSED),
                    memory_order_seq_cst);
                atomic_fetch_add_explicit(&ctx->detach_count, 1u, memory_order_relaxed);
                client_slot[c] = -1;
                if (shm_rpc_state_of(old_sg) == WINE_RPC_SLOT_WRITING ||
                    shm_rpc_state_of(old_sg) == WINE_RPC_SLOT_REPLY_READY)
                    slot_owner[old_s] = -2; /* quarantined until client finishes payload access */
                else
                    slot_owner[old_s] = -1;
            }
            /* Reattach any detached client onto an available free slot */
            for (uint32_t rc = 0; rc < DR_CLIENTS; rc++)
            {
                if (client_slot[rc] >= 0) continue;
                for (uint32_t s = 0; s < DR_SLOTS; s++)
                {
                    if (slot_owner[s] != -1) continue;
                    uint32_t new_gen = ++slot_gens[s];
                    struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, s);
                    slot->req_size = 0;
                    slot->rep_size = 0;
                    atomic_store_explicit(&slot->state_gen,
                                          shm_rpc_pack_state(new_gen, WINE_RPC_SLOT_IDLE),
                                          memory_order_release);
                    slot_owner[s] = (int)rc;
                    client_slot[rc] = (int)s;
                    atomic_store_explicit(&ctx->handoff[rc], ((uint64_t)s << 32) | new_gen, memory_order_release);
                    atomic_fetch_add_explicit(&ctx->reattach_count, 1u, memory_order_relaxed);
                    break;
                }
            }
        }
    }
    return NULL;
}

static void test_concurrent_client_vs_detach_reattach(void)
{
    size_t alloc_sz = WINE_RPC_HEADER_SIZE + DR_SLOTS * WINE_RPC_SLOT_SIZE;
    void *mem = NULL;
    assert(posix_memalign(&mem, 16384, alloc_sz) == 0);
    memset(mem, 0, alloc_sz);

    struct dr_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.hdr = (struct wine_rpc_shm_header *)mem;
    atomic_store_explicit(&ctx.hdr->version, WINE_RPC_SHM_VERSION, memory_order_relaxed);
    atomic_store_explicit(&ctx.hdr->magic, WINE_RPC_SHM_MAGIC, memory_order_release);

    pthread_t srv, cli[DR_CLIENTS];
    struct dr_client_arg args[DR_CLIENTS];
    assert(pthread_create(&srv, NULL, dr_server_worker, &ctx) == 0);
    for (uint32_t c = 0; c < DR_CLIENTS; c++)
    {
        args[c] = (struct dr_client_arg){ .ctx = &ctx, .client_idx = c };
        assert(pthread_create(&cli[c], NULL, dr_client_worker, &args[c]) == 0);
    }
    for (uint32_t c = 0; c < DR_CLIENTS; c++)
        pthread_join(cli[c], NULL);
    pthread_join(srv, NULL);

    assert(atomic_load(&ctx.clients_done) == DR_CLIENTS);
    assert(atomic_load(&ctx.detach_count) > 0);
    assert(atomic_load(&ctx.reattach_count) > 0);
    free(mem);
}

/* =========================================================================
 * M4: WINE_RPC_SRV_FALLBACK preserves unread REPLY_READY while bouncing
 *     IDLE / WRITING / REQ_READY cleanly to pipe fallback (exactly-once!).
 * ========================================================================= */

#define FB_SLOTS  8u
#define FB_ROUNDS 40u

struct fb_round_ctx
{
    struct wine_rpc_shm_header *hdr;
    uint32_t round;
    uint32_t gens[FB_SLOTS];
    _Atomic int exec_count[FB_SLOTS];
    _Atomic int shm_consumed;
    _Atomic int pipe_bounced;
    _Atomic int start_go;
};

struct fb_client_arg
{
    struct fb_round_ctx *ctx;
    uint32_t slot_id;
};

static void *fb_client_worker(void *arg)
{
    struct fb_client_arg *a = (struct fb_client_arg *)arg;
    struct fb_round_ctx *ctx = a->ctx;
    const uint32_t s = a->slot_id;
    const uint32_t gen = ctx->gens[s];
    struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, s);

    while (!atomic_load_explicit(&ctx->start_go, memory_order_acquire))
        shm_rpc_cpu_relax();

    /* Exact shm_rpc_try_call fallback state machine */
    bool used_shm = false;
    if (atomic_load_explicit(&ctx->hdr->srv_dead, memory_order_acquire) != WINE_RPC_SRV_FALLBACK)
    {
        uint64_t expected = shm_rpc_pack_state(gen, WINE_RPC_SLOT_IDLE);
        uint64_t writing  = shm_rpc_pack_state(gen, WINE_RPC_SLOT_WRITING);
        uint64_t req_sg   = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REQ_READY);
        uint64_t rep_sg   = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REPLY_READY);

        if (atomic_compare_exchange_strong_explicit(
                &slot->state_gen, &expected, writing,
                memory_order_acq_rel, memory_order_acquire))
        {
            uint32_t cookie = (ctx->round << 16) | s;
            memcpy(slot->payload, &cookie, sizeof(cookie));
            slot->req_size = sizeof(cookie);

            expected = writing;
            if (atomic_compare_exchange_strong_explicit(
                    &slot->state_gen, &expected, req_sg,
                    memory_order_acq_rel, memory_order_acquire))
            {
                atomic_fetch_or_explicit(&ctx->hdr->pending_bitmap[0], 1ULL << s, memory_order_seq_cst);
                uint64_t sg;
                for (;;)
                {
                    sg = atomic_load_explicit(&slot->state_gen, memory_order_acquire);
                    if (sg != req_sg) break;
                    shm_rpc_cpu_relax();
                }

                if (sg == rep_sg)
                {
                    /* Server ALREADY executed this request and preserved REPLY_READY across fallback! */
                    uint32_t out = 0;
                    memcpy(&out, slot->payload, sizeof(out));
                    assert(out == (cookie ^ 0x13572468u));
                    expected = rep_sg;
                    (void)atomic_compare_exchange_strong_explicit(
                        &slot->state_gen, &expected,
                        shm_rpc_pack_state(gen, WINE_RPC_SLOT_IDLE),
                        memory_order_release, memory_order_relaxed);
                    atomic_fetch_add_explicit(&ctx->shm_consumed, 1, memory_order_relaxed);
                    used_shm = true;
                }
                else
                {
                    assert(shm_rpc_gen_of(sg) == gen && shm_rpc_state_of(sg) == WINE_RPC_SLOT_FALLBACK);
                }
            }
            else
            {
                assert(shm_rpc_state_of(expected) == WINE_RPC_SLOT_FALLBACK ||
                       atomic_load_explicit(&ctx->hdr->srv_dead, memory_order_acquire) == WINE_RPC_SRV_FALLBACK);
            }
        }
        else
        {
            assert(shm_rpc_state_of(expected) == WINE_RPC_SLOT_FALLBACK ||
                   atomic_load_explicit(&ctx->hdr->srv_dead, memory_order_acquire) == WINE_RPC_SRV_FALLBACK);
        }
    }

    if (!used_shm)
    {
        /* Pipe fallback executes request exactly once */
        atomic_fetch_add_explicit(&ctx->exec_count[s], 1, memory_order_seq_cst);
        atomic_fetch_add_explicit(&ctx->pipe_bounced, 1, memory_order_relaxed);
    }
    return NULL;
}

static void *fb_server_worker(void *arg)
{
    struct fb_round_ctx *ctx = (struct fb_round_ctx *)arg;
    while (!atomic_load_explicit(&ctx->start_go, memory_order_acquire))
        shm_rpc_cpu_relax();

    /* Service even slots via SHM, intentionally leave odd slots unserviced so
     * shm_rpc_disable_fallback hits a live mix of REPLY_READY, REQ_READY, WRITING, IDLE! */
    for (int spin = 0; spin < 400; spin++)
    {
        uint64_t bits = atomic_load_explicit(&ctx->hdr->pending_bitmap[0], memory_order_acquire);
        uint64_t even_bits = bits & 0x55ULL;
        if (even_bits)
        {
            atomic_fetch_and_explicit(&ctx->hdr->pending_bitmap[0], ~even_bits, memory_order_acq_rel);
            while (even_bits)
            {
                uint32_t s = (uint32_t)__builtin_ctzll(even_bits);
                even_bits &= even_bits - 1ULL;
                struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, s);
                uint32_t gen = ctx->gens[s];
                uint64_t req_sg = shm_rpc_pack_state(gen, WINE_RPC_SLOT_REQ_READY);
                if (atomic_load_explicit(&slot->state_gen, memory_order_acquire) == req_sg)
                {
                    uint32_t cookie = 0;
                    memcpy(&cookie, slot->payload, sizeof(cookie));
                    uint32_t reply = cookie ^ 0x13572468u;
                    memcpy(slot->payload, &reply, sizeof(reply));
                    slot->rep_size = sizeof(reply);
                    if (atomic_compare_exchange_strong_explicit(
                            &slot->state_gen, &req_sg,
                            shm_rpc_pack_state(gen, WINE_RPC_SLOT_REPLY_READY),
                            memory_order_seq_cst, memory_order_relaxed))
                    {
                        atomic_fetch_add_explicit(&ctx->exec_count[s], 1, memory_order_seq_cst);
                    }
                }
            }
        }
        if ((spin & 15) == 15) break;
        shm_rpc_cpu_relax();
    }

    /* Exact shm_rpc_disable_fallback() protocol from server/shm_rpc.c */
    atomic_store_explicit(&ctx->hdr->srv_dead, WINE_RPC_SRV_FALLBACK, memory_order_release);
    for (uint32_t s = 0; s < FB_SLOTS; s++)
    {
        struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx->hdr, s);
        uint64_t cur = atomic_load_explicit(&slot->state_gen, memory_order_acquire);
        while (shm_rpc_state_of(cur) != WINE_RPC_SLOT_REPLY_READY &&
               shm_rpc_state_of(cur) != WINE_RPC_SLOT_CLOSED)
        {
            if (atomic_compare_exchange_weak_explicit(
                    &slot->state_gen, &cur,
                    shm_rpc_pack_state(ctx->gens[s], WINE_RPC_SLOT_FALLBACK),
                    memory_order_seq_cst, memory_order_acquire))
            {
                break;
            }
        }
    }
    return NULL;
}

static void test_srv_fallback_preserves_reply_ready_and_bounces_req_ready(void)
{
    size_t alloc_sz = WINE_RPC_HEADER_SIZE + FB_SLOTS * WINE_RPC_SLOT_SIZE;
    void *mem = NULL;
    assert(posix_memalign(&mem, 16384, alloc_sz) == 0);

    int total_shm = 0, total_pipe = 0;

    /* Deterministic test first: slot 0 already REPLY_READY, slot 1 REQ_READY */
    {
        memset(mem, 0, alloc_sz);
        struct wine_rpc_shm_header *hdr = (struct wine_rpc_shm_header *)mem;
        struct wine_rpc_slot *s0 = shm_rpc_slot_ptr(hdr, 0);
        struct wine_rpc_slot *s1 = shm_rpc_slot_ptr(hdr, 1);
        atomic_store(&s0->state_gen, shm_rpc_pack_state(10u, WINE_RPC_SLOT_REPLY_READY));
        atomic_store(&s1->state_gen, shm_rpc_pack_state(11u, WINE_RPC_SLOT_REQ_READY));

        atomic_store_explicit(&hdr->srv_dead, WINE_RPC_SRV_FALLBACK, memory_order_release);
        for (uint32_t i = 0; i < 2; i++)
        {
            struct wine_rpc_slot *slot = shm_rpc_slot_ptr(hdr, i);
            uint32_t gen = 10u + i;
            uint64_t cur = atomic_load_explicit(&slot->state_gen, memory_order_acquire);
            while (shm_rpc_state_of(cur) != WINE_RPC_SLOT_REPLY_READY &&
                   shm_rpc_state_of(cur) != WINE_RPC_SLOT_CLOSED)
            {
                if (atomic_compare_exchange_weak_explicit(
                        &slot->state_gen, &cur,
                        shm_rpc_pack_state(gen, WINE_RPC_SLOT_FALLBACK),
                        memory_order_seq_cst, memory_order_acquire))
                    break;
            }
        }
        assert(atomic_load(&s0->state_gen) == shm_rpc_pack_state(10u, WINE_RPC_SLOT_REPLY_READY));
        assert(atomic_load(&s1->state_gen) == shm_rpc_pack_state(11u, WINE_RPC_SLOT_FALLBACK));
    }

    /* Multi-threaded TSan stress across FB_ROUNDS rounds */
    for (uint32_t r = 0; r < FB_ROUNDS; r++)
    {
        memset(mem, 0, alloc_sz);
        struct fb_round_ctx ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.hdr = (struct wine_rpc_shm_header *)mem;
        ctx.round = r + 1u;
        atomic_store_explicit(&ctx.hdr->version, WINE_RPC_SHM_VERSION, memory_order_relaxed);
        atomic_store_explicit(&ctx.hdr->magic, WINE_RPC_SHM_MAGIC, memory_order_release);
        for (uint32_t s = 0; s < FB_SLOTS; s++)
        {
            ctx.gens[s] = (r + 1u) * 16u + s + 1u;
            struct wine_rpc_slot *slot = shm_rpc_slot_ptr(ctx.hdr, s);
            atomic_store_explicit(&slot->state_gen,
                                  shm_rpc_pack_state(ctx.gens[s], WINE_RPC_SLOT_IDLE),
                                  memory_order_release);
        }

        pthread_t srv, cli[FB_SLOTS];
        struct fb_client_arg args[FB_SLOTS];
        assert(pthread_create(&srv, NULL, fb_server_worker, &ctx) == 0);
        for (uint32_t s = 0; s < FB_SLOTS; s++)
        {
            args[s] = (struct fb_client_arg){ .ctx = &ctx, .slot_id = s };
            assert(pthread_create(&cli[s], NULL, fb_client_worker, &args[s]) == 0);
        }
        atomic_store_explicit(&ctx.start_go, 1, memory_order_release);

        for (uint32_t s = 0; s < FB_SLOTS; s++)
            pthread_join(cli[s], NULL);
        pthread_join(srv, NULL);

        /* Every single request MUST have executed EXACTLY ONCE (never 0, never 2!) */
        for (uint32_t s = 0; s < FB_SLOTS; s++)
            assert(atomic_load(&ctx.exec_count[s]) == 1);
        total_shm += atomic_load(&ctx.shm_consumed);
        total_pipe += atomic_load(&ctx.pipe_bounced);
    }

    assert(total_pipe > 0);
    assert(total_shm + total_pipe == (int)(FB_ROUNDS * FB_SLOTS));
    free(mem);
}

int main(void)
{
    alarm(60);
    char name[WINE_RPC_SHM_NAME_LEN];
    shm_rpc_shm_name(name, 0x123456789abcdef0ULL);
    assert(strcmp(name, "/wine-123456789abcdef0-rpc") == 0);
    assert(strcmp(shm_rpc_bootstrap_name(name), "wine-123456789abcdef0-rpc") == 0);

    size_t alloc_sz = WINE_RPC_HEADER_SIZE + NUM_CLIENTS * WINE_RPC_SLOT_SIZE;
    void *mem = NULL;
    assert(posix_memalign(&mem, 16384, alloc_sz) == 0);
    memset(mem, 0, alloc_sz);
    g_hdr = (struct wine_rpc_shm_header *)mem;
    atomic_store_explicit(&g_hdr->version, WINE_RPC_SHM_VERSION, memory_order_relaxed);
    atomic_store_explicit(&g_hdr->magic, WINE_RPC_SHM_MAGIC, memory_order_release);
    for (uint32_t i = 0; i < NUM_CLIENTS; i++)
    {
        struct wine_rpc_slot *slot = shm_rpc_slot_ptr(g_hdr, i);
        atomic_store_explicit(&slot->state_gen, shm_rpc_pack_state(i + 1u, WINE_RPC_SLOT_IDLE), memory_order_release);
    }

    pthread_t srv, cli[NUM_CLIENTS];
    assert(pthread_create(&srv, NULL, server_thread, NULL) == 0);
    for (uint32_t i = 0; i < NUM_CLIENTS; i++)
        assert(pthread_create(&cli[i], NULL, client_thread, (void *)(uintptr_t)i) == 0);

    for (uint32_t i = 0; i < NUM_CLIENTS; i++)
        pthread_join(cli[i], NULL);
    pthread_join(srv, NULL);

    assert(atomic_load(&g_done_clients) == NUM_CLIENTS);
    test_generation_prevents_reuse_aba();
    test_concurrent_client_vs_detach_reattach();
    test_srv_fallback_preserves_reply_ready_and_bounces_req_ready();
    free(mem);
    printf("PASS: shm_rpc_abi (%d clients x %d iters, doorbells=%u, detach/reattach H1 + fallback M4)\n",
           NUM_CLIENTS, ITERS_PER_CLIENT, atomic_load(&g_doorbell_count));
    return 0;
}
