#include "hev-main.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

/* Runs the server of the app on "start" and ends it on "stop". */

static pthread_t worker;
static atomic_int result;
static int running;

static void *
serve (void *configuration)
{
    atomic_store (&result, hev_socks5_server_main_from_file (configuration));
    return NULL;
}

static void
start (char *configuration)
{
    HevSocks5ListenerInfo info;
    int ready = 0;

    assert (!running);
    atomic_store (&result, -999);
    assert (!pthread_create (&worker, NULL, serve, configuration));
    running = 1;
    for (int i = 0; i < 5000 && !ready; ++i) {
        ready = hev_socks5_server_listener_info (&info);
        if (atomic_load (&result) != -999)
            break;
        usleep (1000);
    }
    assert (ready && info.port);
    printf ("{\"address\": \"%s\", \"port\": %u}\n", info.address, info.port);
    fflush (stdout);
}

static void
stop (void)
{
    HevSocks5ListenerInfo info;

    if (running) {
        hev_socks5_server_quit ();
        assert (!pthread_join (worker, NULL));
        running = 0;
        assert (!atomic_load (&result));
    }
    assert (!hev_socks5_server_listener_info (&info));
    puts ("{}");
    fflush (stdout);
}

int
main (int argc, char **argv)
{
    char command[32];

    assert (argc == 2);
    while (fgets (command, sizeof (command), stdin)) {
        if (!strcmp (command, "start\n"))
            start (argv[1]);
        else
            stop ();
    }
    stop ();
    return 0;
}
