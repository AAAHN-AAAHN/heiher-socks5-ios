/* Gives the same work to two SOCKS servers on 127.0.0.1, in the order 0 1 1 0,
 * so that all that the machine does besides meets both of them.
 * usage: load PORT PID PORT PID TURNS datagrams COUNT WINDOW SIZE
 *        load PORT PID PORT PID TURNS stream BLOCKS
 *        load PORT PID PORT PID TURNS connections COUNT
 *        load PORT PID PORT PID 0 idle COUNT
 * Prints for each turn of both servers the time that it took and the CPU time
 * of the servers, in microseconds. For idle associations it prints the memory
 * of the servers in KiB. */
#include <arpa/inet.h>
#include <assert.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#include <mach/mach_time.h>
#endif
#include "expect.h"

static int ports[2], pids[2], turns, count, window, size;
static int fds[2], service;
static char block[1 << 16];

static double
now (void)
{
    struct timespec time;

    clock_gettime (CLOCK_MONOTONIC, &time);
    return time.tv_sec * 1e6 + time.tv_nsec / 1e3;
}

#ifdef __APPLE__
static struct rusage_info_v0
usage (int pid)
{
    struct rusage_info_v0 info;

    assert (!proc_pid_rusage (pid, RUSAGE_INFO_V0, (rusage_info_t *)&info));
    return info;
}

static double
cpu_time (int pid)
{
    struct rusage_info_v0 info = usage (pid);
    mach_timebase_info_data_t unit;

    mach_timebase_info (&unit);
    return (info.ri_user_time + info.ri_system_time) * unit.numer / unit.denom /
           1e3;
}

static long
memory (int pid)
{
    return usage (pid).ri_phys_footprint >> 10;
}
#else
static double
cpu_time (int pid)
{
    struct timespec time;
    clockid_t clock;

    assert (!clock_getcpuclockid (pid, &clock));
    assert (!clock_gettime (clock, &time));
    return time.tv_sec * 1e6 + time.tv_nsec / 1e3;
}

static long
memory (int pid)
{
    char path[32];
    FILE *file;
    long pages;

    snprintf (path, sizeof (path), "/proc/%d/statm", pid);
    file = fopen (path, "r");
    assert (file && fscanf (file, "%*d %ld", &pages) == 1);
    fclose (file);
    return pages * sysconf (_SC_PAGESIZE) >> 10;
}
#endif

static int
bound_socket (int type)
{
    struct sockaddr_in addr = { .sin_family = AF_INET };
    struct linger reset = { .l_onoff = 1 };
    struct timeval limit = { .tv_sec = 30 };
    int fd = socket (AF_INET, type, 0);

    addr.sin_addr.s_addr = htonl (INADDR_LOOPBACK);
    expect (fd >= 0, 1);
    expect (setsockopt (fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof (limit)),
            0);
    /* A normal end would keep the port in use for a while, and thousands of
     * connections would use up all ports. Accepted sockets inherit this. */
    expect (setsockopt (fd, SOL_SOCKET, SO_LINGER, &reset, sizeof (reset)), 0);
    expect (bind (fd, (struct sockaddr *)&addr, sizeof (addr)), 0);
    return fd;
}

static int
port_of (int fd)
{
    struct sockaddr_in addr;
    socklen_t length = sizeof (addr);

    expect (getsockname (fd, (struct sockaddr *)&addr, &length), 0);
    return ntohs (addr.sin_port);
}

static void
connect_to (int fd, int port)
{
    struct sockaddr_in addr = { .sin_family = AF_INET };

    addr.sin_addr.s_addr = htonl (INADDR_LOOPBACK);
    addr.sin_port = htons (port);
    expect (connect (fd, (struct sockaddr *)&addr, sizeof (addr)), 0);
}

static void
exchange (int fd, const void *request, size_t length, void *reply, size_t want)
{
    expect (send (fd, request, length, 0), length);
    expect (recv (fd, reply, want, MSG_WAITALL), want);
}

/* The limit of a socket does not apply to accept on macOS. */
static int
next_connection (int listener)
{
    struct pollfd waiting = { .fd = listener, .events = POLLIN };

    expect (poll (&waiting, 1, 30000), 1);
    return accept (listener, NULL, NULL);
}

/* Returns the port in the reply. */
static int
request (int fd, int server, int command, int port)
{
    unsigned char bytes[22] = { 5, command, 0, 1,         127,
                                0, 0,       1, port >> 8, port & 255 };
    unsigned char method[2];

    connect_to (fd, ports[server]);
    exchange (fd, "\x05\x01\x00", 3, method, 2);
    expect (method[0], 5);
    expect (method[1], 0);
    exchange (fd, bytes, 10, bytes, 4);
    expect (bytes[0], 5);
    expect (bytes[1], 0);
    port = bytes[3] == 1 ? 6 : 18;
    expect (recv (fd, bytes, port, MSG_WAITALL), port);
    return bytes[port - 2] << 8 | bytes[port - 1];
}

static void *
return_datagrams (void *unused)
{
    char bytes[2048];

    for (;;) {
        struct sockaddr_in peer;
        socklen_t length = sizeof (peer);
        ssize_t res = recvfrom (service, bytes, sizeof (bytes), 0,
                                (struct sockaddr *)&peer, &length);

        if (res > 0)
            expect (sendto (service, bytes, res, 0, (struct sockaddr *)&peer,
                            length),
                    res);
    }
    return NULL;
}

static void
start (void *(*function) (void *), void *argument)
{
    pthread_t thread;

    assert (!pthread_create (&thread, NULL, function, argument));
    assert (!pthread_detach (thread));
}

static void
open_datagrams (int server)
{
    if (!server) {
        service = bound_socket (SOCK_DGRAM);
        start (return_datagrams, NULL);
    }
    fds[server] = bound_socket (SOCK_DGRAM);
    connect_to (fds[server], request (bound_socket (SOCK_STREAM), server, 3,
                                      port_of (fds[server])));
}

static void
send_datagrams (int server)
{
    int port = port_of (service);
    unsigned char bytes[2048] = { 0, 0, 0, 1,         127,
                                  0, 0, 1, port >> 8, port & 255 };

    for (int i = 0; i < count; i += window) {
        for (int k = 0; k < window; k++)
            expect (send (fds[server], bytes, 10 + size, 0), 10 + size);
        for (int k = 0; k < window; k++)
            expect (recv (fds[server], bytes + 1024, 1024, 0) >= 10 + size, 1);
    }
}

/* Confirms each block. */
static void *
receive_stream (void *fd)
{
    char bytes[sizeof (block)];

    while (recv ((intptr_t)fd, bytes, sizeof (bytes), MSG_WAITALL) ==
           sizeof (bytes))
        expect (send ((intptr_t)fd, "x", 1, 0), 1);
    return NULL;
}

static void
open_stream (int server)
{
    int listener = bound_socket (SOCK_STREAM);

    expect (listen (listener, SOMAXCONN), 0);
    fds[server] = bound_socket (SOCK_STREAM);
    request (fds[server], server, 1, port_of (listener));
    start (receive_stream, (void *)(intptr_t)next_connection (listener));
}

static void
send_stream (int server)
{
    char byte;

    for (int i = 0; i < count; i++)
        exchange (fds[server], block, sizeof (block), &byte, 1);
}

static void
open_listener (int server)
{
    fds[server] = bound_socket (SOCK_STREAM);
    expect (listen (fds[server], SOMAXCONN), 0);
}

static void
make_connections (int server)
{
    for (int i = 0; i < count; i++) {
        int fd = bound_socket (SOCK_STREAM), other;
        char byte;

        request (fd, server, 1, port_of (fds[server]));
        other = next_connection (fds[server]);
        expect (send (other, "x", 1, 0), 1);
        expect (recv (fd, &byte, 1, 0), 1);
        close (other);
        close (fd);
    }
}

static void
open_idle (int server)
{
    long used[2] = { 0 };
    int same = 0;

    for (int i = 0; i < count; i++)
        request (bound_socket (SOCK_STREAM), server, 3, 9);
    if (!server)
        return;

    /* The servers give back the stacks after one idle second, on a busy machine
     * later, so the memory has to stay the same for a while. */
    for (int i = 0; i < 60 && same < 3; i++) {
        long last[2] = { used[0], used[1] };

        sleep (1);
        used[0] = memory (pids[0]);
        used[1] = memory (pids[1]);
        same = memcmp (used, last, sizeof (used)) ? 0 : same + 1;
    }
    if (same < 3) {
        fputs ("Idle memory did not stabilize within 60 seconds\n", stderr);
        exit (EXIT_FAILURE);
    }
    printf ("%ld %ld\n", used[0], used[1]);
}

static const struct
{
    const char *name;
    void (*open) (int server);
    void (*run) (int server);
} loads[] = { { "datagrams", open_datagrams, send_datagrams },
              { "stream", open_stream, send_stream },
              { "connections", open_listener, make_connections },
              { "idle", open_idle } };

int
main (int argc, char **argv)
{
    int load = 0;

    assert (argc >= 8);
    for (int i = 0; i < 2; i++) {
        ports[i] = atoi (argv[1 + 2 * i]);
        pids[i] = atoi (argv[2 + 2 * i]);
    }
    turns = atoi (argv[5]);
    while (strcmp (argv[6], loads[load].name))
        load++;
    count = atoi (argv[7]);
    if (argc == 10) {
        window = atoi (argv[8]);
        size = atoi (argv[9]);
        assert (count % window == 0 && size <= 1000);
    }
    loads[load].open (0);
    loads[load].open (1);
    for (int i = 0; i < 2 * turns;) {
        double cpu[2] = { cpu_time (pids[0]), cpu_time (pids[1]) }, spent[2];

        for (int k = 0; k < 2; k++, i++) {
            int server = (i ^ i >> 1) & 1;
            double begin = now ();

            loads[load].run (server);
            spent[server] = now () - begin;
        }
        printf ("%.1f %.1f %.1f %.1f\n", spent[0], spent[1],
                cpu_time (pids[0]) - cpu[0], cpu_time (pids[1]) - cpu[1]);
    }
    return 0;
}
