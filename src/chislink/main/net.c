//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* UDP for the console. No command waits, except for a name server. */
#ifdef HOST_TEST
#include <arpa/inet.h>
#include <fcntl.h>
#include <unistd.h>
#endif
#include <errno.h>
#include <netdb.h>
#include <sys/socket.h>
#include <sys/select.h>
#include "pocketlink.h"
#ifndef HOST_TEST
#include "lwip/sockets.h"
#include "lwip/netdb.h"
#endif

#define SOCKETS 6
#define UDP 1
#define NAME_AT 4

static struct { int fd; bool used, connected; } socks[SOCKETS];

static int find(uint32_t handle)
{
    return handle && handle <= SOCKETS && socks[handle - 1].used ? (int)handle - 1 : -1;
}

static void shut(int i)
{
    close(socks[i].fd);
    socks[i].used = false;
}

void net_reset(void)
{
    for (int i = 0; i < SOCKETS; i++) if (socks[i].used) shut(i);
}

int net_open_sockets(void)
{
    int n = 0;
    for (int i = 0; i < SOCKETS; i++) n += socks[i].used;
    return n;
}

static struct sockaddr_in address(const uint8_t *ip_port)
{
    struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons((uint16_t)get32(ip_port + 4)),
                             .sin_addr.s_addr = htonl(get32(ip_port)) };
    return a;
}

static int failed(void)
{
    return errno == ENOMEM || errno == ENOBUFS || errno == EAGAIN || errno == EWOULDBLOCK ? CLP_STATUS_BUSY : CLP_STATUS_IO_ERROR;
}

static int open_socket(cmd_t *c)
{
    struct sockaddr_in a = address(c->in + 4);
    bool bind_it = c->opcode == CLP_NET_BIND;
    int i = 0, yes = 1;

    if (c->in_len != 12) return CLP_STATUS_BAD_PACKET;
    if (get32(c->in) != UDP) return CLP_STATUS_UNSUPPORTED;
    while (i < SOCKETS && socks[i].used) i++;
    if (i == SOCKETS) return CLP_STATUS_BUSY;
    if ((socks[i].fd = socket(AF_INET, SOCK_DGRAM, 0)) < 0) return failed();
    setsockopt(socks[i].fd, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
    fcntl(socks[i].fd, F_SETFL, fcntl(socks[i].fd, F_GETFL, 0) | O_NONBLOCK);
    socks[i].used = true;
    socks[i].connected = !bind_it && a.sin_port;
    if ((bind_it && bind(socks[i].fd, (void *)&a, sizeof(a))) ||
        (socks[i].connected && connect(socks[i].fd, (void *)&a, sizeof(a)))) {
        int status = failed();
        shut(i);
        return status;
    }
    put32(c, (uint32_t)i + 1);
    return CLP_STATUS_OK;
}

static int send_to(cmd_t *c)
{
    bool to = c->opcode == CLP_NET_SENDTO;
    uint32_t skip = to ? CLP_NET_SENDTO_DATA_OFFSET : CLP_NET_SEND_DATA_OFFSET;
    struct sockaddr_in a = address(c->in + 4);
    int i = find(get32(c->in)), n;

    if (c->in_len < skip || i < 0 || (to ? !a.sin_port : !socks[i].connected)) return CLP_STATUS_BAD_PACKET;
    if (!wifi_on()) return CLP_STATUS_BUSY;
    n = sendto(socks[i].fd, c->in + skip, c->in_len - skip, 0, to ? (void *)&a : 0, to ? sizeof(a) : 0);
    if (n < 0) {
        if (failed() != CLP_STATUS_BUSY) return CLP_STATUS_IO_ERROR;
        n = 0;                          /* no room now: "0 bytes went" */
    }
    put32(c, (uint32_t)n);
    return CLP_STATUS_OK;
}

static int receive(cmd_t *c)
{
    bool from = c->opcode == CLP_NET_RECVFROM;
    uint32_t skip = from ? CLP_NET_RECVFROM_ADDR_BYTES : 0, max = get32(c->in + 4);
    struct sockaddr_in a = { 0 };
    socklen_t len = sizeof(a);
    int i = find(get32(c->in)), n;

    if (c->in_len != 8 || i < 0) return CLP_STATUS_BAD_PACKET;
    if (max > DATA_MAX - skip) max = DATA_MAX - skip;
    n = recvfrom(socks[i].fd, c->out + skip, max, 0, (void *)&a, &len);
    if (n < 0) return failed() == CLP_STATUS_BUSY ? CLP_STATUS_OK : CLP_STATUS_IO_ERROR;
    if (from) {
        put32(c, ntohl(a.sin_addr.s_addr));
        put32(c, ntohs(a.sin_port));
    }
    c->out_len = skip + (uint32_t)n;
    return CLP_STATUS_OK;
}

static int poll_socket(cmd_t *c)
{
    int i = find(get32(c->in));
    struct timeval none = { 0, 0 };
    fd_set r;

    if (i < 0) return CLP_STATUS_BAD_PACKET;
    FD_ZERO(&r);
    FD_SET(socks[i].fd, &r);
    put32(c, CLP_NET_SOCKET_FLAG_CONNECTED | CLP_NET_SOCKET_FLAG_WRITABLE |
             (select(socks[i].fd + 1, &r, 0, 0, &none) > 0 ? CLP_NET_SOCKET_FLAG_READABLE : 0));
    return CLP_STATUS_OK;
}

static int resolve(cmd_t *c)
{
    static char name[256];
    struct addrinfo hint = { .ai_family = AF_INET, .ai_socktype = SOCK_DGRAM }, *found = 0;
    uint32_t n = c->in_len - NAME_AT;

    if (c->in_len <= NAME_AT || n >= sizeof(name)) return CLP_STATUS_BAD_PACKET;
    memcpy(name, c->in + NAME_AT, n);
    name[n] = 0;
    if (!wifi_on()) return CLP_STATUS_BUSY;
    if (getaddrinfo(name, 0, &hint, &found) || !found) return CLP_STATUS_NOT_FOUND;
    put32(c, ntohl(((struct sockaddr_in *)found->ai_addr)->sin_addr.s_addr));
    freeaddrinfo(found);
    return CLP_STATUS_OK;
}

static int status(cmd_t *c)
{
    wifi_state_t s;

    /* It joins by itself and again after a loss: the console only has to look. */
    if (get32(c->in) & CLP_NET_STATUS_CONNECT_IF_NEEDED) wifi_start();
    wifi_state(&s);
    put32(c, (s.on ? CLP_NET_STATUS_FLAG_CONNECTED : 0) | (s.started ? CLP_NET_STATUS_FLAG_STARTED : 0) |
             (conf.disable ? CLP_NET_STATUS_FLAG_DISABLED : 0) | CLP_NET_STATUS_FLAG_POWER_SAVE);
    put32(c, conf.there ? CLP_NET_SOURCE_SD : CLP_NET_SOURCE_NONE);
    put32(c, s.ip);
    put32(c, s.gateway);
    put32(c, (uint32_t)s.rssi);
    put32(c, 0);
    put32(c, (uint32_t)conf.power);
    put32(c, s.attempts);
    put32(c, (uint32_t)net_open_sockets());
    put32(c, SOCKETS);
    memset(c->out + c->out_len, 0, 16);
    if (s.on) memcpy(c->out + c->out_len, conf.ssid, strnlen(conf.ssid, 15));
    c->out_len += 16;
    put32(c, (uint32_t)s.error);
    return CLP_STATUS_OK;
}

static int settings(cmd_t *c)
{
    put32(c, (conf.disable ? CLP_NET_CONFIG_FLAG_DISABLED : 0) | CLP_NET_CONFIG_FLAG_POWER_SAVE |
             (conf.there ? CLP_NET_CONFIG_FLAG_HAS_SSID | CLP_NET_CONFIG_FLAG_EFFECTIVE_SSID : 0) |
             (conf.pass[0] ? CLP_NET_CONFIG_FLAG_STORED_PASSWORD : 0));
    put32(c, (uint32_t)conf.power);
    put32(c, conf.there ? CLP_NET_SOURCE_SD : CLP_NET_SOURCE_NONE);
    memset(c->out + 12, 0, CLP_NET_CONFIG_BYTES - 12);          /* never the password */
    memcpy(c->out + 12, conf.ssid, strnlen(conf.ssid, 31));
    c->out_len = CLP_NET_CONFIG_BYTES;
    return CLP_STATUS_OK;
}

int net_command(cmd_t *c)
{
    int i;

    switch (c->opcode) {
    case CLP_NET_STATUS:     return status(c);
    case CLP_NET_CONFIG_GET: return settings(c);
    case CLP_NET_SCAN:       return wifi_scan(get32(c->in), get32(c->in + 4), c);
    case CLP_NET_OPEN:
    case CLP_NET_BIND:       return open_socket(c);
    case CLP_NET_SEND:
    case CLP_NET_SENDTO:     return send_to(c);
    case CLP_NET_RECV:
    case CLP_NET_RECVFROM:   return receive(c);
    case CLP_NET_POLL:       return poll_socket(c);
    case CLP_NET_RESOLVE:    return resolve(c);
    case CLP_NET_CLOSE:
        if ((i = find(get32(c->in))) < 0) return CLP_STATUS_BAD_PACKET;
        shut(i);
        return CLP_STATUS_OK;
    }
    return CLP_STATUS_UNSUPPORTED;
}
