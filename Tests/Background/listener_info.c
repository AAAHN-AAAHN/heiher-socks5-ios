#include "hev-main.h"
#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>

/* The reported listener is the real one and is known exactly as long as the
 * workers run. */

static char configuration[512];
static atomic_int server_result, observing, starting;

#ifdef __linux__
/* Linked with --wrap for both functions. A run starts one task before its
 * worker, and a stop can run in a signal handler, which must not lock. */
static __thread int stopping;
int __real_pthread_mutex_lock (pthread_mutex_t *mutex);
int __wrap_pthread_mutex_lock (pthread_mutex_t *mutex);

int
__wrap_pthread_mutex_lock (pthread_mutex_t *mutex)
{
    assert (!stopping);
    return __real_pthread_mutex_lock (mutex);
}

struct HevTask;
void __real_hev_task_run (struct HevTask *task, void (*entry) (void *),
                          void *data);
void __wrap_hev_task_run (struct HevTask *task, void (*entry) (void *),
                          void *data);

void
__wrap_hev_task_run (struct HevTask *task, void (*entry) (void *), void *data)
{
    HevSocks5ListenerInfo info;

    if (atomic_exchange (&starting, 0))
        assert (!hev_socks5_server_listener_info (&info));
    __real_hev_task_run (task, entry, data);
}

static void
stop_server (void)
{
    stopping = 1;
    hev_socks5_server_quit ();
    stopping = 0;
}
#else
#define stop_server hev_socks5_server_quit
#endif

static void *
run_server (void *unused)
{
    (void)unused;
    atomic_store (&server_result, hev_socks5_server_main_from_str (
                                      (const unsigned char *)configuration,
                                      (unsigned int)strlen (configuration)));
    return NULL;
}

static void *
observe (void *unused)
{
    (void)unused;
    while (atomic_load (&observing)) {
        HevSocks5ListenerInfo info;
        if (hev_socks5_server_listener_info (&info)) {
            assert (info.port && info.address[0]);
            assert (memchr (info.address, 0, sizeof (info.address)));
            assert (info.ipv6_only == 0 || info.ipv6_only == 1);
        } else {
            assert (!info.port && !info.address[0] && !info.ipv6_only);
        }
    }
    return NULL;
}

static void
connect_and_check_auth (const HevSocks5ListenerInfo *info)
{
    struct sockaddr_in6 address = { 0 };
    struct timeval timeout = { 5, 0 };
    unsigned char request[] = { 5, 1, 2 }, reply[2];
    const char *host = info->address;
    int fd;

    if (!strcmp (host, "::"))
        host = "::1";
    else if (!strcmp (host, "::ffff:0.0.0.0"))
        host = "::ffff:127.0.0.1";
    address.sin6_family = AF_INET6;
    address.sin6_port = htons (info->port);
    assert (inet_pton (AF_INET6, host, &address.sin6_addr) == 1);
    fd = socket (AF_INET6, SOCK_STREAM, 0);
    assert (fd >= 0);
    assert (
        !setsockopt (fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof (timeout)));
    assert (!connect (fd, (struct sockaddr *)&address, sizeof (address)));
    assert (write (fd, request, sizeof (request)) == (ssize_t)sizeof (request));
    assert (recv (fd, reply, sizeof (reply), MSG_WAITALL) ==
            (ssize_t)sizeof (reply));
    assert (reply[0] == 5 && reply[1] == 2);
    close (fd);
}

static void
check_run (const char *host, const char *expected, int workers, int ipv6_only)
{
    pthread_t server;
    HevSocks5ListenerInfo info;
    int ready = 0;

    assert (!hev_socks5_server_listener_info (&info));
    snprintf (configuration, sizeof (configuration),
              "main:\n  workers: %d\n  port: 0\n  udp-port: 0\n"
              "  listen-address: '%s'\n  listen-ipv6-only: %s\n"
              "auth:\n  username: echo\n  password: client\n",
              workers, host, ipv6_only ? "true" : "false");
    atomic_store (&server_result, -999);
    atomic_store (&starting, workers == 1);
    assert (!pthread_create (&server, NULL, run_server, NULL));
    for (int i = 0; i < 5000 && !ready; ++i) {
        ready = hev_socks5_server_listener_info (&info);
        if (atomic_load (&server_result) != -999)
            break;
        usleep (1000);
    }
    if (!ready || strcmp (info.address, expected))
        fprintf (stderr, "listener %s, %d workers: ready %d, address %s\n",
                 host, workers, ready, info.address);
    assert (ready && !strcmp (info.address, expected));
    assert (info.ipv6_only == ipv6_only);
    connect_and_check_auth (&info);
    /* The original engine can miss a stop before every worker has waited. */
    usleep (200000);
    stop_server ();
    assert (!hev_socks5_server_listener_info (&info));
    assert (!pthread_join (server, NULL));
    assert (atomic_load (&server_result) == 0);
    assert (!hev_socks5_server_listener_info (&info));
}

static void
check_cancelled_start (void)
{
    HevSocks5ListenerInfo info;

    snprintf (configuration, sizeof (configuration),
              "main:\n  workers: 1\n  port: 0\n  listen-address: '::1'\n");
    for (int i = 0; i < 20; ++i) {
        stop_server ();
        assert (hev_socks5_server_main_from_str (
                    (const unsigned char *)configuration,
                    strlen (configuration)) == 0);
        assert (!hev_socks5_server_listener_info (&info));
    }
}

int
main (void)
{
    pthread_t reader;

    alarm (60);
    atomic_store (&observing, 1);
    assert (!pthread_create (&reader, NULL, observe, NULL));
    check_cancelled_start ();
    for (int i = 0; i < 3; ++i) {
        check_run ("127.0.0.1", "::ffff:127.0.0.1", 1, 0);
        check_run ("0.0.0.0", "::ffff:0.0.0.0", 2, 0);
        check_run ("::1", "::1", 1, 1);
        check_run ("::", "::", 2, 0);
    }
    atomic_store (&observing, 0);
    assert (!pthread_join (reader, NULL));
    puts ("PASS: real listeners, their time, concurrent reads and restarts");
    return 0;
}
