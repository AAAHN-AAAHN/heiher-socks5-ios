/* Runs the server and prints its statistics on request while it works.
 * usage: meter_host CONFIG WORKERS */
#include <assert.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "hev-main.h"

void wait_for_workers (int count);
extern int worker_ports[];

static pthread_t server;

static void *
serve (void *path)
{
    assert (hev_socks5_server_main_from_file (path) == 0);
    return NULL;
}

static void
start (char **argv)
{
    assert (!pthread_create (&server, NULL, serve, argv[1]));
    wait_for_workers (atoi (argv[2]));
}

static void
stop (void)
{
    hev_socks5_server_quit ();
    assert (!pthread_join (server, NULL));
}

/* A reading fails only at the moment in which a counter changes. */
static void
try_again (void)
{
    static int tries;

    assert (++tries < 50000);
    usleep (100);
}

static void
print_total (void)
{
    uint64_t received, sent;

    while (hev_socks5_server_endpoint_try_stats (&received, &sent) < 0)
        try_again ();
    printf ("STATS %" PRIu64 " %" PRIu64 "\n", received, sent);
}

static void
print_rows (void)
{
    static HevSocks5EndpointStats rows[256];
    ptrdiff_t count;

    while ((count = hev_socks5_server_endpoint_try_rows (rows, 256)) < 0)
        try_again ();
    assert (count <= 256);
    printf ("CLIENTS %td\n", count);
    for (int i = 0; i < count; i++)
        printf ("CLIENT %" PRIu64 " %s %" PRIu64 " %" PRIu64 "\n",
                rows[i].order, rows[i].address, rows[i].received, rows[i].sent);
}

int
main (int argc, char **argv)
{
    char command[32];

    assert (argc == 3);
    start (argv);
    puts ("READY");
    fflush (stdout);
    while (fgets (command, sizeof (command), stdin)) {
        if (!strcmp (command, "quit\n"))
            break;
        if (!strcmp (command, "restart\n")) {
            stop ();
            start (argv);
            puts ("READY");
        } else if (!strcmp (command, "generation\n")) {
            printf ("GENERATION %" PRIu32 "\n",
                    hev_socks5_server_endpoint_generation ());
        } else if (!strcmp (command, "clients\n")) {
            print_rows ();
        } else if (!strcmp (command, "ports\n")) {
            for (int i = 0; i < atoi (argv[2]); i++)
                printf ("%d ", worker_ports[i]);
            putchar ('\n');
        } else {
            print_total ();
        }
        fflush (stdout);
    }
    stop ();
    return 0;
}
