/*
 * The relay port of whole associations: a configured port is shared, one that
 * the system chooses belongs to a single association.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <netinet/in.h>
#include <sys/socket.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-system.h>

#include "hev-socks5-session.c"

enum
{
    COUNT = 3,
};

static const struct sockaddr_in6 loopback = {
    .sin6_family = AF_INET6,
    .sin6_addr.s6_addr = { [10] = 0xff, 0xff, 127, 0, 0, 1 },
};

/* A socket on the loopback interface with a port that the system chooses. */
static int
bound (int type, struct sockaddr_in6 *addr)
{
    socklen_t len = sizeof (*addr);
    int fd;

    *addr = loopback;
    fd = socket (AF_INET6, type, 0);
    assert (fd >= 0 && !bind (fd, (struct sockaddr *)addr, len));
    assert (!getsockname (fd, (struct sockaddr *)addr, &len));

    return fd;
}

/* Whether another socket that offers to share its port can take this one. */
static int
can_share (int port)
{
    struct sockaddr_in6 addr = loopback;
    int one = 1;
    int res;
    int fd;

    addr.sin6_port = port;
    fd = socket (AF_INET6, SOCK_DGRAM, 0);
    assert (!setsockopt (fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof (one)));
    assert (!setsockopt (fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof (one)));
    res = bind (fd, (struct sockaddr *)&addr, sizeof (addr));
    assert (!res || errno == EADDRINUSE);
    close (fd);

    return !res;
}

static int
option (int fd, int name)
{
    socklen_t len = sizeof (int);
    int value;

    assert (!getsockopt (fd, SOL_SOCKET, name, &value, &len));

    return !!value;
}

static int
yielder (HevTaskYieldType type, void *data)
{
    hev_task_yield (type);

    return 0;
}

static void
run_session (void *data)
{
    hev_socks5_session_run (data);
    hev_object_unref (HEV_OBJECT (data));
}

/* The control connection of a new association and the port in the reply. */
static int
associate (HevSocks5Session **session, int client, int *port)
{
    unsigned char data[13] = { 5, 1, 0, 5, 3, 0, 1 };
    struct sockaddr_in6 addr;
    HevTask *task = hev_task_new (65536);
    int listener, control, fd;

    listener = bound (SOCK_STREAM, &addr);
    control = socket (AF_INET6, SOCK_STREAM, 0);
    assert (!listen (listener, 1));
    assert (!connect (control, (struct sockaddr *)&addr, sizeof (addr)));
    fd = accept (listener, NULL, NULL);
    assert (fd >= 0 && !fcntl (fd, F_SETFL, O_NONBLOCK));
    assert (!fcntl (control, F_SETFL, O_NONBLOCK));
    close (listener);
    assert (!hev_task_add_fd (hev_task_self (), control, POLLIN));

    /* Greeting and UDP ASSOCIATE, a client without a port is not known yet. */
    memcpy (data + 11, &client, 2);
    assert (send (control, data, 13, 0) == 13);
    *session = hev_socks5_session_new (fd);
    assert (*session && task);
    hev_task_run (task, run_session, *session);
    assert (hev_task_io_socket_recv (control, data, 12, MSG_WAITALL, yielder,
                                     NULL) == 12);
    assert (!memcmp (data, (unsigned char[]){ 5, 0, 5, 0, 0, 1 }, 6));
    *port = 0;
    memcpy (port, data + 10, 2);

    return control;
}

static void
run (void *data)
{
    int *configured = data;
    HevSocks5Session *session;
    int controls[COUNT], ports[COUNT];
    struct sockaddr_in6 addr;
    int client = bound (SOCK_DGRAM, &addr);
    int i;

    for (i = 0; i < COUNT; i++) {
        controls[i] = associate (&session, i ? 0 : addr.sin6_port, &ports[i]);
        printf ("udp-port %d: client %s, relay port %d, SO_REUSEADDR %d, "
                "SO_REUSEPORT %d\n",
                *configured, i ? "unknown" : "known", ntohs (ports[i]),
                option (session->base.fds[1], SO_REUSEADDR),
                option (session->base.fds[1], SO_REUSEPORT));
        fflush (stdout);
        assert (option (session->base.fds[1], SO_REUSEADDR) == !!*configured);
        assert (option (session->base.fds[1], SO_REUSEPORT) == !!*configured);
        assert (can_share (ports[i]) == !!*configured);
        assert (!*configured || ports[i] == htons (*configured));
    }

    for (i = 0; i < COUNT; i++) {
        hev_task_del_fd (hev_task_self (), controls[i]);
        close (controls[i]);
    }
    close (client);
}

int
main (void)
{
    struct sockaddr_in6 addr;
    int ports[2] = { 0 };
    int i;

    signal (SIGPIPE, SIG_IGN);
    close (bound (SOCK_DGRAM, &addr));
    ports[1] = ntohs (addr.sin6_port);

    for (i = 0; i < 2; i++) {
        char config[128];
        HevTask *task;
        int len;

        len = snprintf (config, sizeof (config),
                        "main: {workers: 1, port: 1, listen-address: '::', "
                        "udp-port: %d}\n",
                        ports[i]);
        assert (!hev_config_init_from_str ((unsigned char *)config, len));
        assert (!hev_task_system_init ());
        task = hev_task_new (65536);
        assert (task);
        hev_task_run (task, run, &ports[i]);
        hev_task_system_run ();
        hev_task_system_fini ();
    }
    puts ("PASS: a configured port is shared, a port of the system is not");

    return 0;
}
