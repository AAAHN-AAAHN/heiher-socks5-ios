/* Which address gets the bytes of a socket. The core, its connect path and all
 * sockets are real, only the lookup of a connected peer can fail. */
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-system.h>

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
    assert (wm_try_snapshot (visit, rows, NULL, NULL) == count);
}

static int
open_loopback (int type, struct sockaddr_in6 *addr)
{
    socklen_t len = sizeof (*addr);
    int fd = hev_socks5_socket (type);

    *addr = (struct sockaddr_in6){ .sin6_family = AF_INET6,
                                   .sin6_addr = in6addr_loopback };
    assert (fd >= 0 && !bind (fd, (struct sockaddr *)addr, len));
    assert (!getsockname (fd, (struct sockaddr *)addr, &len));
    return fd;
}

/* The session writes 23 bytes and reads 17. */
static void
transfer (int fd, int other)
{
    char data[32] = "";

    assert (hev_task_io_socket_send (fd, data, 23, 0, NULL, NULL) == 23);
    assert (read (other, data, sizeof (data)) == 23);
    assert (write (other, data, 17) == 17);
    assert (hev_task_io_socket_recv (fd, data, sizeof (data), 0, NULL, NULL) ==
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
    int listener = open_loopback (SOCK_STREAM, &listening);

    assert (!listen (listener, 1));
    for (int unspecified = 0; unspecified < 2; unspecified++) {
        for (lookup_fails = 0; lookup_fails < 2; lookup_fails++) {
            const char *name = unspecified && lookup_fails ? "Unattributed" :
                                                             "::1";
            int accepted;

            wm_begin_session ();
            addr = listening;
            if (unspecified)
                addr.sin6_addr = in6addr_any;
            assert (!hev_socks5_server_connect (self, &addr));
            assert (!!IN6_IS_ADDR_UNSPECIFIED (&addr.sin6_addr) == unspecified);
            accepted = accept (listener, NULL, NULL);
            assert (accepted >= 0);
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

    wm_begin_session ();
    assert (!socketpair (AF_UNIX, SOCK_STREAM, 0, pair));
    base->fd = pair[0];
    base->io_peers[0] =
        wm_peer (base->io_worker, (struct sockaddr *)&client, sizeof (client));
    transfer (pair[0], pair[1]);

    for (int i = 0; i < 2; i++)
        udp[i] = open_loopback (SOCK_DGRAM, &addr[i]);
    for (int i = 0; i < 2; i++)
        assert (!connect (udp[i], (struct sockaddr *)&addr[!i], len));
    base->io_peers[1] = NULL;
    lookup_fails = 1;
    transfer (udp[0], udp[1]);
    lookup_fails = 0;
    lookups = 0;
    transfer (udp[0], udp[1]);
    transfer (udp[0], udp[1]);
    assert (lookups == 1);
    check ((Row[]){ { "10.0.0.9", 23, 17 },
                    { "Unattributed", 23, 17 },
                    { "::1", 46, 34 },
                    { NULL } },
           3);
    close_socket (udp[0]);
    close_socket (udp[1]);

    udp[0] = open_loopback (SOCK_DGRAM, &addr[0]);
    udp[1] = hev_socks5_socket (SOCK_DGRAM);
    assert (udp[1] >= 0);
    assert (hev_task_io_socket_sendto (udp[1], data, 9, 0,
                                       (struct sockaddr *)&addr[0], len, NULL,
                                       NULL) == 9);
    assert (hev_task_io_socket_recvfrom (udp[0], data, 4, 0,
                                         (struct sockaddr *)&from, &len, NULL,
                                         NULL) == 4);
    assert (lookups == 1);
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
    base->io_worker = wm_worker_new ();
    assert (base->io_worker);
    hev_meter_run (base);
    test_connect (base);
    test_sockets (base);
    wm_worker_release (base->io_worker);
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
