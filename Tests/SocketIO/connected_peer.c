/* Which address gets the bytes of a socket. The core, its connect path and all
 * sockets are real, only the lookup of a connected peer can fail. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/udp.h>
#include <sys/socket.h>
#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-system.h>
#include "expect.h"

static int lookup_fails, lookups;

static int
fixture_getpeername (int fd, struct sockaddr *addr, socklen_t *len)
{
    lookups++;
    if (!lookup_fails)
        return getpeername (fd, addr, len);
    errno = EINVAL;
    return -1;
}

/* Not every OS takes the unspecified address for the own host. */
static int
fixture_connect (int fd, const struct sockaddr *addr, socklen_t len,
                 HevTaskIOYielder yielder, void *data)
{
    struct sockaddr_in6 real = *(const struct sockaddr_in6 *)addr;

    real.sin6_addr = in6addr_loopback;
    return hev_task_io_socket_connect (fd, (struct sockaddr *)&real, len,
                                       yielder, data);
}

#define hev_task_io_socket_getpeername fixture_getpeername
#include "hev-socks5-meter.c"
#undef hev_task_io_socket_getpeername
#define hev_task_io_socket_connect fixture_connect
#include "hev-socks5-server.c"
#undef hev_task_io_socket_connect

typedef struct
{
    const char *address;
    uint64_t in, out;
} Row;

static int finished;

static int
binder (HevSocks5 *self, int fd, const struct sockaddr *addr)
{
    return 0;
}

static void
visit (uint64_t id, uint64_t order, const char *address, uint64_t in,
       uint64_t out, void *context)
{
    const Row *row = context;

    while (row->address && strcmp (row->address, address))
        row++;
    if (row->in != in || row->out != out) {
        fprintf (stderr, "%s: in %llu out %llu, expected %llu and %llu\n",
                 address, (unsigned long long)in, (unsigned long long)out,
                 (unsigned long long)row->in, (unsigned long long)row->out);
        assert (0);
    }
}

static void
check (Row *rows, size_t count)
{
    expect (hev_worker_meter_try_snapshot (visit, rows, NULL, NULL), count);
}

static int
open_socket (int type, const char *ip, struct sockaddr_in6 *addr)
{
    socklen_t len = sizeof (*addr);
    int fd = hev_socks5_socket (type);

    *addr = (struct sockaddr_in6){ .sin6_family = AF_INET6 };
    assert (inet_pton (AF_INET6, ip, &addr->sin6_addr) == 1);
    expect (fd >= 0, 1);
    expect (bind (fd, (struct sockaddr *)addr, len), 0);
    expect (getsockname (fd, (struct sockaddr *)addr, &len), 0);
    return fd;
}

/* Darwin delivers on the loopback interface a moment after the call that sends,
 * and its accepted sockets do not block either. */
static void
wait_for_input (int fd)
{
    struct pollfd input = { .fd = fd, .events = POLLIN };

    expect (poll (&input, 1, 5000), 1);
}

/* The session writes 23 bytes and reads 17. */
static void
transfer (int fd, int other)
{
    char data[32] = "";

    expect (hev_task_io_socket_send (fd, data, 23, 0, NULL, NULL), 23);
    for (ssize_t left = 23, size; left; left -= size) {
        wait_for_input (other);
        size = read (other, data, sizeof (data));
        expect (size > 0 && size <= left, 1);
    }
    expect (write (other, data, 17), 17);
    expect (hev_task_io_socket_recv (fd, data, sizeof (data), 0, NULL, NULL),
            17);
}

static void
close_socket (int fd)
{
    hev_task_del_fd (hev_task_self (), fd);
    close (fd);
}

static void
test_connect (HevSocks5 *base)
{
    HevSocks5Server *self = HEV_SOCKS5_SERVER (base);
    struct sockaddr_in6 listening, addr;
    int listener = open_socket (SOCK_STREAM, "::1", &listening);

    expect (listen (listener, 1), 0);
    for (int unspecified = 0; unspecified < 2; unspecified++) {
        for (lookup_fails = 0; lookup_fails < 2; lookup_fails++) {
            const char *name = unspecified && lookup_fails ? "Unattributed" :
                                                             "::1";
            int accepted;

            hev_worker_meter_begin_session ();
            addr = listening;
            if (unspecified)
                addr.sin6_addr = in6addr_any;
            expect (hev_socks5_server_connect (self, &addr), 0);
            assert (!!IN6_IS_ADDR_UNSPECIFIED (&addr.sin6_addr) == unspecified);
            wait_for_input (listener);
            accepted = accept (listener, NULL, NULL);
            expect (accepted >= 0, 1);
            transfer (self->fds[0], accepted);
            check ((Row[]){ { name, 23, 17 }, { NULL } },
                   strcmp (name, "::1") ? 1 : 2);
            close (accepted);
            close_socket (self->fds[0]);
        }
    }
    lookup_fails = 0;
    close_socket (listener);
}

/* The client socket has its own peer, the first use of another connected socket
 * finds its peer, and each message with an address counts for this address. */
static void
test_sockets (HevSocks5 *base)
{
    struct sockaddr_in6 addr[2], from;
    struct sockaddr_in client = { .sin_family = AF_INET,
                                  .sin_addr.s_addr = htonl (0x0a000009) };
    socklen_t len = sizeof (from);
    char data[32] = "";
    int pair[2];
    int udp[2];

    hev_worker_meter_begin_session ();
    expect (socketpair (AF_UNIX, SOCK_STREAM, 0, pair), 0);
    base->fd = pair[0];
    base->io_peers[0] = hev_worker_meter_peer (
        base->io_worker, (struct sockaddr *)&client, sizeof (client));
    transfer (pair[0], pair[1]);

    for (int i = 0; i < 2; i++)
        udp[i] = open_socket (SOCK_DGRAM, "::1", &addr[i]);
    for (int i = 0; i < 2; i++)
        expect (connect (udp[i], (struct sockaddr *)&addr[!i], len), 0);
    base->io_peers[1] = NULL;
    lookup_fails = 1;
    transfer (udp[0], udp[1]);
    lookup_fails = 0;
    lookups = 0;
    transfer (udp[0], udp[1]);
    transfer (udp[0], udp[1]);
    expect (lookups, 1);
    check ((Row[]){ { "10.0.0.9", 23, 17 },
                    { "Unattributed", 23, 17 },
                    { "::1", 46, 34 },
                    { NULL } },
           3);
    close_socket (udp[0]);
    close_socket (udp[1]);

    udp[0] = open_socket (SOCK_DGRAM, "::1", &addr[0]);
    udp[1] = hev_socks5_socket (SOCK_DGRAM);
    expect (udp[1] >= 0, 1);
    expect (hev_task_io_socket_sendto (udp[1], data, 9, 0,
                                       (struct sockaddr *)&addr[0], len, NULL,
                                       NULL),
            9);
    expect (hev_task_io_socket_recvfrom (udp[0], data, 4, 0,
                                         (struct sockaddr *)&from, &len, NULL,
                                         NULL),
            4);
    expect (lookups, 1);
    check ((Row[]){ { "10.0.0.9", 23, 17 },
                    { "Unattributed", 23, 17 },
                    { "::1", 55, 38 },
                    { NULL } },
           3);
    close_socket (udp[0]);
    close_socket (udp[1]);
    close (pair[0]);
    close (pair[1]);
}

/* The server reads one byte of each datagram that came before it connected the
 * relay socket. The byte counts for the sender. */
static void
test_drain (HevSocks5 *base)
{
    static const char *const names[] = { "::1", "::ffff:127.0.0.1" };
    struct sockaddr_in6 relay, sender;
    socklen_t len = sizeof (sender);
    int fd = open_socket (SOCK_DGRAM, "::", &relay);

    hev_worker_meter_begin_session ();
    base->io_peers[1] = NULL;
    for (int i = 0; i < 2; i++) {
        int other = open_socket (SOCK_DGRAM, names[i], &sender);

        relay.sin6_addr = sender.sin6_addr;
        expect (sendto (other, "abc", 3, 0, (struct sockaddr *)&relay, len), 3);
        close_socket (other);
        wait_for_input (fd);
    }
    expect (connect (fd, (struct sockaddr *)&sender, len), 0);
    /* The second one can still arrive, it comes from the connected address. */
    for (int i = 0;
         i < 5000 && hev_worker_meter_try_snapshot (NULL, NULL, NULL, NULL) < 3;
         i++) {
        hev_socks5_server_udp_drain (fd);
        usleep (1000);
    }
    check (
        (Row[]){ { "::1", 0, 1 }, { "127.0.0.1", 0, 1 }, { "Unattributed" } },
        3);
    close_socket (fd);
}

#if defined(__linux__) && defined(UDP_SEGMENT)
#include <sys/syscall.h>

static size_t accepted;
static int segmented;

/* The relay calls this one, which also looks at what the OS accepted. */
int
sendmmsg (int fd, struct mmsghdr *msgv, unsigned int num, int flags)
{
    int res = syscall (SYS_sendmmsg, fd, msgv, num, flags);

    for (int i = 0; i < res; i++) {
        accepted += msgv[i].msg_len;
        segmented += msgv[i].msg_hdr.msg_controllen > 0;
    }
    return res;
}

/* Linux accepts equal datagrams as one segmented send, which counts once. */
static void
test_segments (HevWorkerMeter *worker, const char *ip, const char *name)
{
    static const struct
    {
        int count, size, growth;
    } cases[] = { { 1, 100, 0 }, { 2, 100, 0 },   { 2, 100, 1 },
                  { 2, 0, 0 },   { 65, 1000, 0 }, { 2, 48001, 0 } };
    static char data[65536];
    HevSocks5Addr target = { .atype = HEV_SOCKS5_ADDR_TYPE_IPV4 };
    HevSocks5Server *self = hev_socks5_server_new (-1);
    HevSocks5 *base = HEV_SOCKS5 (self);
    struct sockaddr_in6 addr;
    int client = open_socket (SOCK_DGRAM, ip, &addr);
    int fd = hev_socks5_socket (SOCK_DGRAM);
    int none = 0;
    int supported;

    supported = !setsockopt (fd, SOL_UDP, UDP_SEGMENT, &none, sizeof (none));
    expect (connect (fd, (struct sockaddr *)&addr, sizeof (addr)), 0);
    self->fds[1] = fd;
    base->type = HEV_SOCKS5_TYPE_UDP_IN_UDP;
    base->udp_associated = 1;
    base->io_worker = worker;
    hev_socks5_meter_run (base);
    for (size_t i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
        int count = cases[i].count;
        HevSocks5UDPMsg msgv[65];
        size_t sent = 0;

        hev_worker_meter_begin_session ();
        for (int k = 0; k < count; k++) {
            msgv[k].addr = &target;
            msgv[k].buf = data;
            msgv[k].len = cases[i].size + k * cases[i].growth;
            sent += 10 + msgv[k].len;
        }
        accepted = segmented = 0;
        expect (hev_socks5_udp_sendmmsg (HEV_SOCKS5_UDP (self), msgv, count),
                count);
        for (int k = 0; k < count; k++) {
            wait_for_input (client);
            expect (recv (client, data, sizeof (data), 0), 10 + msgv[k].len);
        }
        expect (accepted, sent);
        expect (segmented > 0, supported && count > 1 && !cases[i].growth &&
                                   cases[i].size < 2000);
        check ((Row[]){ { name, sent, 0 }, { NULL } }, 2);
    }
    printf ("segmented sends to %s: %s\n", name,
            supported ? "counted" : "not supported by this kernel");
    close_socket (client);
    hev_object_unref (HEV_OBJECT (self));
}
#endif

static void
run (void *data)
{
    HevSocks5ServerClass klass = { 0 };
    HevSocks5Server self = { 0 };
    HevSocks5 *base = HEV_SOCKS5 (&self);

    HEV_SOCKS5_CLASS (&klass)->binder = binder;
    HEV_OBJECT (base)->klass = HEV_OBJECT_CLASS (&klass);
    base->fd = -1;
    base->timeout = -1;
    base->io_worker = hev_worker_meter_new ();
    assert (base->io_worker);
    hev_socks5_meter_run (base);
    test_connect (base);
    test_sockets (base);
    test_drain (base);
#if defined(__linux__) && defined(UDP_SEGMENT)
    test_segments (base->io_worker, "::1", "::1");
    test_segments (base->io_worker, "::ffff:127.0.0.1", "127.0.0.1");
#endif
    hev_worker_meter_release (base->io_worker);
    finished = 1;
}

int
main (void)
{
    alarm (30);
    assert (hev_task_system_init () == 0);
    hev_task_run (hev_task_new (-1), run, NULL);
    hev_task_system_run ();
    hev_task_system_fini ();
    assert (finished);
    puts ("PASS connected peer");
    return 0;
}
