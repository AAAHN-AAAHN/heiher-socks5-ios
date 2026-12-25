/* The counter module itself. Only three boundaries are controlled: allocation
 * can fail or use separate pages, a writer can stop at two places inside its
 * publication, and its sequence can wrap while a reader copies the values. */
#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/mman.h>
#ifdef __APPLE__
#include <mach-o/ldsyms.h>
uint8_t *getsegmentdata (const struct mach_header_64 *header, const char *name,
                         unsigned long *size);
#else
extern char __data_start[], _end[];
#endif

static int allocations = -1;
/* Allocations in pages of their own, none if negative. */
static struct
{
    void *memory;
    size_t size;
} separate[8];
static int separate_count = -1;
/* Where the next update of this thread stops. */
enum place
{
    NOWHERE,
    BEGUN,
    RANKED,
};
static _Thread_local enum place pause_at;
static atomic_int paused, resume;
/* The epoch of a counter that the next reader sees change. */
static _Atomic unsigned *wrapping;

static void *
fixture_calloc (size_t count, size_t size)
{
    if (!allocations)
        return NULL;
    if (allocations > 0)
        allocations--;
    if (separate_count >= 0) {
        size_t page = sysconf (_SC_PAGESIZE);
        void *memory;

        size = (count * size + page - 1) / page * page;
        assert (separate_count < 8 && !posix_memalign (&memory, page, size));
        separate[separate_count].memory = memory;
        separate[separate_count++].size = size;
        return memset (memory, 0, size);
    }
    return calloc (count, size);
}

static void
pause_if (enum place here)
{
    if (pause_at != here)
        return;
    pause_at = NOWHERE;
    atomic_store (&paused, 1);
    while (!atomic_load (&resume))
        sched_yield ();
}

static void
fixture_fence (memory_order order)
{
    atomic_thread_fence (order);
    if (order == memory_order_release)
        pause_if (BEGUN);
    if (order == memory_order_acquire && wrapping) {
        atomic_fetch_add (wrapping, 1);
        wrapping = NULL;
    }
}

static unsigned
fixture_fetch_add (_Atomic unsigned *number, unsigned count, memory_order order)
{
    unsigned last = atomic_fetch_add_explicit (number, count, order);

    pause_if (RANKED);
    return last;
}

#undef atomic_thread_fence
#undef atomic_fetch_add_explicit
#define atomic_thread_fence fixture_fence
#define atomic_fetch_add_explicit fixture_fetch_add
#define calloc fixture_calloc
#include "hev-worker-meter.c"
#undef calloc
#undef atomic_fetch_add_explicit
#undef atomic_thread_fence

#define ROWS 300

typedef struct
{
    uint64_t id, order, in, out;
    char address[64];
} Row;

static Row rows[ROWS];
static size_t row_count;
static uint64_t total_in, total_out;

static void
store_row (uint64_t id, uint64_t order, const char *address, uint64_t in,
           uint64_t out, void *context)
{
    Row *row = &rows[row_count++];

    assert (context == rows && row_count <= ROWS);
    *row = (Row){ id, order, in, out, "" };
    strcpy (row->address, address);
}

static int
by_order (const void *a, const void *b)
{
    uint64_t x = ((const Row *)a)->order, y = ((const Row *)b)->order;

    return x < y ? -1 : x > y;
}

/* All rows by appearance, the unattributed one first. */
static size_t
snapshot (void)
{
    uint64_t in = 0, out = 0;
    size_t count;

    do {
        row_count = 0;
        count = hev_worker_meter_try_snapshot (store_row, rows, &total_in,
                                               &total_out);
    } while (count == SIZE_MAX);
    assert (count == row_count);
    assert (hev_worker_meter_try_snapshot (NULL, NULL, NULL, NULL) == count);
    qsort (rows, count, sizeof (Row), by_order);
    assert (rows[0].id == 0 && rows[0].order == 0);
    assert (!strcmp (rows[0].address, "Unattributed"));
    for (size_t i = 0; i < count; i++) {
        in += rows[i].in;
        out += rows[i].out;
        assert (!i || (rows[i].id && rows[i].order > rows[i - 1].order));
    }
    assert (in == total_in && out == total_out);

    return count;
}

static void
check (size_t row, const char *address, uint64_t in, uint64_t out)
{
    if (strcmp (rows[row].address, address) || rows[row].in != in ||
        rows[row].out != out) {
        fprintf (stderr, "row %zu: %s %llu %llu, expected %s %llu %llu\n", row,
                 rows[row].address, (unsigned long long)rows[row].in,
                 (unsigned long long)rows[row].out, address,
                 (unsigned long long)in, (unsigned long long)out);
        abort ();
    }
}

static HevWorkerMeterPeer *
peer4 (HevWorkerMeter *worker, uint32_t ip)
{
    struct sockaddr_in addr = { .sin_family = AF_INET,
                                .sin_port = htons (ip & 0xffff),
                                .sin_addr.s_addr = htonl (ip) };

    return hev_worker_meter_peer (worker, (struct sockaddr *)&addr,
                                  sizeof (addr));
}

static HevWorkerMeterPeer *
peer6 (HevWorkerMeter *worker, const char *text, uint32_t scope)
{
    struct sockaddr_in6 addr = { .sin6_family = AF_INET6,
                                 .sin6_scope_id = scope };

    assert (inet_pton (AF_INET6, text, &addr.sin6_addr) == 1);
    return hev_worker_meter_peer (worker, (struct sockaddr *)&addr,
                                  sizeof (addr));
}

static size_t
length (void *first, size_t next)
{
    size_t count = 0;

    for (; first; first = *(void **)((char *)first + next))
        count++;
    return count;
}

static size_t
known_addresses (void)
{
    size_t count = 0;

    for (int i = 0; i < BUCKETS; i++)
        count += length (atomic_load (&identities[i]), 0);
    return count;
}

static size_t
known_workers (void)
{
    return length (atomic_load (&worker_pool), 0);
}

/* One row per normalized address; everything else stays unattributed. */
static void
test_addresses (void)
{
    struct sockaddr_in any = { .sin_family = AF_INET };
    struct sockaddr_in cut4 = { .sin_family = AF_INET,
                                .sin_addr.s_addr = htonl (0x0a000001) };
    struct sockaddr_in6 cut = { .sin6_family = AF_INET6,
                                .sin6_addr = IN6ADDR_LOOPBACK_INIT };
    struct sockaddr other = { .sa_family = AF_UNIX };
    HevWorkerMeter *a = hev_worker_meter_new (), *b = hev_worker_meter_new ();
    HevWorkerMeterPeer *unattributed = &a->unknown;

    hev_worker_meter_begin_session ();
    assert (snapshot () == 1 && !total_in && !total_out);

    hev_worker_meter_peer_add (peer4 (a, 0x0a000001), 1000, 200);
    hev_worker_meter_peer_add (peer4 (b, 0x0a000001), 7, 11);
    assert (peer4 (a, 0x0a000001) != peer4 (b, 0x0a000001));
    hev_worker_meter_peer_add (peer6 (b, "::ffff:10.0.0.1", 0), 1, 2);
    hev_worker_meter_peer_add (peer6 (a, "fe80::1", 1), 3, 0);
    hev_worker_meter_peer_add (peer6 (a, "fe80::1", 2), 0, 4);
    hev_worker_meter_peer_add (peer6 (b, "fe80::1", 1), 5, 6);

    assert (hev_worker_meter_peer (a, NULL, sizeof (any)) == unattributed);
    for (socklen_t len = 0; len < sizeof (cut4); len++)
        assert (hev_worker_meter_peer (a, (struct sockaddr *)&cut4, len) ==
                unattributed);
    assert (hev_worker_meter_peer (a, (struct sockaddr *)&any, sizeof (any)) ==
            unattributed);
    assert (hev_worker_meter_peer (a, (struct sockaddr *)&cut, sizeof (any)) ==
            unattributed);
    assert (hev_worker_meter_peer (a, &other, sizeof (other)) == unattributed);
    assert (peer6 (a, "::", 0) == unattributed);
    assert (peer6 (a, "::ffff:0.0.0.0", 0) == unattributed);
    assert (peer4 (a, 1) != unattributed);
    hev_worker_meter_peer_add (unattributed, 17, 19);

    assert (snapshot () == 4 && total_in == 1033 && total_out == 242);
    check (0, "Unattributed", 17, 19);
    check (1, "10.0.0.1", 1008, 213);
    check (2, "fe80::1%1", 8, 6);
    check (3, "fe80::1%2", 0, 4);

    /* A NULL peer or worker is ignored, an empty transfer creates no row. */
    hev_worker_meter_peer_add (NULL, 1, 1);
    assert (!hev_worker_meter_peer (NULL, NULL, 0));
    hev_worker_meter_peer_add (peer4 (a, 0x0a000002), 0, 0);
    assert (snapshot () == 4 && total_in == 1033);

    hev_worker_meter_release (a);
    hev_worker_meter_release (b);
}

/* Without memory for an address its bytes are kept as unattributed. */
static void
test_allocation_failures (void)
{
    HevWorkerMeter *worker = hev_worker_meter_new ();
    HevWorkerMeter *second;
    size_t workers;

    hev_worker_meter_begin_session ();
    for (allocations = 0; allocations < 2;) {
        int limit = allocations;

        assert (peer4 (worker, 0x0a000101) == &worker->unknown);
        hev_worker_meter_peer_add (peer4 (worker, 0x0a000101), 1, 2);
        allocations = limit + 1;
    }
    allocations = -1;
    hev_worker_meter_peer_add (peer4 (worker, 0x0a000101), 4, 5);
    assert (snapshot () == 2);
    check (0, "Unattributed", 2, 4);
    check (1, "10.0.1.1", 4, 5);

    /* The pool is empty except for vacant workers of earlier tests. */
    workers = known_workers ();
    do {
        second = hev_worker_meter_new ();
    } while (known_workers () == workers);
    allocations = 0;
    assert (!hev_worker_meter_new ());
    allocations = -1;
    hev_worker_meter_release (second);
    assert (hev_worker_meter_new () == second);
    hev_worker_meter_release (second);
    hev_worker_meter_release (worker);
}

/* 64-bit values and the sequence survive their 32-bit parts. */
static void
test_wrapping (void)
{
    HevWorkerMeter *worker = hev_worker_meter_new ();
    HevWorkerMeterPeer *peer;

    hev_worker_meter_begin_session ();
    peer = peer4 (worker, 0x0a000201);
    peer->counter.last_sequence = UINT_MAX - 3;
    atomic_store (&peer->counter.sequence, UINT_MAX - 3);
    hev_worker_meter_peer_add (peer, UINT32_MAX, UINT32_MAX);
    hev_worker_meter_peer_add (peer, 17, 19);
    assert (atomic_load (&peer->counter.sequence) == 0);
    assert (atomic_load (&peer->counter.epoch) == 1);
    assert (snapshot () == 2);
    check (1, "10.0.2.1", UINT32_MAX + 17ull, UINT32_MAX + 19ull);
    /* The same sequence again, 2^32 steps later. */
    wrapping = &peer->counter.epoch;
    assert (hev_worker_meter_try_snapshot (NULL, NULL, NULL, &total_out) ==
            SIZE_MAX);
    assert (!wrapping);
    hev_worker_meter_release (worker);
}

/* Rows are ordered by the first byte in the running session. */
static void
test_order (void)
{
    static const char *const names[] = { "10.0.3.0", "10.0.3.1", "10.0.3.2",
                                         "10.0.3.3" };
    HevWorkerMeter *workers[2] = { hev_worker_meter_new (),
                                   hev_worker_meter_new () };

    for (int session = 0; session < 4; session++) {
        hev_worker_meter_begin_session ();
        /* Every address is known to both workers before the first byte. */
        for (int i = 0; i < 8; i++)
            peer4 (workers[i % 2], 0x0a000300 + i / 2);
        assert (snapshot () == 1);
        for (int i = 0; i < 4; i++) {
            int address = session % 2 ? 3 - i : (i + session) % 4;

            hev_worker_meter_peer_add (
                peer4 (workers[i % 2], 0x0a000300 + address), 1, 0);
            assert (snapshot () == (size_t)i + 2);
        }
        for (int i = 3; i >= 0; i--)
            hev_worker_meter_peer_add (
                peer4 (workers[i % 2 ^ 1], 0x0a000300 + i), 0, 1);
        assert (snapshot () == 5);
        for (int i = 0; i < 4; i++) {
            int address = session % 2 ? 3 - i : (i + session) % 4;

            check (i + 1, names[address], 1, 1);
        }
    }
    hev_worker_meter_release (workers[0]);
    hev_worker_meter_release (workers[1]);
}

static enum place pause_place;

/* Adds bytes to the peer, or begins a session without one. */
static void *
run_paused (void *peer)
{
    pause_at = pause_place;
    if (peer)
        hev_worker_meter_peer_add (peer, 100, 200);
    else
        hev_worker_meter_begin_session ();
    return NULL;
}

static pthread_t
start_paused (HevWorkerMeterPeer *peer, enum place place)
{
    pthread_t thread;

    pause_place = place;
    atomic_store (&paused, 0);
    atomic_store (&resume, 0);
    assert (!pthread_create (&thread, NULL, run_paused, peer));
    while (!atomic_load (&paused))
        sched_yield ();
    return thread;
}

static void
finish_paused (pthread_t thread)
{
    atomic_store (&resume, 1);
    assert (!pthread_join (thread, NULL));
}

/* A stopped writer never blocks a reader, and no part of its update shows. */
static void
test_publication (void)
{
    HevWorkerMeter *worker = hev_worker_meter_new ();
    uint64_t in = 123, out = 456;
    pthread_t thread;
    HevWorkerMeterPeer *peer;

    hev_worker_meter_begin_session ();
    peer = peer4 (worker, 0x0a000401);
    hev_worker_meter_peer_add (&worker->unknown, 1, 2);
    hev_worker_meter_peer_add (peer, 1, 2);
    thread = start_paused (peer, BEGUN);
    for (int i = 0; i < 10000; i++) {
        assert (hev_worker_meter_try_snapshot (NULL, NULL, &in, &out) ==
                SIZE_MAX);
        assert (in == 123 && out == 456);
    }
    /* Rows that were visited before the busy one are rejected as well. */
    row_count = 0;
    assert (hev_worker_meter_try_snapshot (store_row, rows, &in, &out) ==
            SIZE_MAX);
    assert (row_count == 1 && in == 123 && out == 456);
    /* The number of rows does not depend on the counters. */
    assert (hev_worker_meter_try_snapshot (NULL, NULL, NULL, NULL) == 2);
    finish_paused (thread);
    assert (snapshot () == 2);
    check (1, "10.0.4.1", 101, 202);
    hev_worker_meter_release (worker);
}

/* A session starts from zero whatever the writers of the last one still do. */
static void
test_sessions (void)
{
    HevWorkerMeter *a = hev_worker_meter_new (), *b = hev_worker_meter_new ();
    uint32_t generation;
    pthread_t thread;
    HevWorkerMeterPeer *peer;

    hev_worker_meter_begin_session ();
    generation = hev_worker_meter_generation ();
    peer = peer4 (a, 0x0a000501);
    hev_worker_meter_peer_add (peer, 11, 13);
    hev_worker_meter_peer_add (&a->unknown, 2, 3);
    thread = start_paused (peer, BEGUN);
    hev_worker_meter_begin_session ();
    assert (hev_worker_meter_generation () == generation + 1);
    assert (snapshot () == 1 && !total_in && !total_out);

    hev_worker_meter_peer_add (peer4 (b, 0x0a000501), 23, 29);
    assert (snapshot () == 2);
    check (1, "10.0.5.1", 23, 29);
    finish_paused (thread);
    assert (snapshot () == 2);
    check (0, "Unattributed", 0, 0);
    check (1, "10.0.5.1", 23, 29);

    /* The late writer goes on in the new session. */
    hev_worker_meter_peer_add (peer, 41, 43);
    assert (snapshot () == 2);
    check (1, "10.0.5.1", 64, 72);

    /* First bytes that a session change interrupts belong to neither. */
    hev_worker_meter_begin_session ();
    peer = peer4 (a, 0x0a000502);
    thread = start_paused (peer, BEGUN);
    hev_worker_meter_begin_session ();
    hev_worker_meter_peer_add (peer4 (b, 0x0a000502), 1, 1);
    finish_paused (thread);
    assert (snapshot () == 2);
    check (1, "10.0.5.2", 1, 1);
    hev_worker_meter_release (a);
    hev_worker_meter_release (b);
}

/* The bytes of a released worker stay until the next session starts, then its
 * memory is used again. */
static void
test_release (void)
{
    HevWorkerMeter *worker, *next;
    size_t workers;

    hev_worker_meter_begin_session ();
    assert (!known_addresses ());
    worker = hev_worker_meter_new ();
    hev_worker_meter_peer_add (peer4 (worker, 0x0a000601), 1, 2);
    hev_worker_meter_peer_add (&worker->unknown, 3, 4);
    hev_worker_meter_release (worker);
    workers = known_workers ();

    /* The next run is prepared, fails and is repeated. */
    for (int i = 0; i < 100; i++) {
        next = hev_worker_meter_new ();
        assert (next != worker);
        assert (snapshot () == 2);
        check (0, "Unattributed", 3, 4);
        check (1, "10.0.6.1", 1, 2);
        hev_worker_meter_release (next);
        workers = i ? workers : known_workers ();
        assert (known_workers () == workers);
    }

    for (unsigned session = 0; session < 100; session++) {
        next = hev_worker_meter_new ();
        hev_worker_meter_begin_session ();
        for (unsigned i = 0; i < 1000; i++)
            hev_worker_meter_peer_add (
                peer4 (next, 0x0a100000 + session * 1000 + i), 1, 2);
        assert (hev_worker_meter_try_snapshot (NULL, NULL, &total_in,
                                               &total_out) == 1001);
        assert (total_in == 1000 && total_out == 2000);
        assert (known_addresses () == 1000 && known_workers () == workers);
        hev_worker_meter_release (next);
    }
    hev_worker_meter_begin_session ();
    assert (!known_addresses ());
}

static atomic_int holding, letting;

static void
hold_row (uint64_t id, uint64_t order, const char *address, uint64_t in,
          uint64_t out, void *context)
{
    char copy[64];

    strcpy (copy, address);
    if (id)
        atomic_store (&holding, 1);
    while (id && !atomic_load (&letting))
        sched_yield ();
    assert (!strcmp (copy, address));
    store_row (id, order, address, in, out, context);
}

static void *
hold_snapshot (void *result)
{
    uint64_t in = 123, out = 456;
    size_t count = hev_worker_meter_try_snapshot (hold_row, rows, &in, &out);

    assert (count != SIZE_MAX || (in == 123 && out == 456));
    *(size_t *)result = count;
    return NULL;
}

/* A snapshot that stops at its first address. */
static pthread_t
start_held (size_t *result)
{
    pthread_t thread;

    row_count = 0;
    atomic_store (&holding, 0);
    atomic_store (&letting, 0);
    assert (!pthread_create (&thread, NULL, hold_snapshot, result));
    while (!atomic_load (&holding))
        sched_yield ();
    return thread;
}

static void
finish_held (pthread_t thread)
{
    atomic_store (&letting, 1);
    assert (!pthread_join (thread, NULL));
}

/* A session that starts inside a snapshot neither waits for it nor frees what
 * it reads. An external writer meets the short collection as a NULL peer. */
static void
test_registry_gate (void)
{
    HevWorkerMeter *worker = hev_worker_meter_new ();
    size_t result = 0;
    pthread_t thread;

    hev_worker_meter_begin_session ();
    hev_worker_meter_peer_add (peer4 (worker, 0x0a000701), 1, 2);
    thread = start_held (&result);
    hev_worker_meter_release (worker);
    hev_worker_meter_begin_session ();
    assert (known_addresses () == 1);
    finish_held (thread);
    assert (result == SIZE_MAX);
    assert (snapshot () == 1);
    /* Nobody reads the last session while its memory is freed. */
    thread = start_paused (NULL, RANKED);
    assert (hev_worker_meter_try_snapshot (NULL, NULL, NULL, NULL) == SIZE_MAX);
    finish_paused (thread);
    assert (!known_addresses ());

    worker = hev_worker_meter_new ();
    peer4 (worker, 0x0a000702);
    assert (!atomic_load (&registry_users));
    atomic_store (&registry_users, COLLECTING);
    assert (!peer4 (worker, 0x0a000703));
    assert (peer4 (worker, 0x0a000702));
    assert (hev_worker_meter_peer (worker, NULL, 0) == &worker->unknown);
    assert (hev_worker_meter_try_snapshot (NULL, NULL, NULL, NULL) == SIZE_MAX);
    atomic_store (&registry_users, 0);
    assert (peer4 (worker, 0x0a000703));
    hev_worker_meter_release (worker);
}

/* An address in the first, second or last third of the buckets. */
static uint32_t
address_in (unsigned third)
{
    for (uint32_t ip = 0x0a000a00;; ip++) {
        Address key = { .family = AF_INET };
        uint32_t net = htonl (ip);

        memcpy (key.ip, &net, sizeof (net));
        if (address_hash (&key) / (BUCKETS / 3 + 1) == third)
            return ip;
    }
}

/* No snapshot has an address without the ones that appeared before it. */
static void
test_appearance (void)
{
    HevWorkerMeter *a = hev_worker_meter_new (), *b = hev_worker_meter_new ();
    size_t result = 0;
    pthread_t thread;

    /* The first one has its rank already, but is still being added. */
    hev_worker_meter_begin_session ();
    thread = start_paused (peer4 (a, 0x0a000901), RANKED);
    hev_worker_meter_peer_add (peer4 (b, 0x0a000902), 1, 2);
    row_count = 0;
    assert (hev_worker_meter_try_snapshot (store_row, rows, NULL, NULL) ==
            SIZE_MAX);
    finish_paused (thread);
    assert (snapshot () == 3);
    check (1, "10.0.9.1", 100, 200);
    check (2, "10.0.9.2", 1, 2);

    /* Two appear while a snapshot is between their buckets. It cannot have the
     * second one, because it has missed the first one. */
    hev_worker_meter_begin_session ();
    hev_worker_meter_peer_add (peer4 (a, address_in (1)), 1, 0);
    thread = start_held (&result);
    hev_worker_meter_peer_add (peer4 (a, address_in (0)), 2, 0);
    hev_worker_meter_peer_add (peer4 (b, address_in (2)), 3, 0);
    finish_held (thread);
    assert (result == 2 && row_count == 2 && rows[1].in == 1);
    assert (snapshot () == 4);
    for (uint64_t i = 1; i < 4; i++)
        assert (rows[i].in == i);
    hev_worker_meter_release (a);
    hev_worker_meter_release (b);
}

#define WRITERS 8
#define UPDATES 50000
#define SHARED 128

static atomic_uint ready, finished, accepted, rejected;
static atomic_ullong updates;

static void *
write_much (void *context)
{
    HevWorkerMeter *worker = context;
    unsigned long long count;

    atomic_fetch_add (&ready, 1);
    while (atomic_load (&ready) < WRITERS)
        sched_yield ();
    for (uint32_t i = 0; i < SHARED; i++)
        hev_worker_meter_peer_add (peer4 (worker, 0x0a000800 + i), i, 2 * i);
    /* As fast as possible until a snapshot has met an update, then with pauses
     * until one was complete. */
    for (count = 0; count < UPDATES || !atomic_load (&accepted); count++) {
        for (int i = 0; i < 2; i++)
            hev_worker_meter_peer_add (peer4 (worker, 0x0a000800 + i), 3, 6);
        if (count >= UPDATES && atomic_load (&rejected))
            usleep (1000);
    }
    atomic_fetch_add (&updates, count);
    /* The bytes outlive the worker that counted them. */
    hev_worker_meter_release (worker);
    atomic_fetch_add (&finished, 1);
    return NULL;
}

/* Snapshots during constant updates are complete and consistent. */
static void
test_heavy_updates (void)
{
    pthread_t threads[WRITERS];
    uint64_t last = 0;

    hev_worker_meter_begin_session ();
    for (int i = 0; i < WRITERS; i++)
        assert (!pthread_create (&threads[i], NULL, write_much,
                                 hev_worker_meter_new ()));
    while (atomic_load (&finished) < WRITERS) {
        uint64_t in, out, sum[2] = { 0 };
        size_t count;

        row_count = 0;
        count = hev_worker_meter_try_snapshot (store_row, rows, &in, &out);
        if (count == SIZE_MAX) {
            atomic_fetch_add (&rejected, 1);
            continue;
        }
        for (size_t i = 0; i < count; i++) {
            assert (rows[i].out == 2 * rows[i].in);
            sum[0] += rows[i].in;
            sum[1] += rows[i].out;
        }
        assert (in == sum[0] && out == sum[1] && in >= last);
        last = in;
        if (count == SHARED + 1 && atomic_load (&rejected))
            atomic_fetch_add (&accepted, 1);
    }
    for (int i = 0; i < WRITERS; i++)
        assert (!pthread_join (threads[i], NULL));
    assert (snapshot () == SHARED + 1);
    assert (total_out == 2 * total_in);
    assert (total_in == 6 * updates + WRITERS * SHARED * (SHARED - 1) / 2);
    for (int i = 1; i <= SHARED; i++) {
        uint64_t ip;

        assert (sscanf (rows[i].address, "10.0.8.%llu",
                        (unsigned long long *)&ip) == 1);
        assert (rows[i].in == WRITERS * ip + (ip < 2 ? 3 * updates : 0));
    }
    printf ("heavy updates: %u snapshots accepted, %u rejected\n", accepted,
            rejected);
}

static double
now (void)
{
    struct timespec time;

    clock_gettime (CLOCK_MONOTONIC, &time);
    return time.tv_sec * 1e9 + time.tv_nsec;
}

/* A start releases memory only while nobody reads. The reader rests as long as
 * it has read, otherwise the memory and with it the readings would only grow. */
static void *
read_always (void *stop)
{
    while (!atomic_load ((atomic_int *)stop)) {
        double begin = now ();
        uint64_t in = 0, out = 0;

        if (hev_worker_meter_try_snapshot (NULL, NULL, &in, &out) != SIZE_MAX)
            assert (out == 2 * in);
        usleep (20 + (now () - begin) / 1000);
    }
    return NULL;
}

/* Registers its addresses again in each session. */
static void *
write_external (void *stop)
{
    while (!atomic_load ((atomic_int *)stop)) {
        HevWorkerMeter *worker = hev_worker_meter_new ();
        uint32_t session = hev_worker_meter_generation ();

        for (uint32_t i = 0; session == hev_worker_meter_generation () &&
                             !atomic_load ((atomic_int *)stop);
             i++)
            hev_worker_meter_peer_add (peer4 (worker, 0x0a200000 + i % 100), 1,
                                       2);
        hev_worker_meter_release (worker);
    }
    return NULL;
}

/* Sessions start while an external writer registers and a reader samples. */
static void
test_concurrent_sessions (void)
{
    pthread_t threads[2];
    atomic_int stop = 0;

    assert (!pthread_create (&threads[0], NULL, read_always, &stop));
    assert (!pthread_create (&threads[1], NULL, write_external, &stop));
    for (uint32_t session = 0; session < 2000; session++) {
        HevWorkerMeter *worker = hev_worker_meter_new ();

        hev_worker_meter_begin_session ();
        for (uint32_t i = 0; i < 100; i++)
            hev_worker_meter_peer_add (
                peer4 (worker, 0x0a300000 + session * 100 + i), 1, 2);
        hev_worker_meter_release (worker);
    }
    atomic_store (&stop, 1);
    assert (!pthread_join (threads[0], NULL));
    assert (!pthread_join (threads[1], NULL));
    hev_worker_meter_begin_session ();
    assert (!known_addresses ());
}

static void
report_write (int number)
{
    static const char text[] = "An update writes to memory of other workers\n";

    _exit (write (2, text, sizeof (text) - 1) > 0);
}

/* The memory of the module except for one worker and one of its counters. */
static void
protect_others (HevWorkerMeter *worker, HevWorkerMeterPeer *peer,
                int protection)
{
#ifdef __APPLE__
    unsigned long size;
    uint8_t *data = getsegmentdata (&_mh_execute_header, "__DATA", &size);
#else
    size_t page = sysconf (_SC_PAGESIZE);
    char *data = __data_start - (uintptr_t)__data_start % page;
    size_t size = (_end - data + page - 1) / page * page;
#endif

    assert (!mprotect (data, size, protection));
    for (int i = 0; i < separate_count; i++) {
        void *memory = separate[i].memory;

        if (memory != worker && memory != peer)
            assert (!mprotect (memory, separate[i].size, protection));
    }
}

/* After the first byte for an address, a worker writes to nothing but its own
 * counters: it shares no lock, no total and no other changing cache line. */
static void
test_independent_workers (void)
{
    HevWorkerMeter *worker, *other;
    HevWorkerMeterPeer *peer;

    separate_count = 0;
    worker = hev_worker_meter_new ();
    other = hev_worker_meter_new ();
    hev_worker_meter_begin_session ();
    peer = peer4 (worker, 0x0a000a01);
    assert (separate_count == 4);
    hev_worker_meter_peer_add (peer, 1, 2);
    hev_worker_meter_peer_add (&worker->unknown, 1, 2);
    hev_worker_meter_peer_add (peer4 (other, 0x0a000a01), 1, 2);

    signal (SIGSEGV, report_write);
    signal (SIGBUS, report_write);
    protect_others (worker, peer, PROT_READ);
    for (int i = 0; i < 10000; i++) {
        hev_worker_meter_peer_add (peer4 (worker, 0x0a000a01), 1, 2);
        hev_worker_meter_peer_add (hev_worker_meter_peer (worker, NULL, 0), 1,
                                   2);
    }
    protect_others (worker, peer, PROT_READ | PROT_WRITE);
    signal (SIGSEGV, SIG_DFL);
    signal (SIGBUS, SIG_DFL);

    assert (snapshot () == 2);
    check (0, "Unattributed", 10001, 20002);
    check (1, "10.0.10.1", 10002, 20004);
    separate_count = -1;
    hev_worker_meter_release (worker);
    hev_worker_meter_release (other);
}

/* The time to find the counter of a datagram grows with the number of addresses
 * that it is compared with. Each one can cost an access to the main memory. */
static void
test_many_addresses (void)
{
    const uint32_t count = 65536;
    HevWorkerMeter *worker = hev_worker_meter_new ();
    size_t compared = 0;

    hev_worker_meter_begin_session ();
    for (uint32_t i = 0; i < count; i++)
        hev_worker_meter_peer_add (peer4 (worker, 0x0a000001 + i), 1, 0);
    for (int i = 0; i < BUCKETS; i++) {
        size_t size = length (worker->buckets[i],
                              offsetof (HevWorkerMeterPeer, bucket_next));

        compared += size * (size + 1) / 2;
    }
    printf ("%u addresses: a datagram is compared with %.1f of them\n", count,
            (double)compared / count);
    fflush (stdout);
    assert (compared <= 10 * count);
    hev_worker_meter_release (worker);
}

int
main (int argc, char **argv)
{
    alarm (120);
    if (argc > 1) {
        test_independent_workers ();
        test_many_addresses ();
        return 0;
    }
    test_addresses ();
    test_allocation_failures ();
    test_wrapping ();
    test_order ();
    test_publication ();
    test_sessions ();
    test_release ();
    test_registry_gate ();
    test_appearance ();
    test_heavy_updates ();
    test_concurrent_sessions ();
    printf ("PASS counters: worker %zu, address %zu, part %zu bytes\n",
            sizeof (HevWorkerMeter), sizeof (Identity),
            sizeof (HevWorkerMeterPeer));
    return 0;
}
