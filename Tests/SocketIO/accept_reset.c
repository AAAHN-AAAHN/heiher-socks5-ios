/* Linux only: a client that resets its connection between accept and the start
 * of the session. The OS has forgotten the peer by then but still delivers the
 * bytes, which belong to the address that accept returned. */
#define _GNU_SOURCE
#include <assert.h>
#include <arpa/inet.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "hev-main.h"
#include "hev-socks5-session.h"

static atomic_int resets;

static HevSocks5Session *
fixture_session_new (int fd)
{
    struct sockaddr_storage peer;
    socklen_t length = sizeof (peer);

    for (int i = 0; !getpeername (fd, (struct sockaddr *)&peer, &length); i++) {
        assert (i < 2000);
        usleep (1000);
    }
    atomic_fetch_add (&resets, 1);
    return hev_socks5_session_new (fd);
}

#define hev_socks5_session_new fixture_session_new
#include "ready_worker.c"
#undef hev_socks5_session_new

static char config[256];

static void *
serve (void *unused)
{
    assert (hev_socks5_server_main_from_str ((unsigned char *)config,
                                             strlen (config)) == 0);
    return NULL;
}

static int
free_port (void)
{
    struct sockaddr_in6 addr = { .sin6_family = AF_INET6 };
    socklen_t length = sizeof (addr);
    int fd = socket (AF_INET6, SOCK_STREAM, 0);

    assert (fd >= 0 && !bind (fd, (struct sockaddr *)&addr, length));
    assert (!getsockname (fd, (struct sockaddr *)&addr, &length));
    close (fd);
    return ntohs (addr.sin6_port);
}

static int
connect_client (const char *local, const char *server, int port)
{
    struct sockaddr_in6 addr = { .sin6_family = AF_INET6 };
    int fd = socket (AF_INET6, SOCK_STREAM, 0);
    int zero = 0;

    assert (fd >= 0);
    assert (!setsockopt (fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof (zero)));
    assert (inet_pton (AF_INET6, local, &addr.sin6_addr) == 1);
    assert (!bind (fd, (struct sockaddr *)&addr, sizeof (addr)));
    assert (inet_pton (AF_INET6, server, &addr.sin6_addr) == 1);
    addr.sin6_port = htons (port);
    assert (!connect (fd, (struct sockaddr *)&addr, sizeof (addr)));
    return fd;
}

static uint64_t
sent_total (void)
{
    uint64_t received, sent;

    while (hev_socks5_server_endpoint_try_stats (&received, &sent) < 0)
        usleep (100);
    return sent;
}

int
main (int argc, char **argv)
{
    int ipv6 = atoi (argv[2]) == 6;
    const char *local = ipv6 ? "::1" : "::ffff:127.0.0.2";
    struct linger linger = { .l_onoff = 1 };
    HevSocks5EndpointStats rows[4];
    int client, port = free_port ();
    pthread_t thread;
    ptrdiff_t count;

    snprintf (config, sizeof (config),
              "main:\n  workers: %s\n  listen-address: '::'\n  port: %d\n"
              "  bind-address-v4: ''\n  bind-address-v6: ''\n",
              argv[1], port);
    alarm (15);
    assert (!pthread_create (&thread, NULL, serve, NULL));
    wait_for_workers (atoi (argv[1]));
    client = connect_client (local, ipv6 ? "::1" : "::ffff:127.0.0.1", port);
    assert (send (client, "\x05\x01\x00", 3, 0) == 3);
    assert (
        !setsockopt (client, SOL_SOCKET, SO_LINGER, &linger, sizeof (linger)));
    close (client);
    while (sent_total () != 3)
        usleep (1000);
    hev_socks5_server_quit ();
    assert (!pthread_join (thread, NULL));

    assert (atomic_load (&resets) == 1 && sent_total () == 3);
    count = hev_socks5_server_endpoint_try_rows (rows, 4);
    assert (count == 2);
    for (int i = 0; i < 2; i++) {
        assert (rows[i].sent == (rows[i].id ? 3 : 0) && !rows[i].received);
        if (rows[i].id)
            assert (!strcmp (rows[i].address, ipv6 ? "::1" : "127.0.0.2"));
    }
    printf ("PASS accept reset: workers %s, IPv%s\n", argv[1], argv[2]);
    return 0;
}
