/* The socket functions of the task system with scripted system calls: the
 * observer of a task gets every transferred byte once, whatever follows. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-system.h>

static int script[4], position;

static ssize_t
next_result (int fd)
{
    int result = script[position++];

    assert (fd == 99 && position <= 4);
    if (result >= 0)
        return result;
    errno = -result;
    return -1;
}

/* A batch is one empty datagram and then ones of seven bytes. */
static int __attribute__ ((unused))
next_batch (int fd, struct mmsghdr *msgv)
{
    int count = next_result (fd);

    for (int i = 0; i < count; i++)
        msgv[i].msg_len = i ? 7 : 0;
    return count;
}

#define recv(fd, buf, len, flags) next_result (fd)
#define send(fd, buf, len, flags) next_result (fd)
#define recvfrom(fd, buf, len, flags, addr, addr_len) next_result (fd)
#define sendto(fd, buf, len, flags, addr, addr_len) next_result (fd)
#define recvmsg(fd, msg, flags) next_result (fd)
#define sendmsg(fd, msg, flags) next_result (fd)
#define recvmmsg(fd, msgv, n, flags, timeout) next_batch (fd, msgv)
#define sendmmsg(fd, msgv, n, flags) next_batch (fd, msgv)
#ifdef FORCE_FALLBACK
#undef MSG_WAITFORONE
#endif
#include "lib/io/socket/hev-task-io-socket.c"
#undef recv
#undef send
#undef recvfrom
#undef sendto
#undef recvmsg
#undef sendmsg
#undef recvmmsg
#undef sendmmsg

enum
{
    RECV,
    SEND,
    RECVFROM,
    SENDTO,
    RECVMSG,
    SENDMSG,
    RECVMMSG,
    SENDMMSG,
};

static struct sockaddr address = { .sa_family = AF_INET };
static int cancel, waits, calls, cases, tasks_done;
static size_t observed;

static int
yielder (HevTaskYieldType type, void *data)
{
    assert (type == HEV_TASK_WAITIO && data == script);
    waits++;
    return cancel;
}

static void
observer (int fd, const struct sockaddr *addr, socklen_t addr_len, size_t bytes,
          int writing, void *data)
{
    int function = *(int *)data;

    assert (fd == 99 && bytes && !!writing == function % 2);
    if (function < RECVFROM)
        assert (!addr && !addr_len);
    else
        assert (addr == &address && addr_len == sizeof (address));
    observed += bytes;
    calls++;
}

static int
transfer (int function, int flags)
{
    socklen_t addr_len = sizeof (address);
    struct iovec iov[4];
    struct mmsghdr msgv[4];
    char buf[40];

    for (int i = 0; i < 4; i++) {
        iov[i] = (struct iovec){ buf + 10 * i, 10 };
        msgv[i] = (struct mmsghdr){ .msg_hdr = { .msg_name = &address,
                                                 .msg_namelen = addr_len,
                                                 .msg_iov = &iov[i],
                                                 .msg_iovlen = 1 },
                                    .msg_len = 999 };
    }
    switch (function) {
    case RECV:
        return hev_task_io_socket_recv (99, buf, 10, flags, yielder, script);
    case SEND:
        return hev_task_io_socket_send (99, buf, 10, flags, yielder, script);
    case RECVFROM:
        return hev_task_io_socket_recvfrom (99, buf, 10, flags, &address,
                                            &addr_len, yielder, script);
    case SENDTO:
        return hev_task_io_socket_sendto (99, buf, 10, flags, &address,
                                          addr_len, yielder, script);
    case RECVMSG:
        return hev_task_io_socket_recvmsg (99, &msgv[0].msg_hdr, flags, yielder,
                                           script);
    case SENDMSG:
        return hev_task_io_socket_sendmsg (99, &msgv[0].msg_hdr, flags, yielder,
                                           script);
    case RECVMMSG:
        return hev_task_io_socket_recvmmsg (99, msgv, 4, flags, yielder,
                                            script);
    default:
        return hev_task_io_socket_sendmmsg (99, msgv, 4, flags, yielder,
                                            script);
    }
}

static void
check (int function, int flags, const int results[4], int stop, int result,
       size_t bytes, int transfers)
{
    memcpy (script, results, sizeof (script));
    position = waits = calls = 0;
    observed = 0;
    cancel = stop;
    errno = 0;
    assert (transfer (function, flags) == result);
    assert (observed == bytes && calls == transfers);
    cases++;
}

static void
count_own (int fd, const struct sockaddr *addr, socklen_t addr_len,
           size_t bytes, int writing, void *data)
{
    assert (!addr && !addr_len);
    *(size_t *)data += bytes;
}

static void
run_cases (void *data)
{
    const int again = -EAGAIN, failed = -EIO;
    size_t own = 0;
    char buf[10];
    int function;

    hev_task_io_set_observer (observer, &function);
    for (function = RECV; function <= SENDMMSG; function++) {
        const int peek = function % 2 ? 0 : MSG_PEEK;
        const int batch = function >= RECVMMSG;

        /* Nothing was transferred. */
        check (function, 0, (int[4]){ failed }, 0, -1, 0, 0);
        assert (errno == EIO);
        check (function, MSG_DONTWAIT, (int[4]){ again }, 0, -1, 0, 0);
        assert (errno == EAGAIN && !waits);
        check (function, 0, (int[4]){ again }, 1, -2, 0, 0);
        assert (waits == 1);
        if (!batch) {
            check (function, 0, (int[4]){ 0 }, 0, 0, 0, 0);
            check (function, 0, (int[4]){ again, 6 }, 0, 6, 6, 1);
            check (function, MSG_WAITALL, (int[4]){ 4, again, 6 }, 0, 10, 10,
                   2);
            /* What was transferred before a failure, end or cancellation. */
            check (function, MSG_WAITALL, (int[4]){ 4, 3, failed }, 0, 7, 7, 2);
            check (function, MSG_WAITALL, (int[4]){ 4, 0 }, 0, 4, 4, 1);
            check (function, MSG_WAITALL, (int[4]){ 4, again }, 1, 4, 4, 1);
            if (peek)
                check (function, peek, (int[4]){ 3 }, 0, 3, 0, 0);
            continue;
        }
#ifdef MSG_WAITFORONE
        check (function, 0, (int[4]){ 3 }, 0, 3, 14, 2);
        check (function, MSG_WAITALL, (int[4]){ 2, 2 }, 0, 4, 14, 2);
        check (function, MSG_WAITALL, (int[4]){ 2, failed }, 0, 2, 7, 1);
        check (function, MSG_WAITALL, (int[4]){ 2, again }, 1, 2, 7, 1);
        if (peek)
            check (function, peek, (int[4]){ 3 }, 0, 3, 0, 0);
#else
        check (function, 0, (int[4]){ 7 }, 0, 1, 7, 1);
        check (function, MSG_WAITALL, (int[4]){ 0, 7, 5, 9 }, 0, 4, 21, 3);
        check (function, MSG_WAITALL, (int[4]){ 0, 7, failed }, 0, 2, 7, 1);
        check (function, MSG_WAITALL, (int[4]){ 0, 7, again }, 1, 2, 7, 1);
        if (peek)
            check (function, peek, (int[4]){ 7 }, 0, 1, 0, 0);
#endif
    }
    /* A caller that does not ask for the sender. */
    hev_task_io_set_observer (count_own, &own);
    script[position = 0] = 5;
    assert (hev_task_io_socket_recvfrom (99, buf, 10, 0, NULL, NULL, yielder,
                                         script) == 5 &&
            own == 5);
    hev_task_io_set_observer (NULL, NULL);
    check (RECV, 0, (int[4]){ 6 }, 0, 6, 0, 0);
    tasks_done++;
}

/* Tasks take turns, each has its own observer. */
static void
run_interleaved (void *data)
{
    int number = (int)(size_t)data;
    size_t own = 0;

    if (number)
        hev_task_io_set_observer (count_own, &own);
    for (int i = 0; i < 10; i++) {
        position = 0;
        script[0] = number + 1;
        assert (transfer (RECV, 0) == number + 1);
        hev_task_yield (HEV_TASK_YIELD);
    }
    assert (own == (number ? 10 * (size_t)(number + 1) : 0));
    tasks_done++;
}

int
main (void)
{
    static const int one[4] = { 6 };

    /* Threads without a task system may send with a yielder that never waits. */
    check (SEND, 0, one, 0, 6, 0, 0);

    assert (hev_task_system_init () == 0);
    hev_task_run (hev_task_new (-1), run_cases, NULL);
    hev_task_system_run ();
    for (size_t i = 0; i < 3; i++)
        hev_task_run (hev_task_new (-1), run_interleaved, (void *)i);
    hev_task_system_run ();
    hev_task_system_fini ();
    assert (tasks_done == 4);
    printf ("PASS socket observer: %d cases, %s\n", cases,
#ifdef MSG_WAITFORONE
            "native batches"
#else
            "one message per call"
#endif
    );
    return 0;
}
