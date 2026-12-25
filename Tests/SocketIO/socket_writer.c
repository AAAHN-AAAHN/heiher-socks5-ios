/* The writer that other parts of the app use for their own sockets. The counter
 * module is included only to hold its registry closed and to refuse memory. */
#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "hev-main.h"

static int no_memory;

static void *
fixture_calloc (size_t count, size_t size)
{
    if (!no_memory)
        return calloc (count, size);
    errno = ENOMEM;
    return NULL;
}

#define calloc fixture_calloc
#include "hev-worker-meter.c"
#undef calloc

static atomic_int recorded;

static void
record (void *writer, const char *text, uint32_t scope, size_t received,
        size_t sent)
{
    struct sockaddr_in6 in6 = { .sin6_family = AF_INET6,
                                .sin6_scope_id = scope };
    struct sockaddr_in in = { .sin_family = AF_INET };

    errno = EAGAIN;
    if (inet_pton (AF_INET, text, &in.sin_addr) == 1) {
        hev_socks5_server_io_writer_record (writer, &in, sizeof (in), received,
                                            sent);
    } else {
        assert (inet_pton (AF_INET6, text, &in6.sin6_addr) == 1);
        hev_socks5_server_io_writer_record (writer, &in6, sizeof (in6),
                                            received, sent);
    }
    assert (errno == EAGAIN);
}

static void *
record_on_other_thread (void *writer)
{
    record (writer, "192.0.2.9", 0, 21, 29);
    return NULL;
}

static void *
record_much (void *unused)
{
    void *writer = hev_socks5_server_io_writer_new ();

    for (int i = 0; i < 10000; i++)
        record (writer, "192.0.2.9", 0, 1, 2);
    hev_socks5_server_io_writer_free (writer);
    return NULL;
}

static void *
record_new_address (void *writer)
{
    record (writer, "192.0.2.10", 0, 1, 2);
    atomic_store (&recorded, 1);
    return NULL;
}

static void
check (uint64_t received, uint64_t sent)
{
    uint64_t total[2];

    assert (!hev_socks5_server_endpoint_try_stats (&total[0], &total[1]));
    assert (total[0] == received && total[1] == sent);
}

int
main (void)
{
    static const struct
    {
        const char *address;
        uint64_t received, sent;
    } expected[] = { { "Unattributed", 3, 5 },
                     { "192.0.2.9", 83, 94 },
                     { "fe80::9%3", 2, 4 },
                     { "fe80::9%4", 6, 8 } };
    HevSocks5EndpointStats rows[5];
    uint64_t total[2] = { 7, 7 };
    pthread_t threads[2];
    void *writer;

    alarm (30);
    /* No server has run, and the writer changes its thread. */
    writer = hev_socks5_server_io_writer_new ();
    record (writer, "192.0.2.9", 0, 13, 17);
    assert (!pthread_create (threads, NULL, record_on_other_thread, writer));
    assert (!pthread_join (threads[0], NULL));
    hev_socks5_server_io_writer_free (writer);
    check (34, 46);

    writer = hev_socks5_server_io_writer_new ();
    record (writer, "192.0.2.9", 0, 42, 37);
    record (writer, "::ffff:192.0.2.9", 0, 7, 11);
    record (writer, "fe80::9", 3, 2, 4);
    record (writer, "fe80::9", 4, 6, 8);
    record (writer, "192.0.2.9", 0, 0, 0);
    hev_socks5_server_io_writer_record (writer, NULL, 0, 3, 5);
    hev_socks5_server_io_writer_record (NULL, NULL, 0, 100, 100);
    hev_socks5_server_io_writer_free (NULL);
    check (94, 111);
    assert (hev_socks5_server_endpoint_try_rows (NULL, 0) == 4);
    memset (rows, 0xff, sizeof (rows));
    assert (hev_socks5_server_endpoint_try_rows (rows, 2) == 4);
    assert (rows[1].id != UINT64_MAX && rows[2].id == UINT64_MAX);
    assert (hev_socks5_server_endpoint_try_rows (rows, 5) == 4);
    for (int i = 0; i < 4; i++) {
        int row = 0;

        while (strcmp (rows[row].address, expected[i].address))
            assert (++row < 4);
        assert (rows[row].received == expected[i].received);
        assert (rows[row].sent == expected[i].sent);
    }

    for (int i = 0; i < 2; i++)
        assert (!pthread_create (&threads[i], NULL, record_much, NULL));
    for (int i = 0; i < 2; i++)
        assert (!pthread_join (threads[i], NULL));
    check (20094, 40111);

    /* A server that starts closes the registry for a moment and rejects the
     * readings. A known address does not need it, a new one waits and loses
     * nothing. */
    atomic_store (&registry_users, COLLECTING);
    assert (hev_socks5_server_endpoint_try_stats (&total[0], &total[1]) == -1);
    assert (total[0] == 7 && total[1] == 7);
    assert (hev_socks5_server_endpoint_try_rows (rows, 5) == -1);
    record (writer, "192.0.2.9", 0, 1, 1);
    assert (!pthread_create (threads, NULL, record_new_address, writer));
    usleep (20000);
    assert (!atomic_load (&recorded));
    atomic_store (&registry_users, 0);
    assert (!pthread_join (threads[0], NULL));
    check (20096, 40114);

    /* Without memory for an address its bytes are counted all the same. */
    no_memory = 1;
    record (writer, "192.0.2.11", 0, 1, 1);
    no_memory = 0;
    hev_socks5_server_io_writer_free (writer);
    check (20097, 40115);
    puts ("PASS socket writer");
    return 0;
}
