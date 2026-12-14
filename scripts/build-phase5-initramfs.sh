#!/usr/bin/env bash
# Self-contained, Podman-free Phase 5 initramfs builder for Apple iPad2,4 (K93aAP / k93a, ARMv7).
#
# Builds a RAM-only ARMv7 (EABI5 hard-float) initramfs containing:
#   - Pinned static armhf BusyBox (/bin/busybox)
#   - Cross-compiled static armhf NBD Fixed-Newstyle + Generic Netlink client (/sbin/nbd-attach)
#   - Embedded /lib/firmware from peripheral-firmware.tar.gz (plus optional Phase 5 camera setfiles)
#   - Embedded /lib/modules/<krel> from Phase 5 modules.tar.gz
#   - Configfs USB gadget (CDC NCM/ECM network 172.16.42.1/30 + ACM serial /dev/ttyGS0 + DHCP
#     with Option 26 `option mtu $USB_MTU` when MTU > 1500 for zero-sudo Linux NM auto-MTU)
#   - Automatic Phase 2 hardware verification probe (/usr/bin/k93a-verify) + HTTP log server (:8080)
#   - Opt-in USB-NBD rootfs handoff (nbdroot=<host>:<port>, supporting ro-overlay [default],
#     cow-persist [rw over host sparse COW file, base image immutable], and rw)
#     for booting Omarchy A (armv7h) desktop GUI with ZERO internal flash writes.
#
# Guardrails:
#   - Zero Podman / Docker / root privileges required.
#   - Zero internal NAND/flash access or writes.
#   - Deterministic newc/gzip packing + automatic ELF32 ARM EABI5 hard-float verification.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MODULES_TAR="${SCRIPT_DIR}/modules.tar.gz"
FIRMWARE_TAR=""
OUTPUT_CPIO="${SCRIPT_DIR}/initramfs-phase5.cpio.gz"
BUSYBOX_PATH=""
ALL_MODULES=0
ALLOW_MISSING_INPUTS=0
CROSS_CC="${CROSS_CC:-arm-linux-gnueabihf-gcc}"
CROSS_STRIP="${CROSS_STRIP:-arm-linux-gnueabihf-strip}"

usage() {
    cat <<'EOF'
Usage: build-phase5-initramfs.sh [options]

Options:
  --modules FILE        Path to kernel modules.tar.gz (default: <dir>/modules.tar.gz)
  --firmware FILE       Path to peripheral-firmware.tar.gz (auto-discovers phase5/phase3/phase2)
  --busybox FILE        Path to static ARMv7 busybox binary or armhf busybox-static .deb
  --output FILE         Output initramfs path (default: <dir>/initramfs-phase5.cpio.gz)
  --all-modules         Embed all modules in modules.tar.gz even if archive > 8 MiB
  --allow-missing       Build standalone initramfs if modules/firmware tarballs are not staged yet
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --modules) MODULES_TAR="$2"; shift 2 ;;
        --firmware) FIRMWARE_TAR="$2"; shift 2 ;;
        --busybox) BUSYBOX_PATH="$2"; shift 2 ;;
        --output) OUTPUT_CPIO="$2"; shift 2 ;;
        --all-modules) ALL_MODULES=1; shift ;;
        --allow-missing) ALLOW_MISSING_INPUTS=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

for tool in "$CROSS_CC" python3 tar; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "error: required host tool not found in PATH: $tool" >&2
        exit 1
    fi
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/k93a-initramfs.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
mkdir -p \
    "$ROOT/bin" \
    "$ROOT/sbin" \
    "$ROOT/usr/bin" \
    "$ROOT/usr/sbin" \
    "$ROOT/etc" \
    "$ROOT/lib/firmware" \
    "$ROOT/lib/modules" \
    "$ROOT/dev" \
    "$ROOT/proc" \
    "$ROOT/sys" \
    "$ROOT/run" \
    "$ROOT/tmp" \
    "$ROOT/mnt" \
    "$ROOT/newroot" \
    "$ROOT/root"

# 1. Locate and extract static ARMv7 (armhf) BusyBox
find_busybox() {
    if [[ -n "$BUSYBOX_PATH" ]]; then
        echo "$BUSYBOX_PATH"
        return 0
    fi
    local candidates=(
        "${SCRIPT_DIR}/busybox-armv7"
        "${SCRIPT_DIR}/busybox"
    )
    local cache_root="${ORCHARD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/orchard}"
    if [[ -d "$cache_root/work/recovery-tools-arm" ]]; then
        while IFS= read -r deb; do
            candidates+=("$deb")
        done < <(find "$cache_root/work/recovery-tools-arm" -maxdepth 3 -name 'busybox.deb' 2>/dev/null | sort)
    fi
    for c in "${candidates[@]}"; do
        if [[ -f "$c" ]]; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

BB_SRC="$(find_busybox || true)"
if [[ -z "$BB_SRC" ]]; then
    echo "error: no static ARMv7 busybox binary or armhf busybox.deb found." >&2
    echo "Pass --busybox /path/to/busybox-static_armhf.deb or /path/to/busybox-armv7." >&2
    exit 1
fi

if [[ "$BB_SRC" == *.deb ]]; then
    if ! command -v dpkg-deb >/dev/null 2>&1; then
        echo "error: dpkg-deb required to extract $BB_SRC" >&2
        exit 1
    fi
    dpkg-deb -x "$BB_SRC" "$WORK/bb-extract"
    cp "$WORK/bb-extract/bin/busybox" "$ROOT/bin/busybox"
else
    cp "$BB_SRC" "$ROOT/bin/busybox"
fi
chmod 0755 "$ROOT/bin/busybox"
ln -s busybox "$ROOT/bin/sh"

# 2. Cross-compile static ARMv7 /sbin/nbd-attach (TCP Fixed Newstyle + Generic Netlink)
cat > "$WORK/nbd-attach.c" <<'CEOF'
/*
 * nbd-attach: static ARMv7 NBD Fixed-Newstyle TCP client using Linux Generic Netlink.
 *
 * Connects to a standard NBD TCP server (such as k93a-nbd-server.py or qemu-nbd),
 * negotiates export size and flags via NBD_OPT_GO (with NBD_OPT_EXPORT_NAME fallback),
 * and hands the TCP socket directly to the kernel's NBD driver via NBD_CMD_CONNECT.
 * Because the kernel owns the TCP socket directly, this program exits 0 immediately
 * with zero background daemon memory overhead on 512 MB RAM devices.
 *
 * Usage:
 *   nbd-attach <host> <port> [export_name] [--ro] [--index N] [--test-handshake]
 *   nbd-attach --disconnect [N]
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <endian.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>
#include <linux/genetlink.h>
#include <linux/nbd-netlink.h>
#include <linux/netlink.h>

#define NBD_IHAVEOPT          0x49484156454F5054ULL
#define NBD_OPT_REPLY_MAGIC   0x3E889045565A9ULL
#define NBD_FLAG_FIXED_NEW    (1u << 0)
#define NBD_FLAG_NO_ZEROES    (1u << 1)
#define NBD_OPT_EXPORT_NAME   1u
#define NBD_OPT_GO            7u
#define NBD_REP_ACK           1u
#define NBD_REP_INFO          3u
#define NBD_INFO_EXPORT       0u
#define NBD_FLAG_HAS_FLAGS    (1u << 0)
#define NBD_FLAG_READ_ONLY    (1u << 1)
#define NBD_FLAG_SEND_FLUSH   (1u << 2)
#define NBD_FLAG_CAN_MULTI_CONN (1u << 8)
#define NBD_MAX_CONNS         4u
#define NBD_REQUEST_MAGIC     0x25609513u
#define NBD_REPLY_MAGIC       0x67446698u
#define NBD_CMD_READ          0u
#define NBD_CMD_DISC          2u
#define NBD_BLOCK_SIZE        4096u

static int write_all(int fd, const void *buf, size_t len)
{
    const uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return -1;
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

static int read_all(int fd, void *buf, size_t len)
{
    uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return -1;
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

static uint16_t get_be16(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static uint32_t get_be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static uint64_t get_be64(const uint8_t *p)
{
    return ((uint64_t)get_be32(p) << 32) | get_be32(p + 4);
}

static void put_be16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static void put_be32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static void put_be64(uint8_t *p, uint64_t v)
{
    put_be32(p, (uint32_t)(v >> 32));
    put_be32(p + 4, (uint32_t)v);
}

/* Generic netlink helpers */
struct nl {
    int fd;
    uint32_t seq;
    char buf[8192];
    size_t len;
};

static void nl_attr(struct nl *m, uint16_t type, const void *data, size_t size)
{
    struct nlattr *a = (struct nlattr *)(m->buf + m->len);
    a->nla_type = type;
    a->nla_len = (uint16_t)(NLA_HDRLEN + size);
    memcpy((char *)a + NLA_HDRLEN, data, size);
    m->len += NLA_ALIGN(a->nla_len);
}

static size_t nl_nest(struct nl *m, uint16_t type)
{
    size_t at = m->len;
    struct nlattr *a = (struct nlattr *)(m->buf + m->len);
    a->nla_type = (uint16_t)(type | NLA_F_NESTED);
    m->len += NLA_HDRLEN;
    return at;
}

static void nl_end(struct nl *m, size_t at)
{
    ((struct nlattr *)(m->buf + at))->nla_len = (uint16_t)(m->len - at);
}

static void nl_start(struct nl *m, uint16_t family, uint8_t cmd, uint8_t version)
{
    memset(m->buf, 0, sizeof(m->buf));
    struct nlmsghdr *h = (struct nlmsghdr *)m->buf;
    h->nlmsg_type = family;
    h->nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
    h->nlmsg_seq = ++m->seq;
    struct genlmsghdr *g = NLMSG_DATA(h);
    g->cmd = cmd;
    g->version = version;
    m->len = NLMSG_HDRLEN + GENL_HDRLEN;
}

static int nl_talk(struct nl *m)
{
    ((struct nlmsghdr *)m->buf)->nlmsg_len = (uint32_t)m->len;
    if (send(m->fd, m->buf, m->len, 0) < 0)
        return -1;
    for (;;) {
        ssize_t n = recv(m->fd, m->buf, sizeof(m->buf), 0);
        if (n < 0)
            return -1;
        struct nlmsghdr *h = (struct nlmsghdr *)m->buf;
        if (!NLMSG_OK(h, (size_t)n))
            return errno = EPROTO, -1;
        if (h->nlmsg_type == NLMSG_ERROR) {
            int err = ((struct nlmsgerr *)NLMSG_DATA(h))->error;
            return err ? (errno = -err, -1) : 0;
        }
        static char keep[8192];
        memcpy(keep, m->buf, (size_t)n);
        m->len = (size_t)n;
        ssize_t ack = recv(m->fd, m->buf, sizeof(m->buf), 0);
        memcpy(m->buf, keep, (size_t)n);
        if (ack < 0)
            return -1;
        return 0;
    }
}

static struct nlattr *nl_find(struct nl *m, uint16_t type)
{
    struct nlmsghdr *h = (struct nlmsghdr *)m->buf;
    char *p = (char *)NLMSG_DATA(h) + GENL_HDRLEN;
    char *end = m->buf + h->nlmsg_len;
    while (p + NLA_HDRLEN <= end) {
        struct nlattr *a = (struct nlattr *)p;
        if (a->nla_len < NLA_HDRLEN || p + a->nla_len > end)
            break;
        if ((a->nla_type & NLA_TYPE_MASK) == type)
            return a;
        p += NLA_ALIGN(a->nla_len);
    }
    return NULL;
}

static int nbd_family(struct nl *m)
{
    m->fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_GENERIC);
    if (m->fd < 0)
        return -1;
    nl_start(m, GENL_ID_CTRL, CTRL_CMD_GETFAMILY, 1);
    nl_attr(m, CTRL_ATTR_FAMILY_NAME, NBD_GENL_FAMILY_NAME, sizeof(NBD_GENL_FAMILY_NAME));
    if (nl_talk(m) < 0) {
        close(m->fd);
        return -1;
    }
    struct nlattr *id = nl_find(m, CTRL_ATTR_FAMILY_ID);
    if (!id) {
        close(m->fd);
        errno = ENOENT;
        return -1;
    }
    return *(uint16_t *)((char *)id + NLA_HDRLEN);
}

static int tcp_connect(const char *host, const char *port)
{
    unsigned long pval = strtoul(port, NULL, 10);
    if (pval == 0 || pval > 65535) {
        fprintf(stderr, "nbd-attach: invalid port %s\n", port);
        return -1;
    }
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)pval);
    if (inet_pton(AF_INET, host, &sa.sin_addr) != 1) {
        fprintf(stderr, "nbd-attach: expected IPv4 address, got '%s'\n", host);
        return -1;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        close(fd);
        return -1;
    }
    int one = 1;
    int rcvbuf = 524288;
    int sndbuf = 262144;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
    return fd;
}

static int nbd_negotiate(int fd, const char *export_name, uint64_t *out_size, uint16_t *out_flags)
{
    uint8_t init[18];
    if (read_all(fd, init, sizeof(init)) < 0)
        return -1;
    if (memcmp(init, "NBDMAGIC", 8) != 0) {
        fprintf(stderr, "nbd-attach: invalid NBDMAGIC\n");
        return -1;
    }
    if (get_be64(init + 8) != NBD_IHAVEOPT) {
        fprintf(stderr, "nbd-attach: server is not newstyle NBD\n");
        return -1;
    }
    uint16_t srv_flags = get_be16(init + 16);
    uint32_t cli_flags = 0;
    if (srv_flags & NBD_FLAG_FIXED_NEW)
        cli_flags |= NBD_FLAG_FIXED_NEW;
    if (srv_flags & NBD_FLAG_NO_ZEROES)
        cli_flags |= NBD_FLAG_NO_ZEROES;

    uint8_t cf[4];
    put_be32(cf, cli_flags);
    if (write_all(fd, cf, sizeof(cf)) < 0)
        return -1;

    size_t name_len = strlen(export_name);
    if (srv_flags & NBD_FLAG_FIXED_NEW) {
        /* NBD_OPT_GO: magic(8) + opt(4) + len(4) + name_len(4) + name + req_count(2) */
        uint32_t body_len = (uint32_t)(4 + name_len + 2);
        uint8_t *req = malloc(16 + body_len);
        if (!req)
            return -1;
        put_be64(req, NBD_IHAVEOPT);
        put_be32(req + 8, NBD_OPT_GO);
        put_be32(req + 12, body_len);
        put_be32(req + 16, (uint32_t)name_len);
        memcpy(req + 20, export_name, name_len);
        put_be16(req + 20 + name_len, 0);
        int wrc = write_all(fd, req, 16 + body_len);
        free(req);
        if (wrc < 0)
            return -1;

        int got_export = 0;
        for (;;) {
            uint8_t rhdr[20];
            if (read_all(fd, rhdr, sizeof(rhdr)) < 0)
                return -1;
            if (get_be64(rhdr) != NBD_OPT_REPLY_MAGIC) {
                fprintf(stderr, "nbd-attach: bad option reply magic\n");
                return -1;
            }
            uint32_t rtype = get_be32(rhdr + 12);
            uint32_t rlen = get_be32(rhdr + 16);
            if (rlen > 65536)
                return -1;
            uint8_t *payload = rlen ? malloc(rlen) : NULL;
            if (rlen && (!payload || read_all(fd, payload, rlen) < 0)) {
                free(payload);
                return -1;
            }
            if (rtype == NBD_REP_INFO && rlen >= 12) {
                uint16_t info_type = get_be16(payload);
                if (info_type == NBD_INFO_EXPORT) {
                    *out_size = get_be64(payload + 2);
                    *out_flags = get_be16(payload + 10);
                    got_export = 1;
                }
            }
            free(payload);
            if (rtype == NBD_REP_ACK) {
                if (!got_export) {
                    fprintf(stderr, "nbd-attach: server sent ACK without export info\n");
                    return -1;
                }
                return 0;
            }
            if (rtype & (1u << 31)) {
                fprintf(stderr, "nbd-attach: server rejected NBD_OPT_GO (0x%x)\n", rtype);
                return -1;
            }
        }
    } else {
        /* Fallback: NBD_OPT_EXPORT_NAME */
        uint8_t *req = malloc(16 + name_len);
        if (!req)
            return -1;
        put_be64(req, NBD_IHAVEOPT);
        put_be32(req + 8, NBD_OPT_EXPORT_NAME);
        put_be32(req + 12, (uint32_t)name_len);
        memcpy(req + 16, export_name, name_len);
        int wrc = write_all(fd, req, 16 + name_len);
        free(req);
        if (wrc < 0)
            return -1;
        uint8_t rep[10];
        if (read_all(fd, rep, sizeof(rep)) < 0)
            return -1;
        *out_size = get_be64(rep);
        *out_flags = get_be16(rep + 8);
        if (!(cli_flags & NBD_FLAG_NO_ZEROES)) {
            uint8_t pad[124];
            if (read_all(fd, pad, sizeof(pad)) < 0)
                return -1;
        }
        return 0;
    }
}

static int test_handshake_read0(int fd, uint64_t size, uint16_t flags)
{
    uint32_t rlen = size < NBD_BLOCK_SIZE ? (uint32_t)size : NBD_BLOCK_SIZE;
    uint8_t req[28];
    put_be32(req, NBD_REQUEST_MAGIC);
    put_be16(req + 4, 0);
    put_be16(req + 6, NBD_CMD_READ);
    put_be64(req + 8, 0x1122334455667788ULL);
    put_be64(req + 16, 0);
    put_be32(req + 24, rlen);
    if (write_all(fd, req, sizeof(req)) < 0)
        return -1;

    uint8_t rep[16];
    if (read_all(fd, rep, sizeof(rep)) < 0)
        return -1;
    if (get_be32(rep) != NBD_REPLY_MAGIC || get_be32(rep + 4) != 0) {
        fprintf(stderr, "nbd-attach: read0 reply error\n");
        return -1;
    }
    uint8_t *buf = malloc(rlen);
    if (!buf || read_all(fd, buf, rlen) < 0) {
        free(buf);
        return -1;
    }
    printf("nbd-test-ok size=%llu flags=0x%04x first4=%02x%02x%02x%02x\n",
           (unsigned long long)size, (unsigned)flags,
           rlen > 0 ? buf[0] : 0, rlen > 1 ? buf[1] : 0,
           rlen > 2 ? buf[2] : 0, rlen > 3 ? buf[3] : 0);
    free(buf);

    /* Send clean disconnect */
    put_be32(req, NBD_REQUEST_MAGIC);
    put_be16(req + 4, 0);
    put_be16(req + 6, NBD_CMD_DISC);
    put_be64(req + 8, 0);
    put_be64(req + 16, 0);
    put_be32(req + 24, 0);
    write_all(fd, req, sizeof(req));
    return 0;
}

static int do_disconnect(uint32_t index)
{
    struct nl m = {0};
    int fam = nbd_family(&m);
    if (fam < 0) {
        perror("nbd-attach: netlink family");
        return 1;
    }
    nl_start(&m, (uint16_t)fam, NBD_CMD_DISCONNECT, NBD_GENL_VERSION);
    nl_attr(&m, NBD_ATTR_INDEX, &index, sizeof(index));
    int rc = nl_talk(&m);
    close(m.fd);
    if (rc < 0) {
        perror("nbd-attach: NBD_CMD_DISCONNECT");
        return 1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc >= 2 && strcmp(argv[1], "--disconnect") == 0) {
        uint32_t idx = (argc >= 3) ? (uint32_t)strtoul(argv[2], NULL, 10) : 0;
        return do_disconnect(idx);
    }
    if (argc < 3) {
        fprintf(stderr, "usage: nbd-attach <host> <port> [export] [--ro] [--index N] [--conns N] [--max-sectors-kb N] [--test-handshake]\n");
        return 2;
    }

    const char *host = argv[1];
    const char *port = argv[2];
    const char *export_name = "";
    int force_ro = 0;
    int test_only = 0;
    int have_index = 0;
    uint32_t req_index = 0;
    uint32_t req_conns = 1;
    uint32_t max_sectors_kb = 256;

    for (int i = 3; i < argc; i++) {
        if (strcmp(argv[i], "--ro") == 0) {
            force_ro = 1;
        } else if (strcmp(argv[i], "--test-handshake") == 0) {
            test_only = 1;
        } else if (strcmp(argv[i], "--index") == 0 && i + 1 < argc) {
            have_index = 1;
            req_index = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--conns") == 0 && i + 1 < argc) {
            req_conns = (uint32_t)strtoul(argv[++i], NULL, 10);
            if (req_conns < 1) req_conns = 1;
            if (req_conns > NBD_MAX_CONNS) req_conns = NBD_MAX_CONNS;
        } else if (strcmp(argv[i], "--max-sectors-kb") == 0 && i + 1 < argc) {
            max_sectors_kb = (uint32_t)strtoul(argv[++i], NULL, 10);
            if (max_sectors_kb < 4 || max_sectors_kb > 1024) max_sectors_kb = 256;
        } else if (argv[i][0] != '-') {
            export_name = argv[i];
        }
    }

    int socks_fd[NBD_MAX_CONNS];
    uint32_t n_open = 0;
    for (uint32_t i = 0; i < NBD_MAX_CONNS; i++)
        socks_fd[i] = -1;

    socks_fd[0] = tcp_connect(host, port);
    if (socks_fd[0] < 0)
        return 1;
    n_open = 1;

    uint64_t size = 0;
    uint16_t tflags = 0;
    if (nbd_negotiate(socks_fd[0], export_name, &size, &tflags) < 0) {
        close(socks_fd[0]);
        return 1;
    }

    if (test_only) {
        int rc = test_handshake_read0(socks_fd[0], size, tflags);
        close(socks_fd[0]);
        return rc < 0 ? 1 : 0;
    }

    if (req_conns > 1 && !(tflags & NBD_FLAG_CAN_MULTI_CONN)) {
        fprintf(stderr, "nbd-attach: server lacks NBD_FLAG_CAN_MULTI_CONN; falling back to 1 conn\n");
        req_conns = 1;
    }

    for (uint32_t c = 1; c < req_conns; c++) {
        int sfd_extra = tcp_connect(host, port);
        if (sfd_extra < 0)
            break;
        uint64_t esize = 0;
        uint16_t eflags = 0;
        if (nbd_negotiate(sfd_extra, export_name, &esize, &eflags) < 0 || esize != size) {
            close(sfd_extra);
            break;
        }
        socks_fd[n_open++] = sfd_extra;
    }

    struct nl m = {0};
    int fam = nbd_family(&m);
    if (fam < 0) {
        perror("nbd-attach: NBD generic netlink family");
        for (uint32_t c = 0; c < n_open; c++) close(socks_fd[c]);
        return 1;
    }

    uint64_t block = NBD_BLOCK_SIZE;
    uint64_t sflags = (uint64_t)tflags | NBD_FLAG_HAS_FLAGS;
    if (force_ro)
        sflags |= NBD_FLAG_READ_ONLY;

    nl_start(&m, (uint16_t)fam, NBD_CMD_CONNECT, NBD_GENL_VERSION);
    if (have_index)
        nl_attr(&m, NBD_ATTR_INDEX, &req_index, sizeof(req_index));
    nl_attr(&m, NBD_ATTR_SIZE_BYTES, &size, sizeof(size));
    nl_attr(&m, NBD_ATTR_BLOCK_SIZE_BYTES, &block, sizeof(block));
    nl_attr(&m, NBD_ATTR_SERVER_FLAGS, &sflags, sizeof(sflags));
    size_t socks = nl_nest(&m, NBD_ATTR_SOCKETS);
    for (uint32_t c = 0; c < n_open; c++) {
        uint32_t sfd = (uint32_t)socks_fd[c];
        size_t item = nl_nest(&m, NBD_SOCK_ITEM);
        nl_attr(&m, NBD_SOCK_FD, &sfd, sizeof(sfd));
        nl_end(&m, item);
    }
    nl_end(&m, socks);

    if (nl_talk(&m) < 0) {
        perror("nbd-attach: NBD_CMD_CONNECT");
        close(m.fd);
        for (uint32_t c = 0; c < n_open; c++) close(socks_fd[c]);
        return 1;
    }

    struct nlattr *idx_attr = nl_find(&m, NBD_ATTR_INDEX);
    uint32_t bound_idx = idx_attr ? *(uint32_t *)((char *)idx_attr + NLA_HDRLEN) : req_index;
    close(m.fd);
    /* Kernel now holds its own reference to all sockets via NBD_CMD_CONNECT. */
    for (uint32_t c = 0; c < n_open; c++)
        close(socks_fd[c]);

    char sys_path[128];
    char val_buf[32];
    int val_len = snprintf(val_buf, sizeof(val_buf), "%u", max_sectors_kb);
    snprintf(sys_path, sizeof(sys_path), "/sys/block/nbd%u/queue/max_sectors_kb", bound_idx);
    int s = open(sys_path, O_WRONLY | O_CLOEXEC);
    if (s >= 0) {
        if (write(s, val_buf, (size_t)val_len) < 0) {
            /* best-effort queue cap */
        }
        close(s);
    }

    fprintf(stderr, "nbd-attach: connected /dev/nbd%u (%u conn%s, max_sectors_kb=%u)\n",
            bound_idx, n_open, n_open == 1 ? "" : "s", max_sectors_kb);
    printf("/dev/nbd%u\n", bound_idx);
    return 0;
}
CEOF

"$CROSS_CC" -O2 -Wall -Wextra -static -o "$ROOT/sbin/nbd-attach" "$WORK/nbd-attach.c"
if command -v "$CROSS_STRIP" >/dev/null 2>&1; then
    "$CROSS_STRIP" "$ROOT/sbin/nbd-attach"
fi
chmod 0755 "$ROOT/sbin/nbd-attach"

# 3. Extract peripheral firmware into /lib/firmware
if [[ -z "$FIRMWARE_TAR" ]]; then
    for fw_cand in \
        "${SCRIPT_DIR}/peripheral-firmware.tar.gz" \
        "${SCRIPT_DIR}/../phase3/peripheral-firmware.tar.gz" \
        "${SCRIPT_DIR}/../phase2/peripheral-firmware.tar.gz"; do
        if [[ -f "$fw_cand" ]]; then
            FIRMWARE_TAR="$fw_cand"
            break
        fi
    done
fi
if [[ -n "$FIRMWARE_TAR" && -f "$FIRMWARE_TAR" ]]; then
    mkdir -p "$WORK/fw-extract"
    tar -xzf "$FIRMWARE_TAR" -C "$WORK/fw-extract"
    if [[ -d "$WORK/fw-extract/lib/firmware" ]]; then
        cp -a "$WORK/fw-extract/lib/firmware/." "$ROOT/lib/firmware/"
    elif [[ -d "$WORK/fw-extract/usr/lib/firmware" ]]; then
        cp -a "$WORK/fw-extract/usr/lib/firmware/." "$ROOT/lib/firmware/"
    else
        cp -a "$WORK/fw-extract/." "$ROOT/lib/firmware/"
    fi
elif [[ "$ALLOW_MISSING_INPUTS" -ne 1 ]]; then
    echo "error: firmware tarball not found: ${FIRMWARE_TAR:-peripheral-firmware.tar.gz} (pass --firmware or --allow-missing)" >&2
    exit 1
else
    echo "warning: building without peripheral-firmware.tar.gz (--allow-missing)" >&2
fi
# Optional: also embed Phase 5 camera setfiles if already staged in patches/cam-fw/
if [[ -d "${SCRIPT_DIR}/patches/cam-fw" ]]; then
    mkdir -p "$ROOT/lib/firmware/apple"
    for sf in "${SCRIPT_DIR}/patches/cam-fw"/h4isp-setfile-*.bin "${SCRIPT_DIR}/patches/cam-fw"/apple/h4isp-setfile-*.bin; do
        if [[ -f "$sf" ]]; then
            cp -a "$sf" "$ROOT/lib/firmware/apple/"
        fi
    done
fi

# 4. Extract kernel modules into /lib/modules/<krel>
# Automatically embeds all modules when modules.tar.gz <= 8 MiB (or --all-modules),
# otherwise embeds k93a-relevant modules + their full transitive modules.dep closure
# to stay well inside iBoot's 40 MiB 32-bit upload limit and 512 MB RAM budget.
if [[ -f "$MODULES_TAR" ]]; then
    mkdir -p "$WORK/mod-extract"
    tar -xzf "$MODULES_TAR" -C "$WORK/mod-extract"
    MOD_SRC=""
    if [[ -d "$WORK/mod-extract/lib/modules" ]]; then
        MOD_SRC="$WORK/mod-extract/lib/modules"
    elif [[ -d "$WORK/mod-extract/usr/lib/modules" ]]; then
        MOD_SRC="$WORK/mod-extract/usr/lib/modules"
    fi
    if [[ -n "$MOD_SRC" ]]; then
        MOD_TAR_BYTES="$(stat -c%s "$MODULES_TAR")"
        if [[ "$ALL_MODULES" -eq 1 || "$MOD_TAR_BYTES" -le 8388608 ]]; then
            cp -a "$MOD_SRC/." "$ROOT/lib/modules/"
        else
            python3 - "$MOD_SRC" "$ROOT/lib/modules" <<'PYEOF'
import os, shutil, sys
from pathlib import Path

src_base, dst_base = Path(sys.argv[1]), Path(sys.argv[2])
# Core k93a Phase 2 modules + common USB/FS/network/BT/Wi-Fi/touch/sensor helpers
WANT_PREFIXES = (
    "apple-z2", "apple_z2",
    "brcmfmac", "brcmutil", "cfg80211", "mac80211", "rfkill",
    "bluetooth", "hci_uart", "btbcm", "rfcomm", "bnep", "hidp", "ecdh_generic", "ecc",
    "tsl2583", "apple-h4isp", "apple_h4isp", "apple-vxd", "apple_vxd",
    "nbd", "overlay", "ext4", "squashfs", "zram",
    "libcomposite", "u_ether", "usb_f_ncm", "usb_f_ecm", "usb_f_acm", "usb_f_fs",
    "evdev", "uinput",
)

for kdir in sorted(src_base.iterdir()):
    if not kdir.is_dir():
        continue
    out_kdir = dst_base / kdir.name
    out_kdir.mkdir(parents=True, exist_ok=True)
    dep_file = kdir / "modules.dep"
    deps = {}
    if dep_file.is_file():
        for line in dep_file.read_text().splitlines():
            if ":" not in line:
                continue
            mod, rest = line.split(":", 1)
            deps[mod.strip()] = [r.strip() for r in rest.split() if r.strip()]
    selected = set()
    queue = []
    for mod in deps:
        stem = Path(mod).name.split(".", 1)[0]
        if any(stem == p or stem.startswith(p) for p in WANT_PREFIXES):
            queue.append(mod)
    while queue:
        cur = queue.pop()
        if cur in selected:
            continue
        selected.add(cur)
        for d in deps.get(cur, ()):
            if d not in selected:
                queue.append(d)
    for rel in sorted(selected):
        src = kdir / rel
        if src.is_file():
            dst = out_kdir / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
    for meta in kdir.iterdir():
        if meta.is_file() and meta.name.startswith("modules."):
            shutil.copy2(meta, out_kdir / meta.name)
    print(f"Selected {len(selected)} k93a modules + deps for {kdir.name}")
PYEOF
        fi
    fi
elif [[ "$ALLOW_MISSING_INPUTS" -ne 1 ]]; then
    echo "error: modules tarball not found: $MODULES_TAR (pass --allow-missing to build standalone)" >&2
    exit 1
else
    echo "warning: building without modules.tar.gz (--allow-missing)" >&2
fi

# 5. Minimal /etc files
echo "k93a-phase5" > "$ROOT/etc/hostname"
echo "root:x:0:0:root:/root:/bin/sh" > "$ROOT/etc/passwd"
echo "root:x:0:" > "$ROOT/etc/group"
cat > "$ROOT/etc/profile" <<'EOF'
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PS1='[k93a-phase5 \w]# '
EOF

# 6. Configfs USB gadget helper (supports ncm [default] or ecm, + acm serial, + DHCP)
cat > "$ROOT/sbin/k93a-usb-gadget" <<'EOF'
#!/bin/sh
# Bring up composite USB gadget on S5L8942X dwc2:
#   - Network: CDC NCM (default) or CDC ECM (k93a.usb_func=ecm) -> usb0 172.16.42.1/30
#   - Serial:  CDC ACM -> /dev/ttyGS0
#   - DHCP:    udhcpd hands 172.16.42.2 to the attached macOS Monterey / Linux host
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

MODE="${1:-ram}"       # ram (0x4144) or system (0x1014, NBD handoff)
NET_FUNC="${2:-ncm}"   # ncm or ecm
USB_MTU="${3:-1500}"   # default 1500 (safe for macOS Monterey & Linux cdc_ncm)
USB_QMULT="${4:-5}"    # default 5 (qlen=10; 2..16)

mkdir -p /sys/kernel/config /run/orchard
grep -q ' /sys/kernel/config ' /proc/mounts || \
    mount -t configfs -o nosuid,nodev,noexec configfs /sys/kernel/config

if [ "$MODE" = "system" ]; then
    G=/sys/kernel/config/usb_gadget/orchard-system
    PID=0x1014
    PRODUCT="Orchard Linux"
else
    G=/sys/kernel/config/usb_gadget/k93a
    PID=0x4144
    PRODUCT="Orchard k93a Phase 5"
fi

if [ ! -d "$G" ]; then
    board=$(tr '\000' '\n' < /proc/device-tree/compatible 2>/dev/null | head -1)
    board=${board#apple,}
    [ -n "$board" ] || board=k93aap
    boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "00000000-0000-4000-8000-000000000000")

    mkdir "$G"
    echo 0x05ac > "$G/idVendor"
    echo "$PID" > "$G/idProduct"
    echo 0x0200 > "$G/bcdUSB"
    # IAD composite so macOS Monterey & Linux bind CDC NCM/ECM + CDC ACM natively
    echo 0xef > "$G/bDeviceClass"
    echo 0x02 > "$G/bDeviceSubClass"
    echo 0x01 > "$G/bDeviceProtocol"

    mkdir -p "$G/strings/0x409" "$G/configs/c.1/strings/0x409"
    echo "Orchard Linux" > "$G/strings/0x409/manufacturer"
    echo "$PRODUCT" > "$G/strings/0x409/product"
    printf 'BOOT:%s BOARD:%s\n' "$boot_id" "$board" > "$G/strings/0x409/serialnumber"
    echo "USB network ($NET_FUNC) and serial" > "$G/configs/c.1/strings/0x409/configuration"
    echo 500 > "$G/configs/c.1/MaxPower"

    mkdir "$G/functions/${NET_FUNC}.usb0" "$G/functions/acm.usb0"
    # Deterministic locally-administered MACs so hosts reuse one interface
    echo "02:93:0a:00:00:01" > "$G/functions/${NET_FUNC}.usb0/host_addr"
    echo "02:93:0a:00:00:02" > "$G/functions/${NET_FUNC}.usb0/dev_addr"
    # Configure NCM wMaxSegmentSize BEFORE binding UDC (f_ncm.c hard limit: 8000 B -> max MTU 7986).
    # Default stays 1514 (MTU 1500) for full macOS Monterey & Linux cdc_ncm compatibility.
    if [ "$NET_FUNC" = "ncm" ] && [ -n "$USB_MTU" ] && [ "$USB_MTU" -gt 1500 ] 2>/dev/null; then
        SEG_SZ=$((USB_MTU + 14))
        if [ "$SEG_SZ" -gt 8000 ]; then
            echo "k93a-usb-gadget: clamping ncm max_segment_size $SEG_SZ -> 8000 (max MTU 7986)" >&2
            SEG_SZ=8000
            USB_MTU=7986
        fi
        if [ -w "$G/functions/ncm.usb0/max_segment_size" ]; then
            echo "$SEG_SZ" > "$G/functions/ncm.usb0/max_segment_size" 2>/dev/null || \
                echo "k93a-usb-gadget: warning: failed to set ncm max_segment_size=$SEG_SZ" >&2
        fi
    fi
    if [ -n "$USB_QMULT" ] && [ -w "$G/functions/${NET_FUNC}.usb0/qmult" ]; then
        echo "$USB_QMULT" > "$G/functions/${NET_FUNC}.usb0/qmult" 2>/dev/null || true
    fi
    ln -s "$G/functions/${NET_FUNC}.usb0" "$G/configs/c.1/${NET_FUNC}.usb0"
    ln -s "$G/functions/acm.usb0" "$G/configs/c.1/acm.usb0"

    udc=""
    i=0
    while [ "$i" -lt 30 ]; do
        for u in /sys/class/udc/*; do
            [ -e "$u" ] && { udc="${u##*/}"; break; }
        done
        [ -n "$udc" ] && break
        sleep 0.2
        i=$((i + 1))
    done
    [ -n "$udc" ] || { echo "k93a-usb-gadget: no UDC found" >&2; exit 1; }
    printf '%s\n' "$udc" > "$G/UDC"
fi

# Wait briefly for usb0 netdev to appear
i=0
while [ ! -d /sys/class/net/usb0 ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done

if [ -d /sys/class/net/usb0 ]; then
    if [ -n "$USB_MTU" ] && [ "$USB_MTU" != "1500" ]; then
        ip link set dev usb0 mtu "$USB_MTU" 2>/dev/null || \
            echo "k93a-usb-gadget: warning: failed to set usb0 mtu=$USB_MTU; keeping default" >&2
    fi
    ip address show dev usb0 | grep -q '172\.16\.42\.1/' || \
        ip address add 172.16.42.1/30 dev usb0
    ip link set usb0 up
    cat > /run/orchard/udhcpd.conf <<'UDEOF'
start 172.16.42.2
end 172.16.42.2
interface usb0
lease_file /run/orchard/udhcpd.leases
pidfile /run/orchard/udhcpd.pid
option subnet 255.255.255.252
UDEOF
    # Phase 5: advertise DHCP Option 26 (interface MTU) whenever USB_MTU > 1500
    # so Linux NetworkManager auto-configures host CDC NCM MTU with zero sudo.
    ACTUAL_USB_MTU="$(cat /sys/class/net/usb0/mtu 2>/dev/null || echo "$USB_MTU")"
    if [ -n "$ACTUAL_USB_MTU" ] && [ "$ACTUAL_USB_MTU" -gt 1500 ] 2>/dev/null; then
        printf 'option mtu %s\n' "$ACTUAL_USB_MTU" >> /run/orchard/udhcpd.conf
        echo "k93a-usb-gadget: DHCP Option 26 enabled (option mtu $ACTUAL_USB_MTU)"
    fi
    touch /run/orchard/udhcpd.leases
    udhcpd /run/orchard/udhcpd.conf 2>/dev/null || true
fi
EOF
chmod 0755 "$ROOT/sbin/k93a-usb-gadget"

# 7. Phase 2 diagnostic & hardware verification script (/usr/bin/k93a-verify)
cat > "$ROOT/usr/bin/k93a-verify" <<'EOF'
#!/bin/sh
# Phase 2 RAM-only hardware verification for Apple iPad2,4 (K93aAP / k93a).
# Usage: k93a-verify [all|storage|gpu|touch|wifi|bt|display|audio|power|sensors|dmesg]
# Writes /run/k93a-verify.txt and /run/dmesg.txt (served over USB HTTP at http://172.16.42.1:8080/).
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
REPORT=/run/k93a-verify.txt

say() { echo "$*" | tee -a "$REPORT"; }
section() { say ""; say "=== $* ==="; }
res() { say "[$1] $2"; }

check_system() {
    section "System"
    say "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"
    say "kernel: $(uname -a)"
    say "model: $(tr -d '\000' < /proc/device-tree/model 2>/dev/null || echo unknown)"
    say "compatible: $(tr '\000' ' ' < /proc/device-tree/compatible 2>/dev/null || echo unknown)"
    say "cpus: $(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 0)"
    say "memory: $(awk '/^MemTotal:|^MemAvailable:/ {printf "%s %s %s  ", $1, $2, $3} END {print ""}' /proc/meminfo)"
    say "cmdline: $(cat /proc/cmdline)"
    say "firmware files:"
    find /lib/firmware -type f 2>/dev/null | sort | sed 's/^/  /' | tee -a "$REPORT"
    say "loaded modules:"
    lsmod 2>/dev/null | sed 's/^/  /' | tee -a "$REPORT"
}

check_storage() {
    section "Storage / Zero-Flash-Write Safety"
    blocks=$(ls /sys/class/block 2>/dev/null | tr '\n' ' ')
    say "  /sys/class/block: ${blocks:-none}"
    bad_blk=$(ls /sys/class/block 2>/dev/null | grep -iE 'applesftl|nand|mtd|mmcblk|nvme|asp' || true)
    bad_mtd=$(ls /dev/mtd* 2>/dev/null || true)
    nand_dt=$(find /proc/device-tree -maxdepth 3 -iname '*nand*' -o -iname '*flash-controller*' 2>/dev/null || true)
    if [ -z "$bad_blk" ] && [ -z "$bad_mtd" ]; then
        res PASS "No internal NAND/MTD/applesftl block devices exposed (zero flash writes guaranteed)"
    else
        res FAIL "Unexpected storage nodes exposed: blk='${bad_blk}' mtd='${bad_mtd}'"
    fi
    if [ -n "$nand_dt" ]; then
        say "  note: DT paths matching nand/flash: $nand_dt"
    else
        res PASS "No enabled NAND/flash-controller DT nodes"
    fi
}

check_gpu() {
    section "SGX543MP2 GPU (apple-sgx)"
    say "  /dev/dri: $(ls /dev/dri 2>/dev/null | tr '\n' ' ')"
    for c in /sys/class/drm/card* /sys/class/drm/renderD*; do
        [ -e "$c" ] || continue
        drv=$(basename "$(readlink -f "$c/device/driver" 2>/dev/null)" 2>/dev/null || echo none)
        say "  ${c##*/}: driver=$drv"
    done
    if [ -f /lib/firmware/apple/sgx543.fw ]; then
        res PASS "Firmware present: /lib/firmware/apple/sgx543.fw ($(wc -c < /lib/firmware/apple/sgx543.fw) bytes)"
    else
        res FAIL "Missing /lib/firmware/apple/sgx543.fw"
    fi
    dmesg | grep -iE 'apple-sgx|sgx543|drm' | sed 's/^/  /' | tee -a "$REPORT"
    if dmesg | grep -qiE 'apple-sgx.*(Direct firmware load.*failed|microkernel did not start|no apple/sgx543\.fw)'; then
        res FAIL "apple-sgx reported firmware/microkernel error in dmesg"
    elif ls /dev/dri/renderD* >/dev/null 2>&1 && dmesg | grep -qi 'Initialized apple_sgx'; then
        res PASS "apple-sgx initialized with render node and no firmware load error"
    else
        res WARN "apple-sgx status inconclusive; inspect dmesg lines above"
    fi
}

check_touch() {
    section "Touchscreen (apple_z2 / SPI1)"
    modprobe -q apple_z2 2>/dev/null || modprobe -q apple-z2 2>/dev/null || true
    sleep 1
    mt_fw=$(ls /lib/firmware/*.mtprops 2>/dev/null | tr '\n' ' ')
    say "  mtprops firmware: ${mt_fw:-none}"
    say "  input devices:"
    for ev in /sys/class/input/event*; do
        [ -e "$ev/device/name" ] || continue
        say "    /dev/input/${ev##*/}: $(cat "$ev/device/name" 2>/dev/null)"
    done
    dmesg | grep -iE 'apple[-_]z2|z2[-_]multitouch|spi-s5l8940x|mtprops|touch' | sed 's/^/  /' | tee -a "$REPORT"
    touch_ev=$(grep -l -iE 'touch|z2|multitouch' /sys/class/input/event*/device/name 2>/dev/null | head -1 | sed 's|/device/name$||; s|.*/||')
    if [ -n "$touch_ev" ]; then
        res PASS "Touch input registered at /dev/input/$touch_ev"
    else
        res WARN "No touch /dev/input/event* registered yet (check apple-z2 dmesg above)"
    fi
}

watch_touch() {
    check_touch
    touch_ev=$(grep -l -iE 'touch|z2|multitouch' /sys/class/input/event*/device/name 2>/dev/null | head -1 | sed 's|/device/name$||; s|.*/||')
    if [ -z "$touch_ev" ]; then
        echo "No touch event device to sample."
        return 1
    fi
    echo "Touch and drag on the iPad screen for 20 seconds..."
    rm -f /run/touch-events.bin /run/touch-events.txt
    timeout 20 dd if="/dev/input/$touch_ev" of=/run/touch-events.bin bs=16 2>/dev/null || true
    bytes=$(wc -c < /run/touch-events.bin 2>/dev/null || echo 0)
    # 32-bit ARM input_event is 16 bytes (timeval 8B + type 2B + code 2B + value 4B)
    events=$((bytes / 16))
    hexdump -v -e '16/1 "%02x " "\n"' /run/touch-events.bin | head -n 64 > /run/touch-events.txt 2>/dev/null || true
    if [ "$events" -gt 0 ]; then
        res PASS "Captured $events touch input_event records from /dev/input/$touch_ev (/run/touch-events.txt)"
    else
        res FAIL "Captured 0 touch events in 20 s from /dev/input/$touch_ev"
    fi
}

check_wifi() {
    section "Wi-Fi (BCM43291 SDIO / brcmfmac)"
    modprobe -q brcmfmac 2>/dev/null || true
    i=0
    while ! ls /sys/class/net 2>/dev/null | grep -q '^wlan' && [ "$i" -lt 10 ]; do
        sleep 1
        i=$((i + 1))
    done
    say "  brcm firmware: $(ls /lib/firmware/brcm/brcmfmac* 2>/dev/null | tr '\n' ' ')"
    say "  net interfaces: $(ls /sys/class/net 2>/dev/null | tr '\n' ' ')"
    dmesg | grep -iE 'brcmf|sdhci|mmc0' | sed 's/^/  /' | tee -a "$REPORT"
    wlan=$(ls /sys/class/net 2>/dev/null | grep -m1 '^wlan' || true)
    if [ -n "$wlan" ]; then
        ip link set "$wlan" up 2>/dev/null || true
        res PASS "Wi-Fi interface $wlan registered and brought UP"
        ip -brief link show "$wlan" 2>/dev/null | sed 's/^/  /' | tee -a "$REPORT"
    else
        res WARN "No wlan* interface appeared (check brcmfmac/mmc0 dmesg above)"
    fi
}

check_bt() {
    section "Bluetooth (BCM4329C0 UART3 / hci_uart)"
    modprobe -q bluetooth 2>/dev/null || true
    modprobe -q btbcm 2>/dev/null || true
    modprobe -q hci_uart 2>/dev/null || true
    i=0
    while ! ls /sys/class/bluetooth/hci* >/dev/null 2>&1 && [ "$i" -lt 10 ]; do
        sleep 1
        i=$((i + 1))
    done
    say "  hcd firmware: $(ls /lib/firmware/brcm/*.hcd 2>/dev/null | tr '\n' ' ')"
    say "  UART3 serial: $(ls /dev/ttySAC* /sys/bus/serial/devices/* 2>/dev/null | tr '\n' ' ')"
    dmesg | grep -iE 'ttySAC|hci[0-9]|hci_uart|btbcm|bluetooth|BCM4329' | \
        sed -E 's/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/xx:xx:xx:xx:xx:xx/g; s/^/  /' | tee -a "$REPORT"
    if ls /sys/class/bluetooth/hci* >/dev/null 2>&1; then
        res PASS "Bluetooth controller registered: $(ls /sys/class/bluetooth | tr '\n' ' ')"
    else
        res WARN "No /sys/class/bluetooth/hci* registered yet (check ttySAC3/hci_uart dmesg above)"
    fi
}

check_misc() {
    section "Display, Audio, Power & Sensors"
    say "  fb0: $( [ -e /dev/fb0 ] && echo present || echo absent )"
    for bl in /sys/class/backlight/*; do
        [ -e "$bl/brightness" ] && say "  backlight ${bl##*/}: $(cat "$bl/brightness")/$(cat "$bl/max_brightness")"
    done
    say "  ALSA cards:"
    cat /proc/asound/cards 2>/dev/null | sed 's/^/    /' | tee -a "$REPORT"
    for ps in /sys/class/power_supply/*; do
        [ -d "$ps" ] || continue
        say "  power ${ps##*/}: type=$(cat "$ps/type" 2>/dev/null) status=$(cat "$ps/status" 2>/dev/null) cap=$(cat "$ps/capacity" 2>/dev/null) mV=$(( $(cat "$ps/voltage_now" 2>/dev/null || echo 0) / 1000 )) uA=$(cat "$ps/current_now" 2>/dev/null)"
    done
    for iio in /sys/bus/iio/devices/iio:device*; do
        [ -e "$iio/name" ] && say "  IIO ${iio##*/}: $(cat "$iio/name")"
    done
    say "  USB net:"
    ip -4 -brief addr show dev usb0 2>/dev/null | sed 's/^/    /' | tee -a "$REPORT"
}

save_dmesg() {
    dmesg > /run/dmesg.txt
    section "Kernel Log Summary"
    bad=$(grep -iE 'WARNING:|BUG:|Oops|Unable to handle|hung_task|soft lockup|I/O error' /run/dmesg.txt || true)
    if [ -z "$bad" ]; then
        res PASS "No kernel WARNING/BUG/Oops/I/O errors in dmesg"
    else
        res WARN "Notable kernel log entries:"
        echo "$bad" | head -n 20 | sed 's/^/  /' | tee -a "$REPORT"
    fi
    say ""
    say "Saved: /run/k93a-verify.txt and /run/dmesg.txt (HTTP: http://172.16.42.1:8080/)"
}

case "${1:-all}" in
    all)
        : > "$REPORT"
        check_system
        check_storage
        check_gpu
        check_touch
        check_wifi
        check_bt
        check_misc
        save_dmesg
        ;;
    storage) check_storage ;;
    gpu) check_gpu ;;
    touch) watch_touch ;;
    wifi) check_wifi ;;
    bt|bluetooth) check_bt ;;
    display|audio|power|sensors) check_misc ;;
    dmesg) dmesg > /run/dmesg.txt; cat /run/dmesg.txt ;;
    *) echo "Usage: k93a-verify [all|storage|gpu|touch|wifi|bt|display|audio|power|sensors|dmesg]"; exit 2 ;;
esac
EOF
chmod 0755 "$ROOT/usr/bin/k93a-verify"

# 8. PID 1 /init (RAM diagnostic mode by default; opt-in USB-NBD Omarchy A root handoff)
cat > "$ROOT/init" <<'EOF'
#!/bin/busybox sh
# Phase 5 RAM-only initramfs for Apple iPad2,4 (K93aAP / k93a).
# Default: RAM-only hardware verification + USB gadget (NCM/ECM + ACM serial + HTTP logs).
# Opt-in:  nbdroot=<host>:<port> switches root to Omarchy A (armv7h) over USB-NBD with ZERO flash writes.
# Modes:
#   nbdmode=ro-overlay   (default) mount /dev/nbd0 ro,noload + 192M tmpfs overlayfs upper
#   nbdmode=cow-persist  mount /dev/nbd0 rw over host sparse COW overlay (base image immutable; ZERO iPad NAND writes)
#   nbdmode=rw           mount /dev/nbd0 rw directly to host image ONLY (ZERO iPad NAND writes)
# Tunables:
#   nbdra=<kb>       read_ahead_kb (default 256; matches max_sectors_kb=256, prevents 512MB RAM thrash)
#   nbdqd=<n>        nr_requests queue depth (default 64; prevents deep bufferbloat)
#   nbdconns=<1..4>  NBD TCP connections (default 2 for ro-overlay, 1 for cow-persist/rw; auto-fallback to 1)
#   nbdmtu=<bytes>   usb0 MTU (default 1500 safe universal; >1500 sends DHCP Option 26; ncm max 7986)
#   nbdqmult=<2..16> USB gadget request qmult (default 5 -> qlen=10)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
cd /

/bin/busybox --install -s /bin
mount -t proc -o nosuid,nodev,noexec proc /proc
mount -t sysfs -o nosuid,nodev,noexec sysfs /sys
mount -t devtmpfs -o mode=0755,nosuid devtmpfs /dev 2>/dev/null || true
mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs /run
mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /tmp
mkdir -p /dev/pts /run/orchard /mnt/lower /mnt/rw /newroot
mount -t devpts -o mode=0620,ptmxmode=0666 devpts /dev/pts

exec </dev/console >/dev/console 2>&1
echo /bin/modprobe > /proc/sys/kernel/modprobe 2>/dev/null || true

# Parse kernel command line
USB_FUNC="ncm"
NBD_ROOT=""
NBD_EXPORT="omarchy"
NBD_MODE="ro-overlay"
NBD_PART=""
NBD_TIMEOUT="120"
NBD_INJECT="1"
NBD_RA_KB="256"
NBD_QD="64"
NBD_MAX_SECTORS_KB="256"
NBD_CONNS=""
NBD_MTU="1500"
NBD_QMULT="5"
NEXT_INIT="/sbin/init"

for arg in $(cat /proc/cmdline); do
    case "$arg" in
        k93a.usb_func=*) USB_FUNC="${arg#k93a.usb_func=}" ;;
        nbdroot=*)       NBD_ROOT="${arg#nbdroot=}" ;;
        nbdexport=*)     NBD_EXPORT="${arg#nbdexport=}" ;;
        nbdmode=*)       NBD_MODE="${arg#nbdmode=}" ;;
        nbdpart=*)       NBD_PART="${arg#nbdpart=}" ;;
        nbdtimeout=*)    NBD_TIMEOUT="${arg#nbdtimeout=}" ;;
        nbdinject=*)     NBD_INJECT="${arg#nbdinject=}" ;;
        nbdra=*)         NBD_RA_KB="${arg#nbdra=}" ;;
        nbdqd=*)         NBD_QD="${arg#nbdqd=}" ;;
        nbdmaxsec=*)     NBD_MAX_SECTORS_KB="${arg#nbdmaxsec=}" ;;
        nbdconns=*)      NBD_CONNS="${arg#nbdconns=}" ;;
        nbdmtu=*)        NBD_MTU="${arg#nbdmtu=}" ;;
        nbdqmult=*)      NBD_QMULT="${arg#nbdqmult=}" ;;
        init=*)          NEXT_INIT="${arg#init=}" ;;
    esac
done

# Validate numeric tunables safely (never break boot on malformed bootarg)
case "$NBD_RA_KB" in
    ''|*[!0-9]*) NBD_RA_KB="256" ;;
esac
case "$NBD_QD" in
    ''|*[!0-9]*) NBD_QD="64" ;;
    *)
        if [ "$NBD_QD" -lt 4 ] || [ "$NBD_QD" -gt 256 ]; then
            NBD_QD="64"
        fi
        ;;
esac
case "$NBD_MAX_SECTORS_KB" in
    ''|*[!0-9]*) NBD_MAX_SECTORS_KB="256" ;;
    *)
        if [ "$NBD_MAX_SECTORS_KB" -lt 4 ] || [ "$NBD_MAX_SECTORS_KB" -gt 1024 ]; then
            NBD_MAX_SECTORS_KB="256"
        fi
        ;;
esac
if [ -z "$NBD_CONNS" ]; then
    if [ "$NBD_MODE" = "rw" ] || [ "$NBD_MODE" = "cow-persist" ]; then
        NBD_CONNS="1"
    else
        NBD_CONNS="2"
    fi
fi
case "$NBD_CONNS" in
    ''|*[!0-9]*) NBD_CONNS="1" ;;
    *)
        if [ "$NBD_CONNS" -lt 1 ] || [ "$NBD_CONNS" -gt 4 ]; then
            NBD_CONNS="2"
        fi
        ;;
esac
case "$NBD_QMULT" in
    ''|*[!0-9]*) NBD_QMULT="5" ;;
    *)
        if [ "$NBD_QMULT" -lt 2 ] || [ "$NBD_QMULT" -gt 16 ]; then
            NBD_QMULT="5"
        fi
        ;;
esac
case "$NBD_MTU" in
    ''|*[!0-9]*) NBD_MTU="1500" ;;
    *)
        if [ "$NBD_MTU" -lt 576 ]; then
            NBD_MTU="1500"
        elif [ "$USB_FUNC" = "ncm" ] && [ "$NBD_MTU" -gt 7986 ]; then
            echo "k93a-phase5: nbdmtu=$NBD_MTU exceeds f_ncm limit (8000-14); clamping to 7986"
            NBD_MTU="7986"
        elif [ "$NBD_MTU" -gt 15412 ]; then
            NBD_MTU="1500"
        fi
        ;;
esac

rescue_shell() {
    echo ""
    echo "k93a-phase5 rescue: $*"
    echo "Dropping to interactive shell on /dev/ttyGS0 and /dev/console (RAM-only, zero flash writes)."
    dmesg > /run/dmesg.txt 2>/dev/null || true
    httpd -p 172.16.42.1:8080 -h /run 2>/dev/null || true
    if [ -c /dev/ttyGS0 ]; then
        (
            while :; do
                setsid -c sh -i </dev/ttyGS0 >/dev/ttyGS0 2>&1 || true
                sleep 1
            done
        ) &
    fi
    while :; do
        setsid -c sh -i </dev/console >/dev/console 2>&1 || sh -i
        sleep 1
    done
}

coldplug_modules() {
    for mod in apple_z2 brcmfmac bluetooth btbcm hci_uart tsl2583; do
        modprobe -q "$mod" 2>/dev/null || true
    done
    for alias in /sys/bus/*/devices/*/modalias; do
        [ -r "$alias" ] && modprobe -qb "$(cat "$alias")" 2>/dev/null || true
    done
}

# ==============================================================================
# MODE B: USB-NBD Root Handoff (Omarchy A armv7h desktop GUI, ZERO flash writes)
# ==============================================================================
if [ -n "$NBD_ROOT" ]; then
    echo "k93a-phase5: USB-NBD boot mode (target=${NBD_ROOT}, export=${NBD_EXPORT}, mode=${NBD_MODE}, mtu=${NBD_MTU}, ra=${NBD_RA_KB}KB, qd=${NBD_QD}, conns=${NBD_CONNS}, qmult=${NBD_QMULT})"
    /sbin/k93a-usb-gadget system "$USB_FUNC" "$NBD_MTU" "$NBD_QMULT" || rescue_shell "USB gadget setup failed"

    # Low-latency USB-NBD TCP defaults before connecting NBD sockets
    echo 0 > /proc/sys/net/ipv4/tcp_autocorking 2>/dev/null || true

    NBD_HOST="${NBD_ROOT%:*}"
    NBD_PORT="${NBD_ROOT##*:}"
    [ -n "$NBD_HOST" ] && [ -n "$NBD_PORT" ] && [ "$NBD_HOST" != "$NBD_PORT" ] || \
        rescue_shell "Invalid nbdroot=$NBD_ROOT (expected host:port, e.g. 172.16.42.2:10809)"

    RO_FLAG="--ro"
    if [ "$NBD_MODE" = "rw" ] || [ "$NBD_MODE" = "cow-persist" ]; then
        RO_FLAG=""
    fi

    echo "k93a-phase5: waiting up to ${NBD_TIMEOUT}s for host NBD server at ${NBD_HOST}:${NBD_PORT} (usb0=172.16.42.1/30)..."
    NBD_DEV=""
    t=0
    while [ "$t" -lt "$NBD_TIMEOUT" ]; do
        if NBD_DEV=$(/sbin/nbd-attach "$NBD_HOST" "$NBD_PORT" "$NBD_EXPORT" $RO_FLAG --index 0 --conns "$NBD_CONNS" --max-sectors-kb "$NBD_MAX_SECTORS_KB" 2>/run/nbd-attach.err); then
            break
        fi
        if [ $((t % 10)) -eq 0 ]; then
            echo "k93a-phase5: still waiting for ${NBD_HOST}:${NBD_PORT} (${t}s/${NBD_TIMEOUT}s)..."
        fi
        sleep 1
        t=$((t + 1))
    done
    [ -n "$NBD_DEV" ] && [ -b "$NBD_DEV" ] || \
        rescue_shell "Failed to attach NBD ${NBD_HOST}:${NBD_PORT} (${NBD_EXPORT}): $(cat /run/nbd-attach.err 2>/dev/null)"

    echo "k93a-phase5: attached $NBD_DEV ($(cat /run/nbd-attach.err 2>/dev/null | tr '\n' ' '))"
    # Phase 5 USB-NBD block queue tuning (bypass scheduler overhead, cap RA & queue depth to avoid 512MB RAM thrash)
    NBD_NAME="${NBD_DEV##*/}"
    NBD_Q="/sys/block/${NBD_NAME}/queue"
    NBD_SCHED_APPLIED="unknown"
    if [ -w "${NBD_Q}/scheduler" ]; then
        if echo none > "${NBD_Q}/scheduler" 2>/dev/null; then
            NBD_SCHED_APPLIED="none"
        else
            NBD_SCHED_APPLIED="$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' "${NBD_Q}/scheduler" 2>/dev/null || echo unknown)"
        fi
    elif [ -r "${NBD_Q}/scheduler" ]; then
        NBD_SCHED_APPLIED="$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' "${NBD_Q}/scheduler" 2>/dev/null || echo unknown)"
    fi

    NBD_RA_APPLIED="$NBD_RA_KB"
    if [ -w "${NBD_Q}/read_ahead_kb" ]; then
        echo "$NBD_RA_KB" > "${NBD_Q}/read_ahead_kb" 2>/dev/null || true
        NBD_RA_APPLIED="$(cat "${NBD_Q}/read_ahead_kb" 2>/dev/null || echo "$NBD_RA_KB")"
    fi

    NBD_QD_APPLIED="$NBD_QD"
    if [ -w "${NBD_Q}/nr_requests" ]; then
        echo "$NBD_QD" > "${NBD_Q}/nr_requests" 2>/dev/null || true
        NBD_QD_APPLIED="$(cat "${NBD_Q}/nr_requests" 2>/dev/null || echo "$NBD_QD")"
    fi
    if [ -w "${NBD_Q}/add_random" ]; then
        echo 0 > "${NBD_Q}/add_random" 2>/dev/null || true
    fi

    ACTUAL_MTU="$(cat /sys/class/net/usb0/mtu 2>/dev/null || echo "$NBD_MTU")"
    echo "k93a-phase5: tuned ${NBD_NAME} (scheduler=${NBD_SCHED_APPLIED}, read_ahead_kb=${NBD_RA_APPLIED}, nr_requests=${NBD_QD_APPLIED}, conns=${NBD_CONNS}, usb0_mtu=${ACTUAL_MTU})"

    # Trigger partition scan if a partition number was requested
    TARGET_DEV="$NBD_DEV"
    if [ -n "$NBD_PART" ]; then
        : < "$NBD_DEV" 2>/dev/null || true
        sleep 1
        TARGET_DEV="${NBD_DEV}p${NBD_PART}"
        [ -b "$TARGET_DEV" ] || rescue_shell "Requested partition $TARGET_DEV not found"
    fi

    # Write USB-NBD root marker on /run tmpfs (preserved across switch_root via mount --move /run /newroot/run)
    NBD_RO="1"
    if [ "$NBD_MODE" = "rw" ] || [ "$NBD_MODE" = "cow-persist" ]; then
        NBD_RO="0"
    fi
    cat > /run/k93a-nbd-root <<MKEOF
NBD_DEV=${NBD_DEV}
NBD_TARGET_DEV=${TARGET_DEV}
NBD_HOST=${NBD_HOST}
NBD_PORT=${NBD_PORT}
NBD_EXPORT=${NBD_EXPORT}
NBD_MODE=${NBD_MODE}
NBD_RO=${NBD_RO}
NBD_MTU=${ACTUAL_MTU}
NBD_RA_KB=${NBD_RA_APPLIED}
NBD_QD=${NBD_QD_APPLIED}
NBD_CONNS=${NBD_CONNS}
NBD_QMULT=${NBD_QMULT}
NBD_SCHED=${NBD_SCHED_APPLIED}
MKEOF
    chmod 0644 /run/k93a-nbd-root

    if [ "$NBD_MODE" = "cow-persist" ]; then
        echo "k93a-phase5: mounting $TARGET_DEV read-write over host COW overlay (base image immutable; zero iPad flash writes)"
        mount -t ext4 -o rw,noatime "$TARGET_DEV" /newroot || rescue_shell "mount cow-persist $TARGET_DEV failed"
    elif [ "$NBD_MODE" = "rw" ]; then
        echo "k93a-phase5: mounting $TARGET_DEV read-write (host image only; zero iPad flash writes)"
        mount -t ext4 -o rw,noatime "$TARGET_DEV" /newroot || rescue_shell "mount rw $TARGET_DEV failed"
    else
        echo "k93a-phase5: mounting $TARGET_DEV read-only (ro,noload) + tmpfs overlayfs upper"
        mount -t ext4 -o ro,noload "$TARGET_DEV" /mnt/lower || rescue_shell "mount ro $TARGET_DEV failed"
        # Cap tmpfs overlay upper at 192M so 512 MB RAM iPad2,4 keeps headroom for desktop + zram
        mount -t tmpfs -o mode=0755,size=192M tmpfs /mnt/rw || rescue_shell "mount tmpfs overlay failed"
        mkdir -p /mnt/rw/upper /mnt/rw/work
        mount -t overlay overlay -o lowerdir=/mnt/lower,upperdir=/mnt/rw/upper,workdir=/mnt/rw/work /newroot || \
            rescue_shell "mount overlayfs failed"
    fi

    # Automatically supply Phase 5 kernel modules + missing peripheral firmware into live root
    if [ "$NBD_INJECT" = "1" ]; then
        krel=$(uname -r)
        if [ -d "/lib/modules/$krel" ] && [ ! -d "/newroot/usr/lib/modules/$krel" ]; then
            echo "k93a-phase5: injecting /lib/modules/$krel into live root"
            mkdir -p "/newroot/usr/lib/modules"
            cp -a "/lib/modules/$krel" "/newroot/usr/lib/modules/$krel"
        fi
        if [ -d /lib/firmware ] && [ -n "$(ls -A /lib/firmware 2>/dev/null)" ]; then
            mkdir -p /newroot/usr/lib/firmware
            (
                cd /lib/firmware
                find . -type f | while IFS= read -r f; do
                    f="${f#./}"
                    if [ ! -e "/newroot/usr/lib/firmware/$f" ]; then
                        mkdir -p "/newroot/usr/lib/firmware/$(dirname "$f")"
                        cp -a "/lib/firmware/$f" "/newroot/usr/lib/firmware/$f"
                        echo "k93a-phase5: injected missing firmware /usr/lib/firmware/$f"
                    fi
                done
            )
        fi
        # Ensure NetworkManager never touches usb0 (which carries the NBD root!)
        mkdir -p /newroot/etc/NetworkManager/conf.d
        if [ ! -f /newroot/etc/NetworkManager/conf.d/60-orchard-usb.conf ]; then
            printf '[keyfile]\nunmanaged-devices=interface-name:usb0\n' \
                > /newroot/etc/NetworkManager/conf.d/60-orchard-usb.conf
        fi
        # Fresh unmodified Omarchy A rootfs has no /etc/pam.d/omarchy-lock-password until
        # installer runs; without it Labwc's startup cover stays black. Supply a temporary
        # RAM-only permit rule so any PIN unlocks the live NBD test desktop.
        if [ -d /newroot/etc/pam.d ] && [ ! -f /newroot/etc/pam.d/omarchy-lock-password ]; then
            echo "k93a-phase5: installing temporary RAM-only PIN PAM rule for live NBD desktop"
            cat > /newroot/etc/pam.d/omarchy-lock-password <<'PAMEOF'
#%PAM-1.0
# Temporary live USB-NBD test rule (RAM overlay only): any PIN unlocks session.
auth     required pam_permit.so
account  required pam_permit.so
PAMEOF
            [ -f /newroot/etc/pam.d/greetd ] || \
                cp /newroot/etc/pam.d/omarchy-lock-password /newroot/etc/pam.d/greetd
        fi
    fi

    [ -x "/newroot$NEXT_INIT" ] || [ -L "/newroot$NEXT_INIT" ] || \
        rescue_shell "Root filesystem has no executable $NEXT_INIT"

    # Stop initramfs udhcpd cleanly (Omarchy A orchard-usb-network.service preserves usb0 IP and restarts udhcpd)
    if [ -f /run/orchard/udhcpd.pid ]; then
        kill "$(cat /run/orchard/udhcpd.pid)" 2>/dev/null || true
    fi

    echo "k93a-phase5: switching root to $NEXT_INIT over USB-NBD..."
    for d in dev proc sys run; do
        mkdir -p "/newroot/$d"
        mount --move "/$d" "/newroot/$d" || echo "k93a-phase5: warning: mount --move /$d -> /newroot/$d failed"
    done
    exec switch_root /newroot "$NEXT_INIT"
    rescue_shell "switch_root failed"
fi

# ==============================================================================
# MODE A (DEFAULT): Phase 5 RAM-Only Hardware Verification Shell
# ==============================================================================
echo "=================================================================="
echo " Apple iPad2,4 (k93a) Phase 5 RAM-Only Verification Environment"
echo " ZERO internal flash writes | USB: 172.16.42.1/30 + /dev/ttyGS0"
echo "=================================================================="

/sbin/k93a-usb-gadget ram "$USB_FUNC" || echo "k93a-phase5: WARNING: USB gadget setup failed"

# Serve /run/k93a-verify.txt and /run/dmesg.txt over USB HTTP
httpd -p 172.16.42.1:8080 -h /run 2>/dev/null || true

# Load modules and run auto-probe in background so serial shell comes up immediately
(
    coldplug_modules
    sleep 2
    /usr/bin/k93a-verify all >/dev/null 2>&1 || true
    echo ""
    echo "k93a-phase5: auto-probe finished -> /run/k93a-verify.txt (http://172.16.42.1:8080/k93a-verify.txt)"
) &

# Spawn persistent interactive root shell on USB ACM serial (/dev/ttyGS0)
(
    while :; do
        if [ -c /dev/ttyGS0 ]; then
            setsid -c sh -i </dev/ttyGS0 >/dev/ttyGS0 2>&1 || true
        fi
        sleep 1
    done
) &

# Keep console shell alive on framebuffer/serial console
while :; do
    setsid -c sh -i </dev/console >/dev/console 2>&1 || sh -i
    sleep 1
done
EOF
chmod 0755 "$ROOT/init"

# 9. Pack deterministic newc/gzip initramfs and self-verify ELF architecture + cpio integrity
python3 - "$ROOT" "$OUTPUT_CPIO" <<'PYEOF'
import gzip
import os
import stat
import struct
import sys
from pathlib import Path

root = Path(sys.argv[1])
output = Path(sys.argv[2])

def mode_norm(path: Path) -> int:
    return path.stat().st_mode & 0o755

def check_armhf_elf(path: Path, data: bytes) -> None:
    if len(data) < 52 or data[:4] != b"\x7fELF":
        return
    # Verify ELF32 little-endian ARM EABI5 hard-float (class=1, data=1, machine=40)
    if data[4] != 1 or data[5] != 1:
        raise SystemExit(f"ELF arch error: {path} is not 32-bit little-endian ELF")
    e_type, e_machine, e_version = struct.unpack_from("<HHI", data, 16)
    e_flags = struct.unpack_from("<I", data, 36)[0]
    if e_machine != 40 or e_version != 1:
        raise SystemExit(f"ELF arch error: {path} has e_machine={e_machine} (expected ARM=40)")
    if (e_flags >> 24) != 5:
        raise SystemExit(f"ELF arch error: {path} is not ARM EABI5 (flags=0x{e_flags:x})")
    # Executables (ET_EXEC=2, ET_DYN=3) must be hard-float; relocatable .ko (ET_REL=1) exempt from EF_ARM_ABI_FLOAT_HARD
    if e_type in (2, 3) and (not (e_flags & 0x400) or (e_flags & 0x200)):
        raise SystemExit(f"ELF arch error: {path} is not hard-float ABI (flags=0x{e_flags:x})")

entries = {}
elf_count = 0
for path in sorted(root.rglob("*")):
    name = path.relative_to(root).as_posix()
    if path.is_symlink():
        entries[name] = (stat.S_IFLNK | 0o777, os.readlink(path).encode())
    elif path.is_dir():
        entries[name] = (stat.S_IFDIR | mode_norm(path), b"")
    elif path.is_file():
        data = path.read_bytes()
        if data[:4] == b"\x7fELF":
            check_armhf_elf(path, data)
            elf_count += 1
        entries[name] = (stat.S_IFREG | mode_norm(path), data)
    else:
        raise SystemExit(f"Unsupported entry: {path}")

if "init" not in entries or not stat.S_ISREG(entries["init"][0]) or not (entries["init"][0] & 0o111):
    raise SystemExit("initramfs must contain executable /init")

def write_record(out, inode: int, name: str, mode: int, data: bytes) -> None:
    label = name.encode() + b"\0"
    fields = (inode, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(label), 0)
    out.write(b"070701" + b"".join(f"{n:08x}".encode() for n in fields))
    out.write(label)
    out.write(b"\0" * (-(110 + len(label)) % 4))
    out.write(data)
    out.write(b"\0" * (-len(data) % 4))

output.parent.mkdir(parents=True, exist_ok=True)
tmp_out = output.with_suffix(output.suffix + ".tmp")
with tmp_out.open("wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", compresslevel=6, filename="", mtime=0) as gz:
    for idx, (name, (mode, data)) in enumerate(sorted(entries.items()), 1):
        write_record(gz, idx, name, mode, data)
    write_record(gz, len(entries) + 1, "TRAILER!!!", 0, b"")
    gz.write(b"\0" * 512)
tmp_out.replace(output)

# Verify newc cpio archive integrity by parsing it completely back
with gzip.open(output, "rb") as gz:
    blob = gz.read()

pos = 0
parsed = 0
saw_trailer = False
while pos + 110 <= len(blob):
    magic = blob[pos : pos + 6]
    if magic != b"070701":
        raise SystemExit(f"cpio verify failed at offset {pos}: bad magic {magic!r}")
    filesize = int(blob[pos + 54 : pos + 62], 16)
    namesize = int(blob[pos + 94 : pos + 102], 16)
    pos += 110
    name = blob[pos : pos + namesize - 1].decode()
    pos += namesize
    pos += (-pos) % 4
    pos += filesize
    pos += (-pos) % 4
    if name == "TRAILER!!!":
        saw_trailer = True
        break
    parsed += 1

if not saw_trailer or parsed != len(entries):
    raise SystemExit(f"cpio verify failed: parsed={parsed} expected={len(entries)} trailer={saw_trailer}")

print(
    f"Built {output}: {output.stat().st_size} bytes compressed "
    f"({len(blob)} bytes uncompressed), {len(entries)} entries, "
    f"{elf_count} verified ARMv7 EABI5 ELFs"
)
PYEOF
