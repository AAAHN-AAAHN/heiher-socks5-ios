/*
 * The rules of the dynamic buffer and of the idle wait. The source under test is
 * the patched file itself, only the clock, the allocator and the task wait are
 * scripted.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <hev-task.h>
#include <hev-memory-allocator.h>

static uint64_t now_ms;
static size_t live, live_size;
static int allocations, clock_reads, fail_next;
static unsigned int waits[256];
static int wait_count, trims, swaps, yields;
static unsigned int io_after;

static int
test_clock (clockid_t clock, struct timespec *ts)
{
    assert (clock == CLOCK_MONOTONIC);
    ts->tv_sec = now_ms / 1000;
    ts->tv_nsec = now_ms % 1000 * 1000000;
    clock_reads++;
    return 0;
}

static void *
test_realloc (void *ptr, size_t size)
{
    allocations++;
    if (fail_next) {
        fail_next = 0;
        return NULL;
    }
    ptr = realloc (ptr, size);
    assert (ptr);
    live_size = size;
    return ptr;
}

static void *
test_malloc (size_t size)
{
    void *ptr = test_realloc (NULL, size);

    if (ptr) {
        memset (ptr, 0xa5, size);
        live++;
    }
    return ptr;
}

static void
test_free (void *ptr)
{
    /* The slice allocator of the server does not accept NULL. */
    assert (ptr && live == 1);
    live--;
    live_size = 0;
    free (ptr);
}

static unsigned int
test_sleep (unsigned int ms)
{
    assert (wait_count < 256);
    waits[wait_count++] = ms;
    if (io_after && io_after < ms) {
        now_ms += io_after;
        return ms - io_after;
    }
    now_ms += ms;
    return 0;
}

static void
test_yield (HevTaskYieldType type)
{
    assert (type == HEV_TASK_WAITIO);
    yields++;
}

static void
test_trim (void)
{
    trims++;
}

static void
test_swap (void)
{
    swaps++;
}

#define clock_gettime test_clock
#define hev_malloc test_malloc
#define hev_realloc test_realloc
#define hev_free test_free
#define hev_task_sleep test_sleep
#define hev_task_yield test_yield
#define hev_task_trim_stack test_trim
#define hev_task_swap_out_stack test_swap
#include "hev-socks5-udp.c"

static unsigned int
capacity (const HevSocks5UDPBuffer *buffer)
{
    return UDP_BUF_SIZE + buffer->steps * UDP_BUFFER_GROW_STEP;
}

static void
need (HevSocks5UDPBuffer *buffer, unsigned int size)
{
    unsigned char *data = udp_buffer_grow (buffer, size);

    assert (data && capacity (buffer) >= size);
    /* The whole datagram fits behind the times of the grow steps. */
    assert (data == (void *)(buffer->need_ts + buffer->steps));
    assert (live_size == (size_t)(data - (unsigned char *)buffer->need_ts) +
                             capacity (buffer));
    memset (data, 0x5a, size);
    udp_buffer_need (buffer, size);
}

static void
rounding (void)
{
    static const unsigned int sizes[][2] = {
        { 1501, 2000 },   { 2000, 2000 },   { 2001, 2500 },
        { 48000, 48000 }, { 48001, 48500 }, { 65536, 66000 },
        { 65537, 66000 }, { 70001, 70500 }, { 1000000, 1000000 },
    };
    size_t i;

    for (i = 0; i < sizeof (sizes) / sizeof (sizes[0]); i++) {
        HevSocks5UDPBuffer buffer = { 0 };

        allocations = 0;
        need (&buffer, sizes[i][0]);
        assert (capacity (&buffer) == sizes[i][1] && allocations == 1);
        need (&buffer, 1501);
        need (&buffer, sizes[i][1]);
        assert (capacity (&buffer) == sizes[i][1] && allocations == 1);
        test_free (buffer.need_ts);
    }
    puts ("PASS: one allocation per growth, rounded up by 500, no upper limit");
}

/*
 * 48001 bytes at A, 30001 bytes two minutes later, nothing above 1500 after
 * that. An earlier need moves the cleanup to every phase of its 60 seconds.
 */
static void
timeline (void)
{
    unsigned int phase;

    for (phase = 0; phase < 60000; phase += 7) {
        HevSocks5UDPBuffer buffer = { 0 };
        uint64_t begin = now_ms + phase;
        int lowered = 0;
        int second = 0;
        int wait;

        if (phase)
            need (&buffer, 1501);
        now_ms = begin;
        udp_buffer_clean (&buffer);
        need (&buffer, 48001);
        assert (capacity (&buffer) == 48500);

        for (wait = udp_buffer_clean (&buffer); wait >= 0;
             wait = udp_buffer_clean (&buffer)) {
            uint64_t age;

            assert (wait > 0 && wait <= 60000);
            if (!second && now_ms + wait >= begin + 120000) {
                now_ms = begin + 120000;
                need (&buffer, 30001);
                assert (capacity (&buffer) == 48500);
                second = 1;
                continue;
            }
            now_ms += wait;
            clock_reads = 0;
            if (udp_buffer_clean (&buffer) < 0)
                break;
            assert (clock_reads == 1);
            age = now_ms - begin;
            if (capacity (&buffer) == 48500) {
                assert (age < 300000);
            } else {
                assert (capacity (&buffer) == 30500 && live == 1);
                assert (lowered || (age >= 300000 && age < 360000));
                assert (age < 420000);
                lowered = 1;
            }
        }
        assert (second && lowered && !buffer.steps && !live);
        assert (now_ms - begin >= 420000 && now_ms - begin < 480000);
    }

    /* Without extra capacity there is no deadline and not even a clock read. */
    {
        HevSocks5UDPBuffer buffer = { 0 };

        clock_reads = 0;
        assert (udp_buffer_clean (&buffer) == -1 && !clock_reads);
    }
    puts ("PASS: 48500 until [A+5, A+6) minutes, 30500 until [A+7, A+8), "
          "then no heap memory, for every phase of the cleanup");
}

static void
allocation_failures (void)
{
    HevSocks5UDPBuffer buffer = { 0 };
    unsigned int *need_ts;

    fail_next = 1;
    assert (!udp_buffer_grow (&buffer, 48001) && !buffer.steps && !live);
    assert (udp_buffer_clean (&buffer) == -1);

    need (&buffer, 2001);
    need_ts = buffer.need_ts;
    now_ms += 1000;
    fail_next = 1;
    assert (!udp_buffer_grow (&buffer, 48001));
    assert (buffer.need_ts == need_ts && capacity (&buffer) == 2500);
    assert (udp_buffer_clean (&buffer) == 59000);

    /* A failed shrink keeps the larger buffer until the next cleanup. */
    need (&buffer, 48001);
    now_ms += 299000;
    need (&buffer, 30001);
    now_ms += 1000;
    fail_next = 1;
    assert (udp_buffer_clean (&buffer) == 60000);
    assert (!fail_next && capacity (&buffer) == 48500);
    now_ms += 60000;
    assert (udp_buffer_clean (&buffer) == 60000);
    assert (capacity (&buffer) == 30500);
    test_free (buffer.need_ts);
    puts ("PASS: a failed growth or shrink keeps the present buffer");
}

static unsigned int
random_number (void)
{
    static uint32_t seed = 1827389;

    seed = seed * 1664525u + 1013904223u;
    return seed >> 4;
}

/* The per step times must give what a full history of all datagrams would. */
static void
histories (void)
{
    enum
    {
        EVENTS = 2400
    };
    static uint64_t times[EVENTS];
    static unsigned int sizes[EVENTS];
    unsigned long cleanups = 0;
    int history, event, i;

    for (history = 0; history < 80; history++) {
        HevSocks5UDPBuffer buffer = { 0 };

        /* The clock of the buffer has 32 bits and wraps within a history. */
        now_ms = ((uint64_t)history + 1) * UINT32_MAX - 1000000;
        for (event = 0; event < EVENTS; event++) {
            unsigned int size = random_number () % 100001;
            unsigned int before = buffer.clean_ts;
            unsigned int steps = buffer.steps;

            now_ms += random_number () % 7000;
            if (event % 5)
                size %= 8001;
            times[event] = now_ms;
            sizes[event] = size;
            if (size > UDP_BUF_SIZE)
                need (&buffer, size);
            /* Neither a need nor a growth moves the next cleanup. */
            assert (!steps || buffer.clean_ts == before);
            before = buffer.clean_ts;
            udp_buffer_clean (&buffer);
            if (buffer.steps && buffer.clean_ts != before) {
                unsigned int wanted = UDP_BUF_SIZE;

                for (i = event; i >= 0 && now_ms - times[i] < 300000; i--) {
                    unsigned int rounded = (sizes[i] + 499) / 500 * 500;
                    if (wanted < rounded)
                        wanted = rounded;
                }
                assert (capacity (&buffer) == wanted);
                cleanups++;
            }
        }
        now_ms += 360000;
        udp_buffer_clean (&buffer);
        assert (!buffer.steps && !live);
    }
    assert (cleanups > 5000);
    printf ("PASS: %lu cleanups agree with a full packet history, with a "
            "wrapping clock\n",
            cleanups);
}

static int
idle_until_end (HevSocks5 *self, HevSocks5UDPBuffer *buffer)
{
    int idle = 0;

    wait_count = trims = swaps = yields = 0;
    while (idle >= 0 && !yields)
        idle = udp_idle_wait (self, idle, udp_buffer_clean (buffer));

    return idle;
}

static void
expect_waits (int count, const unsigned int *expected)
{
    assert (wait_count == count);
    assert (!memcmp (waits, expected, count * sizeof (waits[0])));
}

static void
idle_waits (void)
{
    HevSocks5 self = { .type = HEV_SOCKS5_TYPE_UDP_IN_TCP };
    HevSocks5UDPBuffer buffer = { 0 };
    uint64_t begin;

    /* Upstream's idle time without extra capacity: release after 1 second. */
    self.timeout = 130000;
    begin = now_ms;
    assert (idle_until_end (&self, &buffer) == -1);
    expect_waits (2, (unsigned int[]){ 1000, 129000 });
    assert (now_ms - begin == 130000 && trims == 1 && swaps == 1);

    self.timeout = 700;
    assert (idle_until_end (&self, &buffer) == -1);
    expect_waits (1, (unsigned int[]){ 700 });

    self.timeout = -1;
    assert (idle_until_end (&self, &buffer) == 0);
    expect_waits (1, (unsigned int[]){ 1000 });
    assert (trims == 1 && swaps == 1 && yields == 1);

    self.timeout = 0;
    assert (idle_until_end (&self, &buffer) == -1);
    expect_waits (1, (unsigned int[]){ 0 });
    assert (!trims && !swaps);

    /* Cleanups in between neither end nor extend the communication timeout. */
    self.timeout = 130000;
    need (&buffer, 48001);
    begin = now_ms;
    assert (idle_until_end (&self, &buffer) == -1);
    expect_waits (4, (unsigned int[]){ 1000, 59000, 60000, 10000 });
    assert (now_ms - begin == 130000 && trims == 1 && swaps == 3);
    assert (self.timeout == 130000 && capacity (&buffer) == 48500);

    /* A cleanup and the timeout at the same moment. */
    self.timeout = 50000;
    assert (idle_until_end (&self, &buffer) == -1);
    expect_waits (2, (unsigned int[]){ 1000, 49000 });

    /* No limit: only the cleanups wake the association, then nothing does. */
    self.timeout = -1;
    assert (idle_until_end (&self, &buffer) == 0);
    expect_waits (3, (unsigned int[]){ 1000, 59000, 60000 });
    assert (yields == 1 && !buffer.steps && !live);

    /* Traffic starts the idle time again. */
    self.timeout = 130000;
    io_after = 400;
    assert (udp_idle_wait (&self, 5000, -1) == 0);
    io_after = 0;
    puts ("PASS: cleanup and communication timeout are independent, the idle "
          "stack release is kept");
}

int
main (void)
{
    now_ms = 1000000;
    rounding ();
    timeline ();
    allocation_failures ();
    histories ();
    idle_waits ();

    return 0;
}
