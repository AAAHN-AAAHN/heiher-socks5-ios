/*
 * The price of the dynamic buffer with the real clock and allocator: it grows
 * for a datagram of 48001 bytes, shrinks to 30500 bytes and is released.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "hev-socks5-udp.c"

#define ROUNDS 5000
#define LIMIT 100000 /* ns for growing, both cleanups and the release. */

static double
now (void)
{
    struct timespec ts;

    clock_gettime (CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e9 + ts.tv_nsec;
}

/* The time of one cleanup that finds the last need of the size expired. */
static double
clean (HevSocks5UDPBuffer *buffer, unsigned int size, int result)
{
    unsigned int *need_ts = &buffer->need_ts[udp_buffer_steps (size) - 1];
    double start;

    *need_ts -= UDP_BUFFER_HOLD_SECONDS * 1000;
    buffer->clean_ts = hev_socks5_udp_time_ms ();
    start = now ();
    assert (udp_buffer_clean (buffer) == result);
    return now () - start;
}

int
main (void)
{
    double grow = 0, shrink = 0, release = 0, idle = 0, start;
    HevSocks5UDPBuffer buffer = { 0 };
    int i;

    for (i = 0; i < ROUNDS; i++) {
        start = now ();
        memset (udp_buffer_grow (&buffer, 48001), i, 48001);
        udp_buffer_need (&buffer, 48001);
        grow += now () - start;
        udp_buffer_need (&buffer, 30001);
        shrink += clean (&buffer, 48001, UDP_BUFFER_CLEANUP_SECONDS * 1000);
        assert (buffer.steps == 58);
        release += clean (&buffer, 30001, -1);
        assert (!buffer.steps);
    }
    start = now ();
    for (i = 0; i < ROUNDS; i++)
        assert (udp_buffer_clean (&buffer) == -1);
    idle = now () - start;

    printf ("grow and fill %.0f ns, shrink %.0f ns, release %.0f ns, "
            "cleanup check without a buffer %.1f ns\n",
            grow / ROUNDS, shrink / ROUNDS, release / ROUNDS, idle / ROUNDS);
    fflush (stdout);
    assert ((grow + shrink + release) / ROUNDS < LIMIT);
    puts ("PASS: cost of growing and shrinking");

    return 0;
}
