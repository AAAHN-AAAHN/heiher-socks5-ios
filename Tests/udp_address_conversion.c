/*
 * The destination of a request as a socket address: names, numeric names and
 * plain addresses keep their family and port, resolved names also their IPv6
 * scope. Only DNS is scripted.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <netdb.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <arpa/inet.h>
#include <netinet/in.h>

static const struct
{
    const char *name;
    const char *address;
    int family;
    int dns;
    int scope;
} names[] = {
    { "local.test", "fe80::3", AF_INET6, 1, 5 },
    { "v6.test", "2001:db8::5", AF_INET6, 1, 0 },
    { "v4.test", "198.51.100.9", AF_INET, 1, 0 },
    { "::1", "::1", AF_INET6, 0, 0 },
    { "127.0.0.1", "127.0.0.1", AF_INET, 0, 0 },
    { "::ffff:192.0.2.9", "::ffff:192.0.2.9", AF_INET6, 0, 0 },
    { "fe80::1%1", "fe80::1", AF_INET6, 1, 1 },
    { "fe80::2%7", "fe80::2", AF_INET6, 1, 7 },
};

static size_t current;
static int lookups;

static int
test_getaddrinfo (const char *node, const char *service,
                  const struct addrinfo *hints, struct addrinfo **result)
{
    static struct sockaddr_in6 in6;
    static struct sockaddr_in in;
    static struct addrinfo info;

    assert (names[current].dns && !strcmp (node, names[current].name));
    assert (!hints->ai_family || hints->ai_family == names[current].family);
    memset (&info, 0, sizeof (info));
    info.ai_family = names[current].family;
    if (info.ai_family == AF_INET) {
        in.sin_family = AF_INET;
        assert (inet_pton (AF_INET, names[current].address, &in.sin_addr) == 1);
        info.ai_addr = (struct sockaddr *)&in;
        info.ai_addrlen = sizeof (in);
    } else {
        in6.sin6_family = AF_INET6;
        in6.sin6_scope_id = names[current].scope;
        assert (inet_pton (AF_INET6, names[current].address, &in6.sin6_addr) ==
                1);
        info.ai_addr = (struct sockaddr *)&in6;
        info.ai_addrlen = sizeof (in6);
    }
    *result = &info;
    lookups++;

    return 0;
}

static void
test_freeaddrinfo (struct addrinfo *info)
{
    lookups--;
}

#define hev_task_dns_getaddrinfo test_getaddrinfo
#define freeaddrinfo test_freeaddrinfo
#include "hev-socks5-misc.c"

static void
convert (const unsigned char *wire, int family, const char *address, int scope)
{
    struct sockaddr_in6 addr = { 0 };
    struct in6_addr wanted = { 0 };
    int configured;

    for (configured = 0; configured < 2; configured++) {
        int result = configured ? family : AF_UNSPEC;
        char text[INET6_ADDRSTRLEN];

        memset (&addr, 0, sizeof (addr));
        assert (!hev_socks5_addr_into_sockaddr6 ((void *)wire, &addr, &result));
        inet_ntop (AF_INET6, &addr.sin6_addr, text, sizeof (text));
        printf ("%s, scope %d: family %d, port %d, address %s, scope %u\n",
                address, scope, result, ntohs (addr.sin6_port), text,
                (unsigned int)addr.sin6_scope_id);
        fflush (stdout);
        assert (addr.sin6_family == AF_INET6 && result == family);
        assert (addr.sin6_port == htons (5300) && addr.sin6_scope_id == scope);
        if (family == AF_INET) {
            wanted.s6_addr[10] = wanted.s6_addr[11] = 0xff;
            assert (inet_pton (AF_INET, address, &wanted.s6_addr[12]) == 1);
        } else {
            assert (inet_pton (AF_INET6, address, &wanted) == 1);
        }
        assert (!memcmp (&addr.sin6_addr, &wanted, sizeof (wanted)));
        assert (!lookups);
    }
}

int
main (void)
{
    static const unsigned char port[] = { 5300 >> 8, 5300 & 255 };
    unsigned char wire[64];

    for (current = 0; current < sizeof (names) / sizeof (names[0]); current++) {
        const char *address = names[current].address;
        size_t len = strlen (names[current].name);
        int scope = names[current].scope;
        struct in6_addr zone;

        wire[0] = HEV_SOCKS5_ADDR_TYPE_NAME;
        wire[1] = len;
        memcpy (wire + 2, names[current].name, len);
        memcpy (wire + 2 + len, port, 2);
        /* Darwin takes a numeric name with its zone, nothing is resolved. */
        if (inet_pton (AF_INET6, names[current].name, &zone) == 1) {
            address = names[current].name;
            scope = 0;
        }
        convert (wire, names[current].family, address, scope);
    }

    wire[0] = HEV_SOCKS5_ADDR_TYPE_IPV4;
    inet_pton (AF_INET, "198.51.100.9", wire + 1);
    memcpy (wire + 5, port, 2);
    convert (wire, AF_INET, "198.51.100.9", 0);
    wire[0] = HEV_SOCKS5_ADDR_TYPE_IPV6;
    inet_pton (AF_INET6, "2001:db8::5", wire + 1);
    memcpy (wire + 17, port, 2);
    convert (wire, AF_INET6, "2001:db8::5", 0);
    puts ("PASS: names, numeric names and addresses with family, port, scope");

    return 0;
}
