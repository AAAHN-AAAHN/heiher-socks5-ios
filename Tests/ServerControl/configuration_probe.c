/* Print what the engine reads from a configuration file, one value per line. */
#include <stdio.h>
#include <sys/socket.h>

#include "hev-config.h"

static const char *
text (const char *value)
{
    return value ? value : "";
}

int
main (int argc, char **argv)
{
    int udp_port, udp_ports;

    if (argc != 2 || hev_config_init_from_file (argv[1]) < 0)
        return 1;

    hev_config_get_udp_listen_port_range (&udp_port, &udp_ports);
    printf ("%d\n%s\n%s\n%s\n%d+%d\n%s\n%s\n%s\n%s\n%s\n%d\n",
            hev_config_get_workers (), text (hev_config_get_listen_address ()),
            text (hev_config_get_listen_port ()),
            text (hev_config_get_udp_listen_address ()), udp_port,
            udp_ports - 1, text (hev_config_get_bind_address (AF_INET)),
            text (hev_config_get_bind_address (AF_INET6)),
            text (hev_config_get_bind_interface ()),
            text (hev_config_get_auth_username ()),
            text (hev_config_get_auth_password ()),
            hev_config_get_listen_ipv6_only ());
    return 0;
}
