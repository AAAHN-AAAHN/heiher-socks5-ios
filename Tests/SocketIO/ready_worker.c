/* The real worker of the server, which also tells when all workers accept
 * clients. Upstream can lose a stop that comes earlier. */
#include <stdatomic.h>
#include <unistd.h>
#include <hev-task.h>

static atomic_int started_tasks;

static int
fixture_add_fd (HevTask *task, int fd, unsigned int events)
{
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
    while (atomic_load (&started_tasks) < 2 * count)
        usleep (100);
    atomic_store (&started_tasks, 0);
}
