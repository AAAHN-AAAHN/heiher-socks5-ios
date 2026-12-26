/* The real worker of the server, which also tells when all workers accept
 * clients, and on which ports. Upstream can lose a stop that comes earlier. */
#include <arpa/inet.h>
#include <assert.h>
#include <stdatomic.h>
#include <unistd.h>
#include <hev-task.h>

static atomic_int started_tasks, listeners;
/* Each worker has its own port if the server is told to use port 0. */
int worker_ports[64];

static int
fixture_add_fd (HevTask *task, int fd, unsigned int events)
{
    struct sockaddr_in6 address = { 0 };
    socklen_t length = sizeof (address);

    getsockname (fd, (struct sockaddr *)&address, &length);
    if (address.sin6_family == AF_INET6) {
        unsigned int index = atomic_fetch_add (&listeners, 1);

        assert (index < sizeof (worker_ports) / sizeof (*worker_ports));
        worker_ports[index] = ntohs (address.sin6_port);
    }
    atomic_fetch_add (&started_tasks, 1);
    return hev_task_add_fd (task, fd, events);
}

#define hev_task_add_fd fixture_add_fd
#include "hev-socks5-worker.c"
#undef hev_task_add_fd

/* A worker has two tasks, each registers one descriptor before it waits. */
void
wait_for_workers (int count)
{
    assert (count > 0 &&
            (unsigned int)count <= sizeof (worker_ports) / sizeof (*worker_ports));
    while (atomic_load (&started_tasks) < 2 * count)
        usleep (100);
    atomic_store (&started_tasks, 0);
    atomic_store (&listeners, 0);
}
