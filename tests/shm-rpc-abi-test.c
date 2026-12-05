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
            assert(atomic_load_explicit(&slot->state, memory_order_acquire) == WINE_RPC_SLOT_REQ_READY);
            assert(slot->req_size == sizeof(uint32_t));
            uint32_t val = 0;
            memcpy(&val, slot->payload, sizeof(val));
            val ^= 0xA5A55A5Au;
            memcpy(slot->payload, &val, sizeof(val));
            slot->rep_size = sizeof(val);
            memcpy(slot->rep_buf, slot->req_buf, WINE_RPC_HDR_BYTES);
            atomic_store_explicit(&slot->state, WINE_RPC_SLOT_REPLY_READY, memory_order_seq_cst);
            total_handled++;
        }
    }
    return NULL;
}

static void *client_thread(void *arg)
{
    uint32_t slot_id = (uint32_t)(uintptr_t)arg;
    uint32_t tid = (slot_id + 8u) << 2;
    struct wine_rpc_slot *slot = shm_rpc_slot_ptr(g_hdr, slot_id);

    for (uint32_t i = 0; i < ITERS_PER_CLIENT; i++)
    {
        uint32_t val = (slot_id << 16) | i;
        memset(slot->req_buf, (int)(i & 0xFF), WINE_RPC_HDR_BYTES);
        memcpy(slot->payload, &val, sizeof(val));
        slot->req_size = sizeof(val);
        slot->max_reply_size = WINE_RPC_PAYLOAD_MAX;
        slot->owner_tid = tid;

        atomic_store_explicit(&slot->state, WINE_RPC_SLOT_REQ_READY, memory_order_release);
        atomic_fetch_or_explicit(&g_hdr->pending_bitmap[0], 1ULL << slot_id, memory_order_seq_cst);
        if (atomic_load_explicit(&g_hdr->srv_sleeping, memory_order_seq_cst))
            ring_doorbell();

        while (atomic_load_explicit(&slot->state, memory_order_acquire) != WINE_RPC_SLOT_REPLY_READY)
            shm_rpc_cpu_relax();

        uint32_t out = 0;
        memcpy(&out, slot->payload, sizeof(out));
        assert(out == (val ^ 0xA5A55A5Au));
        assert(slot->rep_size == sizeof(out));
        assert(memcmp(slot->rep_buf, slot->req_buf, WINE_RPC_HDR_BYTES) == 0);
        atomic_store_explicit(&slot->state, WINE_RPC_SLOT_IDLE, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&g_done_clients, 1u, memory_order_release);
    return NULL;
}

int main(void)
{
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

    pthread_t srv, cli[NUM_CLIENTS];
    assert(pthread_create(&srv, NULL, server_thread, NULL) == 0);
    for (uint32_t i = 0; i < NUM_CLIENTS; i++)
        assert(pthread_create(&cli[i], NULL, client_thread, (void *)(uintptr_t)i) == 0);

    for (uint32_t i = 0; i < NUM_CLIENTS; i++)
        pthread_join(cli[i], NULL);
    pthread_join(srv, NULL);

    assert(atomic_load(&g_done_clients) == NUM_CLIENTS);
    free(mem);
    printf("PASS: shm_rpc_abi (%d clients x %d iters, doorbells=%u)\n",
           NUM_CLIENTS, ITERS_PER_CLIENT, atomic_load(&g_doorbell_count));
    return 0;
}
