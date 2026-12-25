/*
 * The actual engine and a quit request at each point around a start. Every server
 * must end as requested, close its clients, and leave no descriptor and no port.
 * None may take the signals of a crash away from the process. An address without
 * a result fails its start and nothing else.
 */
#include <assert.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>

#include <hev-task-dns.h>

#include "hev-main.h"
#include "hev-socks5-session.h"

static int classes_ready;
static int unresolved;
static HevSocks5Authenticator *authenticator;

__attribute__ ((unused)) static HevObjectClass *
checked_session_class (void)
{
    HevSocks5ServerClass *klass = (void *)hev_socks5_session_class ();

    assert (!strcmp (klass->base.base.name, "HevSocks5Session"));
    assert (klass->base.base.ref && klass->base.base.destruct &&
            klass->base.base.iface && klass->base.binder && klass->binder &&
            klass->tcp.splicer && klass->udp.get_fd);
    classes_ready = 1;
    return HEV_OBJECT_CLASS (klass);
}

static int
checked_thread_create (pthread_t *thread, const pthread_attr_t *attr,
                       void *(*entry) (void *), void *data)
{
    assert (classes_ready && "A worker thread starts before the class tables");
    return pthread_create (thread, attr, entry, data);
}

static HevSocks5Authenticator *
checked_authenticator_new (void)
{
    authenticator = hev_socks5_authenticator_new ();
    return authenticator;
}

/* Darwin reports an address that cannot be resolved with a positive number. */
static int
checked_getaddrinfo (const char *node, const char *service,
                     const struct addrinfo *hints, struct addrinfo **result)
{
    if (!unresolved)
        return hev_task_dns_getaddrinfo (node, service, hints, result);
    *result = NULL;
    return 8;
}

#define hev_socks5_session_class checked_session_class
#define hev_socks5_authenticator_new checked_authenticator_new
#define pthread_create checked_thread_create
#define hev_socks5_proxy_run actual_proxy_run
#include "hev-socks5-proxy.c"
#undef hev_socks5_proxy_run
#undef pthread_create
#undef hev_socks5_authenticator_new
#undef hev_socks5_session_class

#define hev_task_dns_getaddrinfo checked_getaddrinfo
#include "hev-misc.c"
#undef hev_task_dns_getaddrinfo

static struct sockaddr_in address = { .sin_family = AF_INET };
static int clients[8];
static int quit_before_run;
static struct sigaction segv, bus;
static atomic_int listening;

static void
connect_clients (void)
{
    struct timeval timeout = { .tv_sec = 5 };
    int i;

    for (i = 0; i < 8; i++) {
        clients[i] = socket (AF_INET, SOCK_STREAM, 0);
        assert (clients[i] >= 0);
        setsockopt (clients[i], SOL_SOCKET, SO_RCVTIMEO, &timeout,
                    sizeof (timeout));
        assert (connect (clients[i], (struct sockaddr *)&address,
                         sizeof (address)) == 0);
    }
}

static void
expect_closed_clients (void)
{
    char byte;
    int i;

    for (i = 0; i < 8; i++) {
        ssize_t res = recv (clients[i], &byte, 1, 0);

        assert ((res == 0 || (res < 0 && errno == ECONNRESET)) &&
                "The ended server has left a client connected");
        close (clients[i]);
    }
}

/* The engine calls this after it has started to listen and before a worker runs. */
void
hev_socks5_proxy_run (void)
{
    if (quit_before_run) {
        connect_clients ();
        hev_socks5_server_quit ();
    }
    atomic_store (&listening, 1);
    actual_proxy_run ();
}

static int
run_server (int workers, const char *username, const char *password)
{
    char config[256];
    int len;

    classes_ready = 0;
    len = snprintf (config, sizeof (config),
                    "main:\n  workers: %d\n  listen-address: '127.0.0.1'\n"
                    "  port: %d\nauth:\n  username: '%s'\n  password: '%s'\n",
                    workers, ntohs (address.sin_port), username, password);
    return hev_socks5_server_main_from_str ((unsigned char *)config, len);
}

static void *
server_thread (void *workers)
{
    return (void *)(intptr_t)run_server ((intptr_t)workers, "", "");
}

static int
open_descriptors (void)
{
    int fd, count = 0;

    for (fd = 0; fd < 4096; fd++)
        count += fcntl (fd, F_GETFD) >= 0;
    return count;
}

static void
expect_same_crash_signals (void)
{
    struct sigaction action;

    assert (sigaction (SIGSEGV, NULL, &action) == 0 &&
            action.sa_sigaction == segv.sa_sigaction &&
            "The engine has replaced the handler of SIGSEGV");
    assert (sigaction (SIGBUS, NULL, &action) == 0 &&
            action.sa_sigaction == bus.sa_sigaction &&
            "The engine has replaced the handler of SIGBUS");
}

static void
expect_free_port (void)
{
    int fd = socket (AF_INET, SOCK_STREAM, 0);
    int reuse = 1;

    /* Connections that have ended may remain, but no listener. */
    assert (fd >= 0);
    setsockopt (fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof (reuse));
    assert (bind (fd, (struct sockaddr *)&address, sizeof (address)) == 0);
    close (fd);
}

int
main (int argc, char **argv)
{
    static const struct
    {
        const char *username, *password;
        int unresolved, result;
    } cases[] = { { "", "", 0, 0 },
                  { "", "", 1, -1 },
                  { "user", "secret", 0, 0 },
                  { "user", "", 0, -1 },
                  { "", "secret", 0, -1 } };
    pthread_t thread;
    void *result;
    int workers, before, i;

    assert (argc == 3);
    workers = atoi (argv[1]);
    address.sin_addr.s_addr = htonl (INADDR_LOOPBACK);
    address.sin_port = htons (atoi (argv[2]));
    before = open_descriptors ();
    assert (sigaction (SIGSEGV, NULL, &segv) == 0);
    assert (sigaction (SIGBUS, NULL, &bus) == 0);

    /* Before the start, with and without prepare, and also if the start fails. */
    for (i = 0; i < 10; i++) {
        if (i & 1)
            hev_socks5_server_prepare ();
        hev_socks5_server_quit ();
        unresolved = cases[i / 2].unresolved;
        assert (run_server (workers, cases[i / 2].username,
                            cases[i / 2].password) == cases[i / 2].result);
        expect_free_port ();
        /* Upstream forgets this object if a name or a password is missing. */
        if (!*cases[i / 2].username != !*cases[i / 2].password)
            hev_object_unref (HEV_OBJECT (authenticator));
    }

    /* After the start, but before a worker has waited for its first client. */
    quit_before_run = 1;
    assert (run_server (workers, "", "") == 0);
    quit_before_run = 0;
    expect_closed_clients ();
    assert (open_descriptors () == before && "A server left a descriptor");

    /* After the previous server has returned: prepare drops this request. */
    hev_socks5_server_quit ();
    hev_socks5_server_prepare ();
    atomic_store (&listening, 0);
    assert (pthread_create (&thread, NULL, server_thread,
                            (void *)(intptr_t)workers) == 0);
    while (!atomic_load (&listening))
        usleep (1000);
    connect_clients ();
    for (i = 0; i < 8; i++) {
        char reply[2];

        assert (send (clients[i], "\5\1", 3, 0) == 3);
        assert (recv (clients[i], reply, 2, MSG_WAITALL) == 2 &&
                reply[0] == 5 && reply[1] == 0 &&
                "A dropped request has stopped the next server");
    }
    expect_same_crash_signals ();

    /* While the server runs and its clients are connected. */
    hev_socks5_server_quit ();
    assert (pthread_join (thread, &result) == 0 && !result);
    expect_closed_clients ();
    expect_free_port ();
    assert (open_descriptors () == before && "A server left a descriptor");
    expect_same_crash_signals ();

    return 0;
}
