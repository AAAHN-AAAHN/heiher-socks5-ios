/* What starts, failed starts and stops of the real server do to the statistics
 * and to a writer that lives longer than any server run. */
#include <assert.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "expect.h"
#include "hev-main.h"
#include "hev-worker-meter.h"

static int meters_left = -1, meters_held;

static HevWorkerMeter *
fixture_meter_new (void)
{
    HevWorkerMeter *meter = meters_left-- ? hev_worker_meter_new () : NULL;

    meters_held += !!meter;
    return meter;
}

static void
fixture_meter_release (HevWorkerMeter *self)
{
    meters_held--;
    hev_worker_meter_release (self);
}

/* The proxy calls the replacement of hev_socks5_worker_start below. */
#define hev_worker_meter_new fixture_meter_new
#define hev_worker_meter_release fixture_meter_release
#define hev_socks5_worker_start start_worker
#include "ready_worker.c"
#undef hev_socks5_worker_start
#undef hev_worker_meter_release
#undef hev_worker_meter_new

static void *writer;
static uint32_t generation;
static atomic_int workers_started;

static void
record (const char *text, size_t received, size_t sent)
{
    struct sockaddr_in address = { .sin_family = AF_INET };

    assert (inet_pton (AF_INET, text, &address.sin_addr) == 1);
    hev_socks5_server_io_writer_record (writer, &address, sizeof (address),
                                        received, sent);
}

static void
check (uint64_t received, uint64_t sent, const char *address)
{
    HevSocks5EndpointStats rows[4];
    uint64_t total[2];
    ptrdiff_t count = hev_socks5_server_endpoint_try_rows (rows, 4);

    expect (hev_socks5_server_endpoint_generation (), generation);
    expect (hev_socks5_server_endpoint_try_stats (&total[0], &total[1]), 0);
    expect (total[0], received);
    expect (total[1], sent);
    expect (count, address ? 2 : 1);
    for (int i = 0; i < count; i++) {
        int known = rows[i].id != 0;

        expect (rows[i].received, known ? received : 0);
        expect (rows[i].sent, known ? sent : 0);
        expect_text (rows[i].address, known ? address : "Unattributed");
        expect (rows[i].order > 0, known);
    }
}

/* The statistics are new before the first worker can transfer a byte. */
void
hev_socks5_worker_start (HevSocks5Worker *self)
{
    if (!atomic_fetch_add (&workers_started, 1))
        generation++;
    check (0, 0, NULL);
    start_worker (self);
}

static int
serve (int workers, unsigned port)
{
    unsigned char config[256];
    int length = snprintf ((char *)config, sizeof (config),
                           "main:\n  workers: %d\n  port: %u\n"
                           "  listen-address: '127.0.0.1'\n",
                           workers, port);
    int result = hev_socks5_server_main_from_str (config, length);

    /* A run gives all its counters back, otherwise each run needs new ones. */
    expect (meters_held, 0);
    return result;
}

static void *
serve_thread (void *workers)
{
    expect (serve (*(int *)workers, 0), 0);
    return NULL;
}

/* The next run frees these addresses, which takes longer than a worker sleeps
 * between two looks at the state of the start. */
static void
leave_addresses (void)
{
    void *other = hev_socks5_server_io_writer_new ();

    for (uint32_t i = 1; i <= 100000; i++) {
        struct sockaddr_in address = { .sin_family = AF_INET,
                                       .sin_addr.s_addr = htonl (i) };

        hev_socks5_server_io_writer_record (other, &address, sizeof (address),
                                            0, 0);
    }
    hev_socks5_server_io_writer_free (other);
}

static void
run (int workers)
{
    pthread_t thread;

    leave_addresses ();
    atomic_store (&workers_started, 0);
    assert (!pthread_create (&thread, NULL, serve_thread, &workers));
    wait_for_workers (workers);
    expect (atomic_load (&workers_started), workers);
    check (0, 0, NULL);
    record ("192.0.2.11", 17, 19);
    check (17, 19, "192.0.2.11");
    hev_socks5_server_quit ();
    assert (!pthread_join (thread, NULL));
    check (17, 19, "192.0.2.11");
}

int
main (void)
{
    struct sockaddr_in address = { .sin_family = AF_INET,
                                   .sin_addr.s_addr = htonl (INADDR_LOOPBACK) };
    socklen_t length = sizeof (address);
    int occupied = socket (AF_INET, SOCK_STREAM, 0);

    alarm (60);
    expect (bind (occupied, (struct sockaddr *)&address, length), 0);
    expect (listen (occupied, 1), 0);
    expect (getsockname (occupied, (struct sockaddr *)&address, &length), 0);

    writer = hev_socks5_server_io_writer_new ();
    generation = hev_socks5_server_endpoint_generation ();
    check (0, 0, NULL);
    record ("192.0.2.10", 17, 19);
    check (17, 19, "192.0.2.10");

    for (int round = 0; round < 3; round++) {
        const char *last = round ? "192.0.2.11" : "192.0.2.10";

        /* The port is in use, a counter cannot be allocated, or the stop came
         * first: the statistics of the last run stay. */
        expect (serve (4, ntohs (address.sin_port)) < 0, 1);
        check (17, 19, last);
        for (int failing = 0; failing < 4; failing++) {
            meters_left = failing;
            expect (serve (4, 0) < 0, 1);
            meters_left = -1;
            check (17, 19, last);
        }
        hev_socks5_server_quit ();
        expect (serve (1, 0), 0);
        check (17, 19, last);

        run (round % 2 ? 1 : 4);
    }
    hev_socks5_server_io_writer_free (writer);
    check (17, 19, "192.0.2.11");
    close (occupied);
    puts ("PASS session lifecycle");
    return 0;
}
