/*
 * One association over more than nine minutes: the unchanged relay function, real
 * sockets, tasks and timers. SPEED only shortens the time, 1 is the real clock.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <netinet/in.h>
#include <sys/socket.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-system.h>
#include <hev-memory-allocator.h>

#include "hev-socks5-misc.h"

#ifndef SPEED
#define SPEED 20
#endif

typedef struct
{
    double time;
    size_t size;
} Event;

static Event events[16];
static int event_count;
static double began;

/* Seconds since the start, SPEED times faster than the real ones. */
static double
now (void)
{
    struct timespec ts;

    clock_gettime (CLOCK_MONOTONIC, &ts);
    return (ts.tv_sec + ts.tv_nsec / 1e9) * SPEED - began;
}

static int
test_clock (clockid_t clock, struct timespec *ts)
{
    double time = now () + 1000;

    assert (clock == CLOCK_MONOTONIC);
    ts->tv_sec = time;
    ts->tv_nsec = (time - ts->tv_sec) * 1e9;

    return 0;
}

static unsigned int
test_sleep (unsigned int ms)
{
    return hev_task_sleep ((ms + SPEED - 1) / SPEED) * SPEED;
}

static void
note (size_t size)
{
    assert (event_count < 16);
    events[event_count++] = (Event){ now (), size };
    printf ("%7.2f s: %zu bytes on the heap\n", now (), size);
    fflush (stdout);
}

static void *
test_malloc (size_t size)
{
    note (size);
    return hev_malloc (size);
}

static void *
test_realloc (void *ptr, size_t size)
{
    note (size);
    return hev_realloc (ptr, size);
}

static void
test_free (void *ptr)
{
    note (0);
    hev_free (ptr);
}

/*
 * AddressSanitizer: the scheduler copies the stack of a task that waits for
 * long, with the red zones between its variables. That copy is no error.
 */
const char *
__asan_default_suppressions (void)
{
    return "interceptor_via_fun:hev_task_system_schedule";
}

/* The variables are on that stack on every system. */
const char *
__asan_default_options (void)
{
    return "detect_stack_use_after_return=0";
}

#define clock_gettime test_clock
#define hev_task_sleep test_sleep
#define hev_malloc test_malloc
#define hev_realloc test_realloc
#define hev_free test_free
#include "hev-socks5-udp.c"
#undef hev_task_sleep

static HevSocks5 self;
static unsigned char bytes[48001];
static int control[2], front, client, relay, destination;
static struct sockaddr_in6 target;
static double ended;

static int
get_fd (HevSocks5UDP *udp)
{
    return front;
}

static void *
get_iface (HevObject *object, void *type)
{
    static HevSocks5UDPIface iface = { .get_fd = get_fd };

    return &iface;
}

static int
bind_any (HevSocks5 *socks, int fd, const struct sockaddr *dest)
{
    return 0;
}

static int
udp_socket (struct sockaddr_in6 *addr)
{
    int size = 256 * 1024;
    socklen_t len = sizeof (*addr);
    int fd;

    fd = hev_task_io_socket_socket (AF_INET6, SOCK_DGRAM, 0);
    assert (fd >= 0);
    assert (!setsockopt (fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof (size)));
    memset (addr, 0, sizeof (*addr));
    addr->sin6_family = AF_INET6;
    addr->sin6_addr = in6addr_loopback;
    assert (!bind (fd, (struct sockaddr *)addr, len));
    assert (!getsockname (fd, (struct sockaddr *)addr, &len));

    return fd;
}

static void
run_relay (void *data)
{
    assert (!hev_socks5_udp_splicer ((HevSocks5UDP *)&self, relay));
    ended = now ();
    hev_task_del_fd (hev_task_self (), front);
    hev_task_del_fd (hev_task_self (), relay);
}

static void
request (int size)
{
    static unsigned char data[60000];
    unsigned char head[22] = { [3] = HEV_SOCKS5_ADDR_TYPE_IPV6 };
    struct iovec iov[2] = { { head, 22 }, { bytes, size } };
    struct msghdr mh = { .msg_iov = iov, .msg_iovlen = 2 };
    int tries;

    memcpy (head + 4, &target.sin6_addr, 16);
    memcpy (head + 20, &target.sin6_port, 2);
    assert (sendmsg (client, &mh, 0) == 22 + size);
    for (tries = 0; recv (destination, data, sizeof (data), 0) != size; tries++)
        assert (tries < 2000 && !hev_task_sleep (1));
    assert (!memcmp (data, bytes, size));
}

static void
wait_until (double time)
{
    while (now () < time)
        hev_task_sleep ((time - now ()) * 1000 / SPEED + 1);
}

/*
 * The first datagram starts the cleanups, one every 60 seconds. The large sizes
 * are last needed at 30 and 150 seconds, so no demand ends close to a cleanup.
 */
static void
run_client (void *data)
{
    int i;

    request (48001);
    for (i = 1; i < 15; i++) {
        wait_until (i * 10);
        request (i == 3 ? 48001 : 1478);
    }
    wait_until (150);
    request (30001);
}

static void
expect (int index, size_t capacity, double time, double limit)
{
    int steps = (capacity - UDP_BUF_SIZE) / UDP_BUFFER_GROW_STEP;
    size_t size = capacity ? capacity + steps * 4 : 0;

    assert (index < event_count && events[index].size == size);
    assert (events[index].time >= time && events[index].time < limit);
}

int
main (void)
{
    static HevSocks5Class klass = { .base.iface = get_iface,
                                    .binder = bind_any };
    struct sockaddr_in6 addr, peer;
    HevTask *task;
    int i;

    for (i = 0; i < sizeof (bytes); i++)
        bytes[i] = i % 251;

    assert (!hev_task_system_init ());
    hev_socks5_set_udp_new_timeout (400000);
    hev_socks5_set_udp_timeout (400000);
    assert (!hev_task_io_socket_socketpair (AF_UNIX, SOCK_STREAM, 0, control));
    front = udp_socket (&addr);
    client = udp_socket (&peer);
    assert (!connect (front, (struct sockaddr *)&peer, sizeof (peer)));
    assert (!connect (client, (struct sockaddr *)&addr, sizeof (addr)));
    relay = udp_socket (&addr);
    destination = udp_socket (&target);

    HEV_OBJECT (&self)->klass = &klass.base;
    self.fd = control[0];
    self.type = HEV_SOCKS5_TYPE_UDP_IN_UDP;
    self.timeout = -1;
    self.udp_associated = 1;
    began = now ();

    task = hev_task_new (65536);
    hev_task_run (task, run_relay, NULL);
    task = hev_task_new (65536);
    hev_task_run (task, run_client, NULL);
    hev_task_system_run ();
    hev_task_system_fini ();
    printf ("%7.2f s: end of the association\n", ended);
    fflush (stdout);

    /* Memory returns in the sixth minute after each demand. */
    assert (event_count == 3);
    expect (0, 48500, 0, 30);
    expect (1, 30500, 330, 390);
    expect (2, 0, 450, 510);
    /* 400 seconds after the last datagram, no cleanup counts as traffic. */
    assert (ended >= 550 && ended < 630);
    printf ("PASS: memory returns on time at %d times the real speed\n", SPEED);

    return 0;
}
