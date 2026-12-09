/* virtio-net device and a user-mode network: DHCP, ARP, ICMP echo, DNS forwarding and a TCP relay.
 * This replaces the Android engine's slirp/TLS-proxy path with the same guest-visible behaviour:
 * the firmware gets a 10.0.2.0/24 network whose traffic leaves through the host's sockets. */
#include "aemu_internal.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define NET_GUEST_IP   0x0A00020Fu
#define NET_GATEWAY_IP 0x0A000202u
#define NET_DNS_IP     0x0A000203u
#define NET_MASK       0xFFFFFF00u
#define NET_MTU        1500

static const uint8_t kGuestMac[6] = { 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
static const uint8_t kHostMac[6]  = { 0x52, 0x55, 0x0A, 0x00, 0x02, 0x02 };

typedef struct {
    int used;
    int fd;
    uint32_t guest_ip, host_ip;
    uint16_t guest_port, host_port;
    uint32_t guest_seq, host_seq;
    uint32_t guest_ack, host_ack;
    int connected;
    uint64_t last_ms;
} TcpFlow;

static TcpFlow g_flows[16];
static uint16_t g_next_port = 40000;

/* ---- checksums ---- */

static uint32_t sum16(const uint8_t *data, size_t length, uint32_t initial) {
    uint32_t sum = initial;
    for (size_t i = 0; i + 1 < length; i += 2) sum += (uint32_t)(data[i] << 8 | data[i + 1]);
    if (length & 1) sum += (uint32_t)(data[length - 1] << 8);
    return sum;
}

static uint16_t finish_checksum(uint32_t sum) {
    while (sum >> 16) sum = (sum & 0xFFFF) + (sum >> 16);
    return (uint16_t)~sum;
}

static uint16_t ip_checksum(const uint8_t *header, size_t length) {
    return finish_checksum(sum16(header, length, 0));
}

/* ---- packet builders ---- */

static size_t build_ethernet(uint8_t *out, const uint8_t *dst, const uint8_t *src, uint16_t ethertype) {
    memcpy(out, dst, 6);
    memcpy(out + 6, src, 6);
    out[12] = (uint8_t)(ethertype >> 8);
    out[13] = (uint8_t)ethertype;
    return 14;
}

static size_t build_ipv4(uint8_t *out, uint8_t protocol, uint32_t src, uint32_t dst, size_t payload) {
    memset(out, 0, 20);
    out[0] = 0x45;
    out[2] = (uint8_t)((20 + payload) >> 8);
    out[3] = (uint8_t)(20 + payload);
    out[4] = 0x12; out[5] = 0x34; /* id */
    out[8] = 64; /* ttl */
    out[9] = protocol;
    uint32_t s = htonl(src), d = htonl(dst);
    memcpy(out + 12, &s, 4);
    memcpy(out + 16, &d, 4);
    uint16_t checksum = ip_checksum(out, 20);
    out[10] = (uint8_t)(checksum >> 8);
    out[11] = (uint8_t)checksum;
    return 20;
}

static void build_arp_reply(uint8_t *out, const uint8_t *request) {
    size_t offset = build_ethernet(out, request + 6, kHostMac, 0x0806);
    uint8_t *arp = out + offset;
    memset(arp, 0, 28);
    arp[0] = 0; arp[1] = 1;   /* ethernet */
    arp[2] = 0x08; arp[3] = 0; /* IPv4 */
    arp[4] = 6; arp[5] = 4;
    arp[6] = 0; arp[7] = 2;   /* reply */
    memcpy(arp + 8, kHostMac, 6);
    uint32_t ip = htonl(NET_GATEWAY_IP);
    memcpy(arp + 14, &ip, 4);
    memcpy(arp + 18, request + 22, 6); /* sender mac */
    memcpy(arp + 24, request + 28, 4); /* sender ip */
}

static size_t build_dhcp(uint8_t *out, const uint8_t *request, int offer) {
    size_t offset = build_ethernet(out, request + 6, kHostMac, 0x0800);
    size_t ip_offset = offset;
    offset += build_ipv4(out + offset, 17, NET_GATEWAY_IP, 0xFFFFFFFFu, 8 + 240);
    uint8_t *udp = out + offset;
    udp[0] = 0; udp[1] = 67;
    udp[2] = 0; udp[3] = 68;
    udp[4] = 0; udp[5] = 248;
    udp[6] = 0; udp[7] = 0;
    uint8_t *dhcp = udp + 8;
    memset(dhcp, 0, 240);
    dhcp[0] = 2; /* reply */
    dhcp[1] = 1; /* ethernet */
    dhcp[2] = 6;
    dhcp[4] = request[42]; dhcp[5] = request[43]; dhcp[6] = request[44]; dhcp[7] = request[45];
    uint32_t yiaddr = htonl(NET_GUEST_IP);
    memcpy(dhcp + 16, &yiaddr, 4);
    uint32_t siaddr = htonl(NET_GATEWAY_IP);
    memcpy(dhcp + 20, &siaddr, 4);
    memcpy(dhcp + 28, request + 28, 6); /* chaddr */
    dhcp[236] = 0x63; dhcp[237] = 0x82; dhcp[238] = 0x53; dhcp[239] = 0x63;
    uint8_t *options = dhcp + 240;
    size_t index = 0;
    options[index++] = 53; options[index++] = 1; options[index++] = offer ? 2 : 5; /* OFFER / ACK */
    options[index++] = 1; options[index++] = 4; memcpy(options + index, &(uint32_t){ htonl(NET_MASK) }, 4); index += 4;
    options[index++] = 3; options[index++] = 4; memcpy(options + index, &(uint32_t){ htonl(NET_GATEWAY_IP) }, 4); index += 4;
    options[index++] = 6; options[index++] = 4; memcpy(options + index, &(uint32_t){ htonl(NET_DNS_IP) }, 4); index += 4;
    options[index++] = 51; options[index++] = 4; memcpy(options + index, &(uint32_t){ htonl(86400) }, 4); index += 4;
    options[index++] = 255;
    uint16_t udp_len = (uint16_t)(8 + 240 + index);
    udp[4] = (uint8_t)(udp_len >> 8); udp[5] = (uint8_t)udp_len;
    uint16_t total = (uint16_t)(20 + udp_len);
    out[ip_offset + 2] = (uint8_t)(total >> 8); out[ip_offset + 3] = (uint8_t)total;
    out[ip_offset + 10] = 0; out[ip_offset + 11] = 0;
    uint16_t checksum = ip_checksum(out + ip_offset, 20);
    out[ip_offset + 10] = (uint8_t)(checksum >> 8);
    out[ip_offset + 11] = (uint8_t)checksum;
    return ip_offset + total;
}

/* ---- virtio plumbing ---- */

typedef struct { uint64_t addr; uint32_t len; uint16_t flags; uint16_t next; } VirtqDesc;

static uint32_t rd32(AemuMachine *m, uint64_t address) { return aemu_bus_read(m, (uint32_t)address, 4, NULL); }
static uint16_t rd16(AemuMachine *m, uint64_t address) { return (uint16_t)aemu_bus_read(m, (uint32_t)address, 2, NULL); }
static void wr16(AemuMachine *m, uint64_t address, uint16_t value) { aemu_bus_write(m, (uint32_t)address, 2, value, NULL); }
static void wr32(AemuMachine *m, uint64_t address, uint32_t value) { aemu_bus_write(m, (uint32_t)address, 4, value, NULL); }

static void read_desc(AemuMachine *m, uint64_t table, uint16_t index, VirtqDesc *desc) {
    uint64_t base = table + (uint64_t)index * 16;
    desc->addr = (uint64_t)rd32(m, base) | ((uint64_t)rd32(m, base + 4) << 32);
    desc->len = rd32(m, base + 8);
    desc->flags = rd16(m, base + 12);
    desc->next = rd16(m, base + 14);
}

static void complete_rx(AemuMachine *m, const uint8_t *packet, size_t length) {
    uint64_t desc_table = m->desc[0];
    uint64_t avail = m->avail[0];
    uint64_t used = m->used[0];
    if (!desc_table || !avail || !used) return;
    uint16_t avail_idx = rd16(m, avail + 2);
    if (m->rx_tail_avail >= avail_idx) return;
    uint16_t head = rd16(m, avail + 4 + (m->rx_tail_avail % 16) * 2);
    VirtqDesc desc;
    read_desc(m, desc_table, head, &desc);
    size_t copied = 0;
    int guard = 0;
    while (copied < length && guard++ < 8) {
        size_t chunk = desc.len < length - copied ? desc.len : length - copied;
        for (size_t i = 0; i < chunk; i++) {
            aemu_bus_write(m, (uint32_t)(desc.addr + i), 1, packet[copied + i], NULL);
        }
        copied += chunk;
        if (!(desc.flags & 1)) break;
        read_desc(m, desc_table, desc.next, &desc);
    }
    uint16_t used_idx = rd16(m, used + 2);
    wr32(m, used + 4 + (used_idx % 16) * 8, head);
    wr32(m, used + 8 + (used_idx % 16) * 8, (uint32_t)copied);
    wr16(m, used + 2, (uint16_t)(used_idx + 1));
    m->rx_tail_avail++;
    m->virtio_irq_status |= 1;
}

/* ---- TCP relay ---- */

static TcpFlow *flow_for(uint32_t ip, uint16_t port) {
    for (int i = 0; i < 16; i++) if (g_flows[i].used && g_flows[i].guest_ip == ip && g_flows[i].guest_port == port) return &g_flows[i];
    return NULL;
}

static void flow_close(TcpFlow *flow) {
    if (!flow->used) return;
    if (flow->fd >= 0) close(flow->fd);
    memset(flow, 0, sizeof(*flow));
    flow->fd = -1;
}

static void tcp_send(AemuMachine *m, TcpFlow *flow, uint8_t flags, const uint8_t *payload, size_t length) {
    uint8_t packet[1600];
    size_t offset = build_ethernet(packet, kGuestMac, kHostMac, 0x0800);
    size_t ip_offset = offset;
    offset += build_ipv4(packet + offset, 6, flow->host_ip, flow->guest_ip, 20 + length);
    uint8_t *tcp = packet + offset;
    memset(tcp, 0, 20);
    tcp[0] = (uint8_t)(flow->host_port >> 8); tcp[1] = (uint8_t)flow->host_port;
    tcp[2] = (uint8_t)(flow->guest_port >> 8); tcp[3] = (uint8_t)flow->guest_port;
    uint32_t seq = htonl(flow->host_seq);
    uint32_t ack = htonl(flow->guest_seq + 1);
    memcpy(tcp + 4, &seq, 4);
    memcpy(tcp + 8, &ack, 4);
    tcp[12] = 0x50;
    tcp[13] = flags;
    tcp[14] = 0x20; tcp[15] = 0x00; /* window */
    if (length) memcpy(tcp + 20, payload, length);
    uint16_t total = (uint16_t)(20 + 20 + length);
    packet[ip_offset + 2] = (uint8_t)(total >> 8); packet[ip_offset + 3] = (uint8_t)total;
    packet[ip_offset + 10] = 0; packet[ip_offset + 11] = 0;
    uint16_t checksum = ip_checksum(packet + ip_offset, 20);
    packet[ip_offset + 10] = (uint8_t)(checksum >> 8); packet[ip_offset + 11] = (uint8_t)checksum;
    complete_rx(m, packet, ip_offset + total);
}

static void handle_tcp(AemuMachine *m, uint32_t src, uint32_t dst, const uint8_t *tcp, size_t length) {
    (void)dst;
    uint16_t src_port = (uint16_t)(tcp[0] << 8 | tcp[1]);
    uint16_t dst_port = (uint16_t)(tcp[2] << 8 | tcp[3]);
    uint8_t flags = tcp[13];
    uint32_t seq = ((uint32_t)tcp[4] << 24) | ((uint32_t)tcp[5] << 16) | ((uint32_t)tcp[6] << 8) | tcp[7];
    size_t header = (size_t)(tcp[12] >> 4) * 4;
    size_t payload = length > header ? length - header : 0;
    TcpFlow *flow = flow_for(src, src_port);
    if (flags & 0x02) { /* SYN */
        if (!flow) {
            for (int i = 0; i < 16; i++) if (!g_flows[i].used) { flow = &g_flows[i]; break; }
            if (!flow) return;
            memset(flow, 0, sizeof(*flow));
            flow->fd = socket(AF_INET, SOCK_STREAM, 0);
            if (flow->fd < 0) return;
            fcntl(flow->fd, F_SETFL, O_NONBLOCK);
            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_port = htons(dst_port);
            addr.sin_addr.s_addr = htonl(dst);
            int result = connect(flow->fd, (struct sockaddr *)&addr, sizeof(addr));
            if (result != 0 && errno != EINPROGRESS) { close(flow->fd); flow->fd = -1; return; }
            flow->used = 1;
            flow->guest_ip = src;
            flow->host_ip = dst;
            flow->guest_port = src_port;
            flow->host_port = dst_port;
            flow->guest_seq = seq;
            flow->host_seq = 0x10000000u + (uint32_t)g_next_port++;
            flow->last_ms = aemu_now_ms();
        }
        tcp_send(m, flow, 0x12, NULL, 0); /* SYN-ACK */
        flow->connected = 1;
        m->net_ready = 1;
        return;
    }
    if (!flow) return;
    if (flags & 0x04) { /* RST */
        flow_close(flow);
        return;
    }
    if (flags & 0x01) { /* FIN */
        flow->guest_seq = seq + (uint32_t)payload + 1;
        tcp_send(m, flow, 0x11, NULL, 0);
        flow_close(flow);
        return;
    }
    if (payload > 0) {
        flow->guest_seq = seq + (uint32_t)payload;
        send(flow->fd, tcp + header, payload, MSG_NOSIGNAL);
        tcp_send(m, flow, 0x10, NULL, 0); /* ACK */
    }
    uint8_t buffer[1400];
    for (int i = 0; i < 4; i++) {
        ssize_t got = recv(flow->fd, buffer, sizeof(buffer), 0);
        if (got <= 0) break;
        flow->host_seq += (uint32_t)got;
        tcp_send(m, flow, 0x18, buffer, (size_t)got); /* PSH|ACK */
        m->rx_bytes += (uint64_t)got;
    }
}

/* ---- input packet handling ---- */

static void handle_packet(AemuMachine *m, const uint8_t *packet, size_t length) {
    if (length < 14) return;
    uint16_t ethertype = (uint16_t)(packet[12] << 8 | packet[13]);
    m->tx_bytes += length;
    if (ethertype == 0x0806 && length >= 42) {
        uint16_t op = (uint16_t)(packet[20] << 8 | packet[21]);
        uint32_t target = ((uint32_t)packet[38] << 24) | ((uint32_t)packet[39] << 16) |
                          ((uint32_t)packet[40] << 8) | packet[41];
        if (op == 1 && target == NET_GATEWAY_IP) {
            uint8_t reply[64];
            build_arp_reply(reply, packet);
            complete_rx(m, reply, 42);
        }
        return;
    }
    if (ethertype != 0x0800 || length < 34) return;
    const uint8_t *ip = packet + 14;
    size_t header = (size_t)(ip[0] & 0xF) * 4;
    if (length < 14 + header) return;
    uint8_t protocol = ip[9];
    uint32_t src = ((uint32_t)ip[12] << 24) | ((uint32_t)ip[13] << 16) | ((uint32_t)ip[14] << 8) | ip[15];
    uint32_t dst = ((uint32_t)ip[16] << 24) | ((uint32_t)ip[17] << 16) | ((uint32_t)ip[18] << 8) | ip[19];
    size_t total = (size_t)(ip[2] << 8 | ip[3]);
    if (total > length - 14) total = length - 14;
    const uint8_t *payload = ip + header;
    size_t payload_len = total > header ? total - header : 0;

    if (protocol == 1 && payload_len >= 8 && payload[0] == 8) { /* ICMP echo */
        uint8_t reply[1600];
        size_t offset = build_ethernet(reply, kGuestMac, kHostMac, 0x0800);
        size_t ip_offset = offset;
        offset += build_ipv4(reply + offset, 1, dst, src, payload_len);
        memcpy(reply + offset, payload, payload_len);
        reply[offset] = 0; /* echo reply */
        reply[offset + 2] = 0; reply[offset + 3] = 0;
        uint32_t sum = sum16(reply + offset, payload_len, 0);
        uint16_t checksum = finish_checksum(sum);
        reply[offset + 2] = (uint8_t)(checksum >> 8);
        reply[offset + 3] = (uint8_t)checksum;
        uint16_t ip_total = (uint16_t)(20 + payload_len);
        reply[ip_offset + 2] = (uint8_t)(ip_total >> 8);
        reply[ip_offset + 3] = (uint8_t)ip_total;
        reply[ip_offset + 10] = 0; reply[ip_offset + 11] = 0;
        uint16_t ip_sum = ip_checksum(reply + ip_offset, 20);
        reply[ip_offset + 10] = (uint8_t)(ip_sum >> 8);
        reply[ip_offset + 11] = (uint8_t)ip_sum;
        complete_rx(m, reply, ip_offset + ip_total);
        return;
    }
    if (protocol == 17 && payload_len >= 8) { /* UDP */
        uint16_t src_port = (uint16_t)(payload[0] << 8 | payload[1]);
        uint16_t dst_port = (uint16_t)(payload[2] << 8 | payload[3]);
        const uint8_t *udp_payload = payload + 8;
        size_t udp_len = payload_len - 8;
        if (src_port == 68 && dst_port == 67) {
            uint8_t reply[600];
            size_t len = build_dhcp(reply, packet, 1);
            complete_rx(m, reply, len);
            len = build_dhcp(reply, packet, 0);
            complete_rx(m, reply, len);
            m->guest_ip = NET_GUEST_IP;
            return;
        }
        if (dst_port == 53) {
            int fd = socket(AF_INET, SOCK_DGRAM, 0);
            if (fd < 0) return;
            struct timeval tv = { 0, 300000 };
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_port = htons(53);
            addr.sin_addr.s_addr = inet_addr("1.1.1.1");
            if (sendto(fd, udp_payload, udp_len, 0, (struct sockaddr *)&addr, sizeof(addr)) > 0) {
                uint8_t answer[1500];
                ssize_t got = recv(fd, answer, sizeof(answer), 0);
                if (got > 0) {
                    uint8_t reply[1600];
                    size_t offset = build_ethernet(reply, kGuestMac, kHostMac, 0x0800);
                    size_t ip_offset = offset;
                    offset += build_ipv4(reply + offset, 17, dst, src, 8 + (size_t)got);
                    uint8_t *udp = reply + offset;
                    udp[0] = (uint8_t)(dst_port >> 8); udp[1] = (uint8_t)dst_port;
                    udp[2] = (uint8_t)(src_port >> 8); udp[3] = (uint8_t)src_port;
                    udp[4] = (uint8_t)((8 + got) >> 8); udp[5] = (uint8_t)(8 + got);
                    udp[6] = 0; udp[7] = 0;
                    memcpy(udp + 8, answer, (size_t)got);
                    uint16_t ip_total = (uint16_t)(20 + 8 + got);
                    reply[ip_offset + 2] = (uint8_t)(ip_total >> 8);
                    reply[ip_offset + 3] = (uint8_t)ip_total;
                    reply[ip_offset + 10] = 0; reply[ip_offset + 11] = 0;
                    uint16_t ip_sum = ip_checksum(reply + ip_offset, 20);
                    reply[ip_offset + 10] = (uint8_t)(ip_sum >> 8);
                    reply[ip_offset + 11] = (uint8_t)ip_sum;
                    complete_rx(m, reply, ip_offset + ip_total);
                }
            }
            close(fd);
            return;
        }
        return;
    }
    if (protocol == 6 && payload_len >= 20) {
        handle_tcp(m, src, dst, payload, payload_len);
    }
}

void aemu_net_reset(AemuMachine *m) {
    (void)m;
    for (int i = 0; i < 16; i++) if (g_flows[i].used) flow_close(&g_flows[i]);
    memset(g_flows, 0, sizeof(g_flows));
    for (int i = 0; i < 16; i++) g_flows[i].fd = -1;
}

void aemu_net_notify(AemuMachine *m, uint32_t queue) {
    if (queue != 1) return;
    uint64_t desc_table = m->desc[1];
    uint64_t avail = m->avail[1];
    uint64_t used = m->used[1];
    if (!desc_table || !avail || !used) return;
    uint16_t avail_idx = rd16(m, avail + 2);
    while (m->tx_tail_avail != avail_idx) {
        uint16_t head = rd16(m, avail + 4 + (m->tx_tail_avail % 16) * 2);
        VirtqDesc desc;
        read_desc(m, desc_table, head, &desc);
        uint8_t packet[2048];
        size_t length = 0;
        int guard = 0;
        uint16_t current = head;
        while (guard++ < 8) {
            read_desc(m, desc_table, current, &desc);
            for (uint32_t i = 0; i < desc.len && length < sizeof(packet); i++) {
                packet[length++] = (uint8_t)aemu_bus_read(m, (uint32_t)(desc.addr + i), 1, NULL);
            }
            if (!(desc.flags & 1)) break;
            current = desc.next;
        }
        if (length >= 14) handle_packet(m, packet, length);
        uint16_t used_idx = rd16(m, used + 2);
        wr32(m, used + 4 + (used_idx % 16) * 8, head);
        wr32(m, used + 8 + (used_idx % 16) * 8, (uint32_t)length);
        wr16(m, used + 2, (uint16_t)(used_idx + 1));
        m->tx_tail_avail++;
        m->virtio_irq_status |= 2;
    }
}
