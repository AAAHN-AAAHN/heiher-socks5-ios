/*
 * hev_netaddr_resolve(): every resolver error is an error, whatever its sign,
 * and leaves the address alone. Darwin has positive values, Linux negative ones.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <netdb.h>
#include <stdio.h>
#include <string.h>
#include <netinet/in.h>

static int error;

static int
test_getaddrinfo (const char *node, const char *service,
                  const struct addrinfo *hints, struct addrinfo **result)
{
    return error ? error : getaddrinfo (node, service, hints, result);
}

#define hev_task_dns_getaddrinfo test_getaddrinfo
#include "hev-misc.c"

int
main (void)
{
    static const char *hosts[][2] = {
        { "127.0.0.1", "::ffff:127.0.0.1" },
        { "192.0.2.123", "::ffff:192.0.2.123" },
        { "::1", "::1" },
        { "2001:db8::1234", "2001:db8::1234" },
    };
    struct sockaddr_in6 addr, same;
    size_t i;

    memset (&addr, 0xa5, sizeof (addr));
    same = addr;
    for (error = -15; error <= 15; error++) {
        if (!error)
            continue;
        assert (hev_netaddr_resolve (&addr, "127.0.0.1", "61234") == -1);
        assert (!memcmp (&addr, &same, sizeof (addr)));
    }

    error = 0;
    for (i = 0; i < sizeof (hosts) / sizeof (hosts[0]); i++) {
        struct in6_addr wanted;

        assert (inet_pton (AF_INET6, hosts[i][1], &wanted) == 1);
        assert (!hev_netaddr_resolve (&addr, hosts[i][0], "61234"));
        assert (addr.sin6_family == AF_INET6);
        assert (addr.sin6_port == htons (61234));
        assert (!memcmp (&addr.sin6_addr, &wanted, sizeof (wanted)));
    }
    puts ("PASS: 30 resolver errors and 4 addresses");

    return 0;
}
