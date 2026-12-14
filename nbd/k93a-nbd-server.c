/*
 * Native POSIX C Fixed-Newstyle NBD server for Apple iPad2,4 (k93a) USB-NBD boot.
 *
 * Zero external dependencies. Compiles cleanly on BOTH macOS Monterey and Linux:
 *   cc -O2 -Wall -Wextra k93a-nbd-server.c -o k93a-nbd-server
 * (On legacy glibc < 2.34 Linux systems, append -pthread.)
 *
 * Usage:
 *   k93a-nbd-server [serve] [OPTIONS] <image.img>
 *   k93a-nbd-server [serve] --image <image.img> [--host 0.0.0.0] [--port 10809]
 *                   [--export-name omarchy] [--read-only | --rw | --overlay-file <cow.img>]
 *                   [--mode ro|rw|cow-persist] [--once]
 *
 * Modes:
 *   ro (default)   : Export base image strictly O_RDONLY (100% immutable; pairs with
 *                    `nbdmode=ro-overlay` RAM tmpfs overlay on the iPad).
 *   cow-persist    : Base image stays strictly O_RDONLY (100% immutable!); all 4 KiB
 *                    modified blocks are persisted into a compact sparse host COW file
 *                    (--overlay-file <path>) with clean reload across restarts and
 *                    rwlock-protected multi-connection safety (pairs with
 *                    `nbdmode=cow-persist` on the iPad).
 *   rw             : Direct writes to host image ONLY (never touches iPad internal NAND).
 *
 * Never touches internal NAND/flash on the iPad.
 */

#define _FILE_OFFSET_BITS 64
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#define VERSION_STR            "k93a-nbd-server 5.0 (POSIX C + COW)"

/* NBD protocol constants */
#define NBD_IHAVEOPT           0x49484156454F5054ULL
#define NBD_OPT_REPLY_MAGIC    0x0003E889045565A9ULL

#define NBD_FLAG_FIXED_NEW     (1u << 0)
#define NBD_FLAG_NO_ZEROES     (1u << 1)

#define NBD_OPT_EXPORT_NAME    1u
#define NBD_OPT_ABORT          2u
#define NBD_OPT_LIST           3u
#define NBD_OPT_INFO           6u
#define NBD_OPT_GO             7u

#define NBD_REP_ACK            1u
#define NBD_REP_SERVER         2u
#define NBD_REP_INFO           3u
#define NBD_REP_ERR_UNSUP      ((1u << 31) + 1u)
#define NBD_REP_ERR_INVALID    ((1u << 31) + 3u)
#define NBD_REP_ERR_UNKNOWN    ((1u << 31) + 6u)

#define NBD_INFO_EXPORT        0u
#define NBD_INFO_NAME          1u
#define NBD_INFO_BLOCK_SIZE    3u

#define NBD_FLAG_HAS_FLAGS     (1u << 0)
#define NBD_FLAG_READ_ONLY     (1u << 1)
#define NBD_FLAG_SEND_FLUSH    (1u << 2)
#define NBD_FLAG_SEND_FUA      (1u << 3)
#define NBD_FLAG_CAN_MULTI_CONN (1u << 8)

#define NBD_REQUEST_MAGIC      0x25609513u
#define NBD_SIMPLE_REPLY_MAGIC 0x67446698u

#define NBD_CMD_READ           0u
#define NBD_CMD_WRITE          1u
#define NBD_CMD_DISC           2u
#define NBD_CMD_FLUSH          3u
#define NBD_CMD_TRIM           4u

#define NBD_CMD_FLAG_FUA       (1u << 0)

#define NBD_EPERM              1u
#define NBD_EIO                5u
#define NBD_EINVAL             22u
#define NBD_ENOSPC             28u

#define MIN_BLOCK_SIZE         512u
#define PREF_BLOCK_SIZE        4096u
#define MAX_IO_BYTES           (32u * 1024u * 1024u)
#define MAX_OPT_PAYLOAD        65536u
#define DEFAULT_SOCK_BUF       (4 * 1024 * 1024)
#define INIT_IO_BUF            (256u * 1024u)
#define RBUF_CAP               (64u * 1024u)
#define REPLY_HDR_LEN          16u

/*
 * Compact sparse 4 KiB Copy-on-Write (COW) overlay format (K93ACOW1):
 *   Offset 0 .. 4095:
 *     [0..7]   magic        = "K93ACOW1"
 *     [8..11]  version      = 1 (BE32)
 *     [12..15] block_size   = 4096 (BE32)
 *     [16..23] base_size    = exact byte size of base image (BE64)
 *     [24..31] num_blocks   = ceil(base_size / 4096) (BE64)
 *     [32..39] table_offset = 4096 (BE64)
 *     [40..47] data_offset  = align_up(table_offset + num_blocks * 4, 4096) (BE64)
 *     [48..55] flags        = 0 (BE64, reserved)
 *     [56..4095] zero-padded
 *   Offset table_offset .. table_offset + num_blocks * 4 - 1:
 *     Sparse array of BE32 slot indices:
 *       0       = unmodified block (serve from O_RDONLY base image)
 *       1..N    = 1-based 4 KiB data slot at data_offset + (slot - 1) * 4096
 *   Offset data_offset .. EOF:
 *     Packed 4 KiB modified blocks appended only as blocks are first dirtied;
 *     subsequent overwrites update the existing slot in place (zero bloat).
 */
#define COW_MAGIC              "K93ACOW1"
#define COW_MAGIC_LEN          8u
#define COW_VERSION            1u
#define COW_BLOCK_SIZE         4096u
#define COW_HEADER_SIZE        4096u
#define COW_MAX_BLOCKS         (1ULL << 28) /* 1 TiB base image cap */

enum server_mode {
    MODE_RO = 0,
    MODE_RW = 1,
    MODE_COW = 2
};

static volatile sig_atomic_t g_stop = 0;

static void on_stop_signal(int sig)
{
    (void)sig;
    g_stop = 1;
}

/* Portable big-endian pack/unpack (no OS-specific endian headers required) */
static inline uint16_t get_be16(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t get_be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline uint64_t get_be64(const uint8_t *p)
{
    return ((uint64_t)get_be32(p) << 32) | (uint64_t)get_be32(p + 4);
}

static inline void put_be16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static inline void put_be32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static inline void put_be64(uint8_t *p, uint64_t v)
{
    put_be32(p, (uint32_t)(v >> 32));
    put_be32(p + 4, (uint32_t)v);
}

static int host_fsync(int fd)
{
#if defined(__APPLE__) && defined(F_FULLFSYNC)
    if (fcntl(fd, F_FULLFSYNC) == 0)
        return 0;
#endif
    return fsync(fd);
}

static int send_all(int fd, const void *buf, size_t len)
{
    const uint8_t *p = (const uint8_t *)buf;
#ifdef MSG_NOSIGNAL
    const int flags = MSG_NOSIGNAL;
#else
    const int flags = 0;
#endif
    while (len > 0) {
        ssize_t n = send(fd, p, len, flags);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0) {
            errno = EPIPE;
            return -1;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

/* Buffered TCP reader to coalesce pipelined NBD request headers */
struct sock_reader {
    int fd;
    size_t pos;
    size_t len;
    uint8_t buf[RBUF_CAP];
};

/* Returns: 1 on success, 0 on clean EOF before first byte, -1 on error/truncated EOF */
static int rbuf_read_exact(struct sock_reader *r, uint8_t *dst, size_t need, bool allow_clean_eof)
{
    size_t got = 0;
    while (got < need) {
        if (r->pos < r->len) {
            size_t avail = r->len - r->pos;
            size_t take = need - got;
            if (take > avail)
                take = avail;
            memcpy(dst + got, r->buf + r->pos, take);
            r->pos += take;
            got += take;
            continue;
        }
        /* For large reads (e.g. NBD_CMD_WRITE payloads), read directly into dst */
        if (need - got >= RBUF_CAP) {
            ssize_t n = recv(r->fd, dst + got, need - got, 0);
            if (n < 0) {
                if (errno == EINTR)
                    continue;
                return -1;
            }
            if (n == 0)
                return (got == 0 && allow_clean_eof) ? 0 : -1;
            got += (size_t)n;
            continue;
        }
        ssize_t n = recv(r->fd, r->buf, RBUF_CAP, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            return (got == 0 && allow_clean_eof) ? 0 : -1;
        r->pos = 0;
        r->len = (size_t)n;
    }
    return 1;
}

static int pread_exact_or_zero(int fd, uint8_t *dst, size_t len, uint64_t offset)
{
    size_t got = 0;
    while (got < len) {
        ssize_t n = pread(fd, dst + got, len - got, (off_t)(offset + got));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0) {
            memset(dst + got, 0, len - got);
            return 0;
        }
        got += (size_t)n;
    }
    return 0;
}

static int pread_exact_strict(int fd, uint8_t *dst, size_t len, uint64_t offset)
{
    size_t got = 0;
    while (got < len) {
        ssize_t n = pread(fd, dst + got, len - got, (off_t)(offset + got));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0) {
            errno = EIO;
            return -1;
        }
        got += (size_t)n;
    }
    return 0;
}

static int pwrite_all_at(int fd, const uint8_t *src, size_t len, uint64_t offset)
{
    size_t put = 0;
    while (put < len) {
        ssize_t n = pwrite(fd, src + put, len - put, (off_t)(offset + put));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0) {
            errno = EIO;
            return -1;
        }
        put += (size_t)n;
    }
    return 0;
}

/* ============================================================================
 * Compact Sparse 4 KiB COW Overlay Store (rwlock-protected for multi-conn)
 * ============================================================================ */
struct cow_store {
    int fd;
    uint64_t base_size;
    uint64_t num_blocks;
    uint64_t table_offset;
    uint64_t data_offset;
    uint32_t *table;
    uint32_t next_slot;
    uint64_t allocated_blks;
    pthread_rwlock_t lock;
    bool lock_init;
};

static void cow_close(struct cow_store *cow)
{
    if (!cow)
        return;
    if (cow->fd >= 0) {
        (void)host_fsync(cow->fd);
        close(cow->fd);
        cow->fd = -1;
    }
    free(cow->table);
    cow->table = NULL;
    if (cow->lock_init) {
        pthread_rwlock_destroy(&cow->lock);
        cow->lock_init = false;
    }
}

static int cow_open(struct cow_store *cow, const char *path,
                    uint64_t base_size, const struct stat *base_st)
{
    memset(cow, 0, sizeof(*cow));
    cow->fd = -1;

    uint64_t num_blocks = (base_size + (uint64_t)COW_BLOCK_SIZE - 1u) / (uint64_t)COW_BLOCK_SIZE;
    if (num_blocks == 0 || num_blocks > COW_MAX_BLOCKS) {
        fprintf(stderr, "error: base image size %" PRIu64 " out of COW bounds\n", base_size);
        return -1;
    }

    int fd = open(path, O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        fprintf(stderr, "error: failed to open COW overlay '%s': %s\n", path, strerror(errno));
        return -1;
    }

    struct stat cst;
    if (fstat(fd, &cst) < 0) {
        fprintf(stderr, "error: fstat failed on COW overlay '%s': %s\n", path, strerror(errno));
        close(fd);
        return -1;
    }
    if (!S_ISREG(cst.st_mode)) {
        fprintf(stderr, "error: COW overlay '%s' must be a regular file\n", path);
        close(fd);
        return -1;
    }
    if (cst.st_dev == base_st->st_dev && cst.st_ino == base_st->st_ino) {
        fprintf(stderr, "error: --overlay-file '%s' must NOT be the same file as --image\n", path);
        close(fd);
        return -1;
    }

    uint32_t *table = (uint32_t *)calloc((size_t)num_blocks, sizeof(uint32_t));
    if (!table) {
        fprintf(stderr, "error: out of memory allocating COW index (%" PRIu64 " blocks)\n", num_blocks);
        close(fd);
        return -1;
    }

    uint64_t table_bytes = num_blocks * 4u;
    uint64_t table_off = COW_HEADER_SIZE;
    uint64_t data_off = ((table_off + table_bytes + (uint64_t)COW_BLOCK_SIZE - 1u) /
                         (uint64_t)COW_BLOCK_SIZE) * (uint64_t)COW_BLOCK_SIZE;

    if (cst.st_size == 0) {
        /* Initialize brand-new sparse COW overlay file */
        uint8_t hdr[COW_HEADER_SIZE];
        memset(hdr, 0, sizeof(hdr));
        memcpy(hdr, COW_MAGIC, COW_MAGIC_LEN);
        put_be32(hdr + 8, COW_VERSION);
        put_be32(hdr + 12, COW_BLOCK_SIZE);
        put_be64(hdr + 16, base_size);
        put_be64(hdr + 24, num_blocks);
        put_be64(hdr + 32, table_off);
        put_be64(hdr + 40, data_off);
        put_be64(hdr + 48, 0u); /* flags */

        if (pwrite_all_at(fd, hdr, sizeof(hdr), 0) < 0 ||
            ftruncate(fd, (off_t)data_off) < 0 ||
            host_fsync(fd) < 0) {
            fprintf(stderr, "error: failed to initialize COW overlay '%s': %s\n",
                    path, strerror(errno));
            free(table);
            close(fd);
            return -1;
        }
        cow->table_offset = table_off;
        cow->data_offset = data_off;
        cow->next_slot = 1u;
        cow->allocated_blks = 0u;
        fprintf(stderr,
                "[nbd] COW overlay created: %s (base=%" PRIu64 "B, %" PRIu64
                " 4KiB blocks, sparse index=%" PRIu64 "B)\n",
                path, base_size, num_blocks, data_off - table_off);
    } else {
        /* Reload and validate existing COW overlay file */
        if ((uint64_t)cst.st_size < COW_HEADER_SIZE) {
            fprintf(stderr, "error: COW overlay '%s' is truncated (size=%" PRId64 ")\n",
                    path, (int64_t)cst.st_size);
            free(table);
            close(fd);
            return -1;
        }
        uint8_t hdr[COW_HEADER_SIZE];
        if (pread_exact_strict(fd, hdr, sizeof(hdr), 0) < 0) {
            fprintf(stderr, "error: failed reading COW header '%s': %s\n", path, strerror(errno));
            free(table);
            close(fd);
            return -1;
        }
        if (memcmp(hdr, COW_MAGIC, COW_MAGIC_LEN) != 0) {
            fprintf(stderr, "error: COW overlay '%s' has bad magic (expected %s)\n",
                    path, COW_MAGIC);
            free(table);
            close(fd);
            return -1;
        }
        uint32_t ver = get_be32(hdr + 8);
        uint32_t bsz = get_be32(hdr + 12);
        uint64_t hdr_base = get_be64(hdr + 16);
        uint64_t hdr_nblks = get_be64(hdr + 24);
        uint64_t hdr_toff = get_be64(hdr + 32);
        uint64_t hdr_doff = get_be64(hdr + 40);

        if (ver != COW_VERSION || bsz != COW_BLOCK_SIZE) {
            fprintf(stderr, "error: unsupported COW version=%u block_size=%u in '%s'\n",
                    ver, bsz, path);
            free(table);
            close(fd);
            return -1;
        }
        if (hdr_base != base_size || hdr_nblks != num_blocks) {
            fprintf(stderr,
                    "error: COW overlay '%s' base_size=%" PRIu64 " does not match image size=%" PRIu64 "\n",
                    path, hdr_base, base_size);
            free(table);
            close(fd);
            return -1;
        }
        if (hdr_toff < COW_HEADER_SIZE || (hdr_toff % COW_BLOCK_SIZE) != 0 ||
            hdr_doff < hdr_toff + table_bytes || (hdr_doff % COW_BLOCK_SIZE) != 0 ||
            (uint64_t)cst.st_size < hdr_doff) {
            fprintf(stderr, "error: COW overlay '%s' has corrupt layout offsets\n", path);
            free(table);
            close(fd);
            return -1;
        }

        /* Load BE32 block mapping table in 64 KiB chunks */
        uint8_t chunk_buf[65536];
        uint64_t idx = 0;
        uint32_t max_slot = 0;
        uint64_t alloc_count = 0;
        while (idx < num_blocks) {
            uint64_t blks_now = num_blocks - idx;
            uint64_t max_chunk_blks = sizeof(chunk_buf) / 4u;
            if (blks_now > max_chunk_blks)
                blks_now = max_chunk_blks;
            size_t bytes_now = (size_t)(blks_now * 4u);
            if (pread_exact_strict(fd, chunk_buf, bytes_now, hdr_toff + idx * 4u) < 0) {
                fprintf(stderr, "error: failed reading COW index from '%s': %s\n",
                        path, strerror(errno));
                free(table);
                close(fd);
                return -1;
            }
            for (uint64_t j = 0; j < blks_now; j++) {
                uint32_t slot = get_be32(chunk_buf + j * 4u);
                if (slot != 0) {
                    uint64_t slot_off = hdr_doff + (uint64_t)(slot - 1u) * (uint64_t)COW_BLOCK_SIZE;
                    if (slot_off < hdr_doff ||
                        slot_off + (uint64_t)COW_BLOCK_SIZE > (uint64_t)cst.st_size) {
                        fprintf(stderr,
                                "error: COW overlay '%s' block %" PRIu64 " references out-of-range slot %u\n",
                                path, idx + j, slot);
                        free(table);
                        close(fd);
                        return -1;
                    }
                    if (slot > max_slot)
                        max_slot = slot;
                    alloc_count++;
                }
                table[idx + j] = slot;
            }
            idx += blks_now;
        }
        if (max_slot == UINT32_MAX) {
            fprintf(stderr, "error: COW overlay '%s' slot space exhausted\n", path);
            free(table);
            close(fd);
            return -1;
        }
        cow->table_offset = hdr_toff;
        cow->data_offset = hdr_doff;
        cow->next_slot = max_slot + 1u;
        cow->allocated_blks = alloc_count;
        fprintf(stderr,
                "[nbd] COW overlay loaded: %s (%" PRIu64 "/%" PRIu64
                " 4KiB blocks modified, %.2f MiB delta)\n",
                path, alloc_count, num_blocks,
                ((double)alloc_count * (double)COW_BLOCK_SIZE) / (1024.0 * 1024.0));
    }

    if (pthread_rwlock_init(&cow->lock, NULL) != 0) {
        fprintf(stderr, "error: pthread_rwlock_init failed\n");
        free(table);
        close(fd);
        return -1;
    }

    cow->fd = fd;
    cow->base_size = base_size;
    cow->num_blocks = num_blocks;
    cow->table = table;
    cow->lock_init = true;
    return 0;
}

static int cow_read(struct cow_store *cow, int base_fd, uint8_t *dst,
                    size_t len, uint64_t offset)
{
    if (len == 0)
        return 0;
    if (pthread_rwlock_rdlock(&cow->lock) != 0)
        return -1;

    int rc = 0;
    size_t done = 0;
    while (done < len) {
        uint64_t cur = offset + (uint64_t)done;
        uint64_t blk = cur / (uint64_t)COW_BLOCK_SIZE;
        size_t blk_off = (size_t)(cur % (uint64_t)COW_BLOCK_SIZE);
        uint32_t slot = cow->table[blk];

        if (slot == 0) {
            /* Coalesce contiguous unmodified blocks into one base_fd pread */
            size_t run = (size_t)COW_BLOCK_SIZE - blk_off;
            if (run > len - done)
                run = len - done;
            uint64_t next_blk = blk + 1u;
            while (done + run < len && next_blk < cow->num_blocks && cow->table[next_blk] == 0) {
                size_t add = (len - done - run < (size_t)COW_BLOCK_SIZE)
                    ? (len - done - run)
                    : (size_t)COW_BLOCK_SIZE;
                run += add;
                next_blk++;
            }
            if (pread_exact_or_zero(base_fd, dst + done, run, cur) < 0) {
                rc = -1;
                break;
            }
            done += run;
        } else {
            size_t chunk = (size_t)COW_BLOCK_SIZE - blk_off;
            if (chunk > len - done)
                chunk = len - done;
            uint64_t data_pos = cow->data_offset +
                (uint64_t)(slot - 1u) * (uint64_t)COW_BLOCK_SIZE + (uint64_t)blk_off;
            if (pread_exact_strict(cow->fd, dst + done, chunk, data_pos) < 0) {
                rc = -1;
                break;
            }
            done += chunk;
        }
    }

    pthread_rwlock_unlock(&cow->lock);
    return rc;
}

static int cow_write(struct cow_store *cow, int base_fd, const uint8_t *src,
                     size_t len, uint64_t offset, bool fua)
{
    if (len == 0) {
        if (!fua)
            return 0;
        if (pthread_rwlock_wrlock(&cow->lock) != 0)
            return -1;
        int frc = host_fsync(cow->fd);
        pthread_rwlock_unlock(&cow->lock);
        return frc;
    }

    if (pthread_rwlock_wrlock(&cow->lock) != 0)
        return -1;

    int rc = 0;
    size_t done = 0;
    uint8_t blk_buf[COW_BLOCK_SIZE];

    while (done < len) {
        uint64_t cur = offset + (uint64_t)done;
        uint64_t blk = cur / (uint64_t)COW_BLOCK_SIZE;
        size_t blk_off = (size_t)(cur % (uint64_t)COW_BLOCK_SIZE);
        size_t chunk = (size_t)COW_BLOCK_SIZE - blk_off;
        if (chunk > len - done)
            chunk = len - done;

        uint32_t slot = cow->table[blk];
        if (slot != 0) {
            /* Overwrite existing COW slot in place */
            uint64_t data_pos = cow->data_offset +
                (uint64_t)(slot - 1u) * (uint64_t)COW_BLOCK_SIZE + (uint64_t)blk_off;
            if (pwrite_all_at(cow->fd, src + done, chunk, data_pos) < 0) {
                rc = -1;
                break;
            }
        } else {
            /* Allocate a new 4 KiB slot: write data first, then publish index entry */
            if (cow->next_slot == UINT32_MAX) {
                errno = ENOSPC;
                rc = -1;
                break;
            }
            uint32_t new_slot = cow->next_slot;
            uint64_t data_pos = cow->data_offset +
                (uint64_t)(new_slot - 1u) * (uint64_t)COW_BLOCK_SIZE;
            const uint8_t *write_ptr = src + done;

            if (blk_off != 0 || chunk < (size_t)COW_BLOCK_SIZE) {
                if (pread_exact_or_zero(base_fd, blk_buf, COW_BLOCK_SIZE,
                                        blk * (uint64_t)COW_BLOCK_SIZE) < 0) {
                    rc = -1;
                    break;
                }
                memcpy(blk_buf + blk_off, src + done, chunk);
                write_ptr = blk_buf;
            }

            if (pwrite_all_at(cow->fd, write_ptr, COW_BLOCK_SIZE, data_pos) < 0) {
                rc = -1;
                break;
            }

            uint8_t slot_be[4];
            put_be32(slot_be, new_slot);
            if (pwrite_all_at(cow->fd, slot_be, sizeof(slot_be),
                              cow->table_offset + blk * 4u) < 0) {
                rc = -1;
                break;
            }

            cow->table[blk] = new_slot;
            cow->next_slot = new_slot + 1u;
            cow->allocated_blks++;
        }

        done += chunk;
    }

    if (rc == 0 && fua) {
        if (host_fsync(cow->fd) < 0)
            rc = -1;
    }

    pthread_rwlock_unlock(&cow->lock);
    return rc;
}

static int cow_flush(struct cow_store *cow)
{
    if (pthread_rwlock_wrlock(&cow->lock) != 0)
        return -1;
    int rc = host_fsync(cow->fd);
    pthread_rwlock_unlock(&cow->lock);
    return rc;
}

static int send_opt_reply(int fd, uint32_t opt, uint32_t reply_type,
                          const uint8_t *payload, size_t plen)
{
    uint8_t stack_buf[256];
    uint8_t *frame = stack_buf;
    size_t total = 20u + plen;
    if (total > sizeof(stack_buf)) {
        frame = (uint8_t *)malloc(total);
        if (!frame)
            return -1;
    }
    put_be64(frame, NBD_OPT_REPLY_MAGIC);
    put_be32(frame + 8, opt);
    put_be32(frame + 12, reply_type);
    put_be32(frame + 16, (uint32_t)plen);
    if (plen > 0)
        memcpy(frame + 20, payload, plen);

    int rc = send_all(fd, frame, total);
    if (frame != stack_buf)
        free(frame);
    return rc;
}

static inline void write_simple_reply_hdr(uint8_t *dst, uint32_t err, const uint8_t handle[8])
{
    put_be32(dst, NBD_SIMPLE_REPLY_MAGIC);
    put_be32(dst + 4, err);
    memcpy(dst + 8, handle, 8);
}

static inline int send_simple_reply(int fd, uint32_t err, const uint8_t handle[8])
{
    uint8_t hdr[16];
    write_simple_reply_hdr(hdr, err, handle);
    return send_all(fd, hdr, sizeof(hdr));
}

static int tune_sockbuf(int fd, int optname, int target)
{
    const int fallbacks[] = {
        target,
        4 * 1024 * 1024,
        2 * 1024 * 1024,
        1 * 1024 * 1024,
        512 * 1024,
        256 * 1024
    };
    for (size_t i = 0; i < sizeof(fallbacks) / sizeof(fallbacks[0]); i++) {
        int sz = fallbacks[i];
        if (sz <= 0 || sz > target)
            continue;
        if (setsockopt(fd, SOL_SOCKET, optname, &sz, sizeof(sz)) == 0)
            break;
    }
    int actual = 0;
    socklen_t slen = sizeof(actual);
    if (getsockopt(fd, SOL_SOCKET, optname, &actual, &slen) == 0)
        return actual;
    return 0;
}

static void tune_client_socket(int fd, int target_buf, int *out_snd, int *out_rcv)
{
    int one = 1;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    *out_snd = tune_sockbuf(fd, SO_SNDBUF, target_buf);
    *out_rcv = tune_sockbuf(fd, SO_RCVBUF, target_buf);
}

struct server_state {
    int img_fd;
    uint64_t image_size;
    const char *export_name;
    size_t export_len;
    enum server_mode mode;
    struct cow_store cow;
    int sock_buf;
};

struct client_job {
    struct server_state *st;
    int conn_fd;
    char peer_str[96];
};

static const char *mode_short_label(enum server_mode mode)
{
    switch (mode) {
    case MODE_RO:  return "ro";
    case MODE_RW:  return "rw";
    case MODE_COW: return "cow-persist";
    }
    return "ro";
}

static void handle_client(struct server_state *st, int conn_fd, const char *peer)
{
    int snd_buf = 0, rcv_buf = 0;
    tune_client_socket(conn_fd, st->sock_buf, &snd_buf, &rcv_buf);

    struct sock_reader *rdr = (struct sock_reader *)malloc(sizeof(*rdr));
    if (!rdr)
        return;
    rdr->fd = conn_fd;
    rdr->pos = 0;
    rdr->len = 0;

    uint8_t *io_buf = NULL;
    size_t io_cap = 0;
    uint8_t *opt_buf = NULL;
    size_t opt_cap = 0;

    /* 1. Initial Fixed-Newstyle server greeting (18 bytes) */
    uint8_t greeting[18];
    memcpy(greeting, "NBDMAGIC", 8);
    put_be64(greeting + 8, NBD_IHAVEOPT);
    put_be16(greeting + 16, (uint16_t)(NBD_FLAG_FIXED_NEW | NBD_FLAG_NO_ZEROES));
    if (send_all(conn_fd, greeting, sizeof(greeting)) < 0)
        goto cleanup;

    /* 2. Client flags (4 bytes) */
    uint8_t cf_buf[4];
    if (rbuf_read_exact(rdr, cf_buf, sizeof(cf_buf), false) <= 0)
        goto cleanup;
    uint32_t client_flags = get_be32(cf_buf);
    bool no_zeroes = (client_flags & NBD_FLAG_NO_ZEROES) != 0;

    uint16_t trans_flags = (st->mode == MODE_RO)
        ? (uint16_t)(NBD_FLAG_HAS_FLAGS | NBD_FLAG_READ_ONLY | NBD_FLAG_CAN_MULTI_CONN)
        : (uint16_t)(NBD_FLAG_HAS_FLAGS | NBD_FLAG_SEND_FLUSH | NBD_FLAG_SEND_FUA | NBD_FLAG_CAN_MULTI_CONN);
    const char *mode_label = mode_short_label(st->mode);

    /* 3. Option haggling phase */
    for (;;) {
        uint8_t ohdr[16];
        int rrc = rbuf_read_exact(rdr, ohdr, sizeof(ohdr), true);
        if (rrc <= 0)
            goto cleanup;

        uint64_t magic = get_be64(ohdr);
        uint32_t opt = get_be32(ohdr + 8);
        uint32_t olen = get_be32(ohdr + 12);
        if (magic != NBD_IHAVEOPT) {
            fprintf(stderr, "[nbd] %s bad option magic: 0x%016" PRIx64 "\n", peer, magic);
            goto cleanup;
        }
        if (olen > MAX_OPT_PAYLOAD) {
            fprintf(stderr, "[nbd] %s option payload too large: %u\n", peer, olen);
            goto cleanup;
        }
        if (olen > opt_cap) {
            uint8_t *nb = (uint8_t *)realloc(opt_buf, olen);
            if (!nb)
                goto cleanup;
            opt_buf = nb;
            opt_cap = olen;
        }
        if (olen > 0 && rbuf_read_exact(rdr, opt_buf, olen, false) <= 0)
            goto cleanup;

        if (opt == NBD_OPT_EXPORT_NAME) {
            if (olen != 0 && (olen != st->export_len || memcmp(opt_buf, st->export_name, olen) != 0)) {
                fprintf(stderr, "[nbd] %s rejected unknown export\n", peer);
                goto cleanup;
            }
            uint8_t reply[134];
            memset(reply, 0, sizeof(reply));
            put_be64(reply, st->image_size);
            put_be16(reply + 8, trans_flags);
            if (send_all(conn_fd, reply, no_zeroes ? 10u : 134u) < 0)
                goto cleanup;
            fprintf(stderr,
                    "[nbd] %s attached (EXPORT_NAME) export='%s' size=%" PRIu64 " mode=%s sockbuf=%d/%d\n",
                    peer, st->export_name, st->image_size, mode_label, snd_buf, rcv_buf);
            break;
        } else if (opt == NBD_OPT_GO || opt == NBD_OPT_INFO) {
            if (olen < 6u) {
                if (send_opt_reply(conn_fd, opt, NBD_REP_ERR_INVALID, NULL, 0) < 0)
                    goto cleanup;
                continue;
            }
            uint32_t name_len = get_be32(opt_buf);
            if (name_len > olen - 6u) {
                if (send_opt_reply(conn_fd, opt, NBD_REP_ERR_INVALID, NULL, 0) < 0)
                    goto cleanup;
                continue;
            }
            uint16_t req_count = get_be16(opt_buf + 4u + name_len);
            if (6u + (size_t)name_len + (size_t)req_count * 2u != (size_t)olen) {
                if (send_opt_reply(conn_fd, opt, NBD_REP_ERR_INVALID, NULL, 0) < 0)
                    goto cleanup;
                continue;
            }
            if (name_len != 0 &&
                (name_len != st->export_len || memcmp(opt_buf + 4, st->export_name, name_len) != 0)) {
                if (send_opt_reply(conn_fd, opt, NBD_REP_ERR_UNKNOWN, NULL, 0) < 0)
                    goto cleanup;
                continue;
            }

            bool want_name = false;
            for (uint16_t i = 0; i < req_count; i++) {
                uint16_t req_info = get_be16(opt_buf + 6u + name_len + (size_t)i * 2u);
                if (req_info == NBD_INFO_NAME)
                    want_name = true;
            }

            uint8_t info_export[12];
            put_be16(info_export, NBD_INFO_EXPORT);
            put_be64(info_export + 2, st->image_size);
            put_be16(info_export + 10, trans_flags);
            if (send_opt_reply(conn_fd, opt, NBD_REP_INFO, info_export, sizeof(info_export)) < 0)
                goto cleanup;

            uint8_t info_blk[14];
            put_be16(info_blk, NBD_INFO_BLOCK_SIZE);
            put_be32(info_blk + 2, MIN_BLOCK_SIZE);
            put_be32(info_blk + 6, PREF_BLOCK_SIZE);
            put_be32(info_blk + 10, MAX_IO_BYTES);
            if (send_opt_reply(conn_fd, opt, NBD_REP_INFO, info_blk, sizeof(info_blk)) < 0)
                goto cleanup;

            if (want_name) {
                uint8_t *iname = (uint8_t *)malloc(2u + st->export_len);
                if (!iname)
                    goto cleanup;
                put_be16(iname, NBD_INFO_NAME);
                memcpy(iname + 2, st->export_name, st->export_len);
                int sirc = send_opt_reply(conn_fd, opt, NBD_REP_INFO, iname, 2u + st->export_len);
                free(iname);
                if (sirc < 0)
                    goto cleanup;
            }

            if (send_opt_reply(conn_fd, opt, NBD_REP_ACK, NULL, 0) < 0)
                goto cleanup;

            if (opt == NBD_OPT_GO) {
                fprintf(stderr,
                        "[nbd] %s attached (OPT_GO) export='%s' size=%" PRIu64 " mode=%s sockbuf=%d/%d\n",
                        peer, st->export_name, st->image_size, mode_label, snd_buf, rcv_buf);
                break;
            }
        } else if (opt == NBD_OPT_LIST) {
            if (olen != 0) {
                if (send_opt_reply(conn_fd, opt, NBD_REP_ERR_INVALID, NULL, 0) < 0)
                    goto cleanup;
                continue;
            }
            uint8_t *payload = (uint8_t *)malloc(4u + st->export_len);
            if (!payload)
                goto cleanup;
            put_be32(payload, (uint32_t)st->export_len);
            memcpy(payload + 4, st->export_name, st->export_len);
            int lrc = send_opt_reply(conn_fd, opt, NBD_REP_SERVER, payload, 4u + st->export_len);
            free(payload);
            if (lrc < 0)
                goto cleanup;
            if (send_opt_reply(conn_fd, opt, NBD_REP_ACK, NULL, 0) < 0)
                goto cleanup;
        } else if (opt == NBD_OPT_ABORT) {
            (void)send_opt_reply(conn_fd, opt, NBD_REP_ACK, NULL, 0);
            goto cleanup;
        } else {
            if (send_opt_reply(conn_fd, opt, NBD_REP_ERR_UNSUP, NULL, 0) < 0)
                goto cleanup;
        }
    }

    free(opt_buf);
    opt_buf = NULL;
    opt_cap = 0;

    /* 4. Transmission phase: zero-allocation hot loop with coalesced header+data buffer */
    io_cap = REPLY_HDR_LEN + INIT_IO_BUF;
    io_buf = (uint8_t *)malloc(io_cap);
    if (!io_buf)
        goto cleanup;

    uint64_t reads = 0;
    uint64_t writes = 0;
    uint64_t bytes_read = 0;
    uint64_t bytes_written = 0;

    for (;;) {
        uint8_t hdr[28];
        int rrc = rbuf_read_exact(rdr, hdr, sizeof(hdr), true);
        if (rrc == 0) {
            fprintf(stderr,
                    "[nbd] %s closed connection (reads=%" PRIu64 ", writes=%" PRIu64
                    ", rx=%" PRIu64 "B, tx=%" PRIu64 "B)\n",
                    peer, reads, writes, bytes_written, bytes_read);
            goto cleanup;
        }
        if (rrc < 0)
            goto cleanup;

        uint32_t magic = get_be32(hdr);
        uint16_t cmd_flags = get_be16(hdr + 4);
        uint16_t cmd_type = get_be16(hdr + 6);
        const uint8_t *handle = hdr + 8;
        uint64_t offset = get_be64(hdr + 16);
        uint32_t length = get_be32(hdr + 24);

        if (magic != NBD_REQUEST_MAGIC) {
            fprintf(stderr, "[nbd] %s bad request magic: 0x%08x\n", peer, magic);
            goto cleanup;
        }

        if (cmd_type == NBD_CMD_READ) {
            if (length > MAX_IO_BYTES ||
                offset > st->image_size ||
                (uint64_t)length > (st->image_size - offset)) {
                if (send_simple_reply(conn_fd, NBD_EINVAL, handle) < 0)
                    goto cleanup;
                continue;
            }
            size_t total = REPLY_HDR_LEN + (size_t)length;
            if (total > io_cap) {
                uint8_t *nb = (uint8_t *)realloc(io_buf, total);
                if (!nb)
                    goto cleanup;
                io_buf = nb;
                io_cap = total;
            }
            int read_rc = (st->mode == MODE_COW)
                ? cow_read(&st->cow, st->img_fd, io_buf + REPLY_HDR_LEN, length, offset)
                : pread_exact_or_zero(st->img_fd, io_buf + REPLY_HDR_LEN, length, offset);
            if (read_rc == 0) {
                write_simple_reply_hdr(io_buf, 0, handle);
                if (send_all(conn_fd, io_buf, total) < 0)
                    goto cleanup;
                reads++;
                bytes_read += length;
            } else {
                if (send_simple_reply(conn_fd, NBD_EIO, handle) < 0)
                    goto cleanup;
            }
        } else if (cmd_type == NBD_CMD_WRITE) {
            if (length > MAX_IO_BYTES) {
                fprintf(stderr, "[nbd] %s write length %u exceeds cap\n", peer, length);
                goto cleanup;
            }
            if ((size_t)length > io_cap) {
                uint8_t *nb = (uint8_t *)realloc(io_buf, (size_t)length);
                if (!nb)
                    goto cleanup;
                io_buf = nb;
                io_cap = (size_t)length;
            }
            if (length > 0 && rbuf_read_exact(rdr, io_buf, length, false) <= 0)
                goto cleanup;

            if (st->mode == MODE_RO) {
                if (send_simple_reply(conn_fd, NBD_EPERM, handle) < 0)
                    goto cleanup;
                continue;
            }
            if (offset > st->image_size || (uint64_t)length > (st->image_size - offset)) {
                if (send_simple_reply(conn_fd, NBD_ENOSPC, handle) < 0)
                    goto cleanup;
                continue;
            }

            bool fua = (cmd_flags & NBD_CMD_FLAG_FUA) != 0;
            int wrc;
            if (st->mode == MODE_COW) {
                wrc = cow_write(&st->cow, st->img_fd, io_buf, length, offset, fua);
            } else {
                wrc = pwrite_all_at(st->img_fd, io_buf, length, offset);
                if (wrc == 0 && fua)
                    wrc = host_fsync(st->img_fd);
            }

            if (wrc == 0) {
                if (send_simple_reply(conn_fd, 0, handle) < 0)
                    goto cleanup;
                writes++;
                bytes_written += length;
            } else {
                uint32_t nbd_err = (errno == ENOSPC) ? NBD_ENOSPC : NBD_EIO;
                if (send_simple_reply(conn_fd, nbd_err, handle) < 0)
                    goto cleanup;
            }
        } else if (cmd_type == NBD_CMD_FLUSH) {
            uint32_t err = 0;
            if (st->mode == MODE_COW) {
                if (cow_flush(&st->cow) < 0)
                    err = NBD_EIO;
            } else if (st->mode == MODE_RW) {
                if (host_fsync(st->img_fd) < 0)
                    err = NBD_EIO;
            }
            if (send_simple_reply(conn_fd, err, handle) < 0)
                goto cleanup;
        } else if (cmd_type == NBD_CMD_TRIM) {
            uint32_t err = (st->mode == MODE_RO) ? NBD_EPERM : 0;
            if (send_simple_reply(conn_fd, err, handle) < 0)
                goto cleanup;
        } else if (cmd_type == NBD_CMD_DISC) {
            if (st->mode == MODE_COW)
                (void)cow_flush(&st->cow);
            else if (st->mode == MODE_RW)
                (void)host_fsync(st->img_fd);
            fprintf(stderr,
                    "[nbd] %s disconnected cleanly (reads=%" PRIu64 ", writes=%" PRIu64
                    ", rx=%" PRIu64 "B, tx=%" PRIu64 "B)\n",
                    peer, reads, writes, bytes_written, bytes_read);
            goto cleanup;
        } else {
            if (send_simple_reply(conn_fd, NBD_EINVAL, handle) < 0)
                goto cleanup;
        }
    }

cleanup:
    free(opt_buf);
    free(io_buf);
    free(rdr);
}

static void *client_thread(void *arg)
{
    struct client_job *job = (struct client_job *)arg;
    handle_client(job->st, job->conn_fd, job->peer_str);
    close(job->conn_fd);
    free(job);
    return NULL;
}

static void format_peer(const struct sockaddr_storage *ss, char *out, size_t out_len)
{
    char host[INET6_ADDRSTRLEN] = "unknown";
    uint16_t port = 0;
    if (ss->ss_family == AF_INET) {
        const struct sockaddr_in *s4 = (const struct sockaddr_in *)ss;
        (void)inet_ntop(AF_INET, &s4->sin_addr, host, sizeof(host));
        port = ntohs(s4->sin_port);
        snprintf(out, out_len, "%s:%u", host, (unsigned)port);
    } else if (ss->ss_family == AF_INET6) {
        const struct sockaddr_in6 *s6 = (const struct sockaddr_in6 *)ss;
        (void)inet_ntop(AF_INET6, &s6->sin6_addr, host, sizeof(host));
        port = ntohs(s6->sin6_port);
        snprintf(out, out_len, "[%s]:%u", host, (unsigned)port);
    } else {
        snprintf(out, out_len, "peer");
    }
}

static int bind_listener(const char *host, const char *port)
{
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_PASSIVE;

    struct addrinfo *res = NULL;
    int rc = getaddrinfo(host, port, &hints, &res);
    if (rc != 0) {
        fprintf(stderr, "error: getaddrinfo(%s, %s): %s\n", host, port, gai_strerror(rc));
        return -1;
    }

    int srv = -1;
    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
        srv = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (srv < 0)
            continue;
        int one = 1;
        (void)setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        if (bind(srv, ai->ai_addr, ai->ai_addrlen) == 0 && listen(srv, 8) == 0)
            break;
        close(srv);
        srv = -1;
    }
    freeaddrinfo(res);
    if (srv < 0) {
        fprintf(stderr, "error: bind/listen %s:%s failed: %s\n", host, port, strerror(errno));
    }
    return srv;
}

static void print_usage(const char *prog)
{
    fprintf(stderr,
            "%s -- Zero-dependency Fixed-Newstyle USB-NBD server for Apple iPad2,4 (k93a)\n"
            "\n"
            "Usage:\n"
            "  %s [serve] [OPTIONS] <image.img>\n"
            "  %s [serve] --image <image.img> [OPTIONS]\n"
            "\n"
            "Options:\n"
            "  -H, --host <ADDR>         Bind address (default: 0.0.0.0; e.g. 172.16.42.2)\n"
            "  -p, --port <PORT>         TCP port (default: 10809)\n"
            "  -e, --export <NAME>       NBD export name (default: omarchy)\n"
            "      --export-name <NAME>  Alias for --export\n"
            "  -i, --image <PATH>        Path to raw disk/ext4 base image\n"
            "  -r, --read-only, --ro     Export read-only (default; base image immutable)\n"
            "      --rw                  Allow direct writes to host image ONLY (never iPad flash)\n"
            "      --overlay-file <PATH> Persistent sparse 4 KiB host COW overlay file\n"
            "                            (implies --mode cow-persist; base image stays O_RDONLY!)\n"
            "      --mode <MODE>         Explicit mode: ro | rw | cow-persist\n"
            "      --once                Exit after one client disconnects\n"
            "      --buf-size <BYTES>    Target SO_SNDBUF/SO_RCVBUF bytes (default: 4194304)\n"
            "  -V, --version             Print version and exit\n"
            "  -h, --help                Show this help and exit\n",
            VERSION_STR, prog, prog);
}

static bool parse_port_str(const char *s, char *out, size_t out_len)
{
    if (!s || !*s)
        return false;
    char *end = NULL;
    unsigned long v = strtoul(s, &end, 10);
    if (!end || *end != '\0' || v == 0 || v > 65535)
        return false;
    snprintf(out, out_len, "%lu", v);
    return true;
}

static bool parse_mode_str(const char *s, enum server_mode *out)
{
    if (!s)
        return false;
    if (strcmp(s, "ro") == 0 || strcmp(s, "read-only") == 0 || strcmp(s, "ro-overlay") == 0) {
        *out = MODE_RO;
        return true;
    }
    if (strcmp(s, "rw") == 0) {
        *out = MODE_RW;
        return true;
    }
    if (strcmp(s, "cow-persist") == 0 || strcmp(s, "cow") == 0) {
        *out = MODE_COW;
        return true;
    }
    return false;
}

int main(int argc, char **argv)
{
    const char *prog = argc > 0 ? argv[0] : "k93a-nbd-server";
    const char *host = "0.0.0.0";
    char port_str[16] = "10809";
    const char *export_name = "omarchy";
    const char *image_path = NULL;
    const char *overlay_path = NULL;
    enum server_mode mode = MODE_RO;
    bool mode_explicit = false;
    bool once = false;
    int sock_buf = DEFAULT_SOCK_BUF;

    int i = 1;
    if (i < argc && strcmp(argv[i], "serve") == 0)
        i++;

    for (; i < argc; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "-h") == 0 || strcmp(arg, "--help") == 0) {
            print_usage(prog);
            return 0;
        } else if (strcmp(arg, "-V") == 0 || strcmp(arg, "--version") == 0) {
            printf("%s\n", VERSION_STR);
            return 0;
        } else if ((strcmp(arg, "-H") == 0 || strcmp(arg, "--host") == 0) && i + 1 < argc) {
            host = argv[++i];
        } else if ((strcmp(arg, "-p") == 0 || strcmp(arg, "--port") == 0) && i + 1 < argc) {
            if (!parse_port_str(argv[++i], port_str, sizeof(port_str))) {
                fprintf(stderr, "error: invalid port: %s\n", argv[i]);
                return 2;
            }
        } else if ((strcmp(arg, "-e") == 0 || strcmp(arg, "--export") == 0 ||
                    strcmp(arg, "--export-name") == 0) && i + 1 < argc) {
            export_name = argv[++i];
        } else if ((strcmp(arg, "-i") == 0 || strcmp(arg, "--image") == 0) && i + 1 < argc) {
            image_path = argv[++i];
        } else if (strcmp(arg, "--overlay-file") == 0 && i + 1 < argc) {
            overlay_path = argv[++i];
        } else if (strcmp(arg, "--mode") == 0 && i + 1 < argc) {
            if (!parse_mode_str(argv[++i], &mode)) {
                fprintf(stderr, "error: invalid --mode '%s' (expected ro | rw | cow-persist)\n", argv[i]);
                return 2;
            }
            mode_explicit = true;
        } else if (strcmp(arg, "-r") == 0 || strcmp(arg, "--read-only") == 0 || strcmp(arg, "--ro") == 0) {
            mode = MODE_RO;
            mode_explicit = true;
        } else if (strcmp(arg, "--rw") == 0) {
            mode = MODE_RW;
            mode_explicit = true;
        } else if (strcmp(arg, "--once") == 0) {
            once = true;
        } else if (strcmp(arg, "--buf-size") == 0 && i + 1 < argc) {
            long v = strtol(argv[++i], NULL, 10);
            if (v < 4096 || v > 128 * 1024 * 1024) {
                fprintf(stderr, "error: invalid --buf-size: %s\n", argv[i]);
                return 2;
            }
            sock_buf = (int)v;
        } else if (strncmp(arg, "--host=", 7) == 0) {
            host = arg + 7;
        } else if (strncmp(arg, "--port=", 7) == 0) {
            if (!parse_port_str(arg + 7, port_str, sizeof(port_str))) {
                fprintf(stderr, "error: invalid port: %s\n", arg + 7);
                return 2;
            }
        } else if (strncmp(arg, "--export=", 9) == 0) {
            export_name = arg + 9;
        } else if (strncmp(arg, "--export-name=", 14) == 0) {
            export_name = arg + 14;
        } else if (strncmp(arg, "--image=", 8) == 0) {
            image_path = arg + 8;
        } else if (strncmp(arg, "--overlay-file=", 15) == 0) {
            overlay_path = arg + 15;
        } else if (strncmp(arg, "--mode=", 7) == 0) {
            if (!parse_mode_str(arg + 7, &mode)) {
                fprintf(stderr, "error: invalid --mode '%s' (expected ro | rw | cow-persist)\n", arg + 7);
                return 2;
            }
            mode_explicit = true;
        } else if (strncmp(arg, "--buf-size=", 11) == 0) {
            long v = strtol(arg + 11, NULL, 10);
            if (v < 4096 || v > 128 * 1024 * 1024) {
                fprintf(stderr, "error: invalid --buf-size: %s\n", arg + 11);
                return 2;
            }
            sock_buf = (int)v;
        } else if (arg[0] == '-') {
            fprintf(stderr, "error: unknown or incomplete option: %s\n", arg);
            print_usage(prog);
            return 2;
        } else {
            if (image_path != NULL) {
                fprintf(stderr, "error: unexpected positional argument: %s\n", arg);
                return 2;
            }
            image_path = arg;
        }
    }

    if (overlay_path && *overlay_path) {
        if (mode_explicit && mode != MODE_COW) {
            fprintf(stderr, "error: --overlay-file cannot be combined with --ro/--rw\n");
            return 2;
        }
        mode = MODE_COW;
    } else if (mode == MODE_COW) {
        fprintf(stderr, "error: --mode cow-persist requires --overlay-file <PATH>\n");
        return 2;
    }

    if (!image_path) {
        fprintf(stderr, "error: missing image path\n");
        print_usage(prog);
        return 2;
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_stop_signal;
    sigemptyset(&sa.sa_mask);
    /* No SA_RESTART so accept() wakes immediately on SIGINT/SIGTERM */
    (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGTERM, &sa, NULL);

    /* Base image is strictly O_RDONLY in both MODE_RO and MODE_COW (100% immutable!) */
    int open_flags = (mode == MODE_RW) ? O_RDWR : O_RDONLY;
    int img_fd = open(image_path, open_flags);
    if (img_fd < 0) {
        fprintf(stderr, "error: failed to open %s: %s\n", image_path, strerror(errno));
        return 1;
    }

    struct stat stbuf;
    if (fstat(img_fd, &stbuf) < 0) {
        fprintf(stderr, "error: fstat failed on %s: %s\n", image_path, strerror(errno));
        close(img_fd);
        return 1;
    }
    if (stbuf.st_size <= 0 || (stbuf.st_size % 512) != 0) {
        fprintf(stderr, "error: image size %" PRId64 " is empty or not 512-byte aligned\n",
                (int64_t)stbuf.st_size);
        close(img_fd);
        return 1;
    }

    struct server_state state;
    memset(&state, 0, sizeof(state));
    state.img_fd = img_fd;
    state.image_size = (uint64_t)stbuf.st_size;
    state.export_name = export_name;
    state.export_len = strlen(export_name);
    state.mode = mode;
    state.sock_buf = sock_buf;
    state.cow.fd = -1;

    if (mode == MODE_COW) {
        if (cow_open(&state.cow, overlay_path, state.image_size, &stbuf) < 0) {
            close(img_fd);
            return 1;
        }
    }

    int srv_fd = bind_listener(host, port_str);
    if (srv_fd < 0) {
        if (mode == MODE_COW)
            cow_close(&state.cow);
        close(img_fd);
        return 1;
    }

    const char *mode_desc;
    if (mode == MODE_RO) {
        mode_desc = "READ-ONLY (base image O_RDONLY immutable)";
    } else if (mode == MODE_COW) {
        mode_desc = "COW-PERSIST (base image O_RDONLY immutable; writes persisted to sparse host COW file)";
    } else {
        mode_desc = "READ-WRITE (writes go to host image ONLY, never iPad flash)";
    }

    fprintf(stderr,
            "[nbd] %s\n"
            "[nbd] Serving %s (%.1f MiB) on %s:%s export='%s'\n"
            "[nbd] Mode: %s\n",
            VERSION_STR,
            image_path,
            (double)state.image_size / (1024.0 * 1024.0),
            host,
            port_str,
            export_name,
            mode_desc);
    if (mode == MODE_COW) {
        fprintf(stderr, "[nbd] COW overlay: %s (NBD_FLAG_CAN_MULTI_CONN rwlock-protected)\n",
                overlay_path);
    }
    fprintf(stderr, "[nbd] Waiting for iPad2,4 over USB gadget network (Ctrl-C to stop)...\n");

    while (!g_stop) {
        struct sockaddr_storage ss;
        socklen_t slen = sizeof(ss);
        int conn_fd = accept(srv_fd, (struct sockaddr *)&ss, &slen);
        if (conn_fd < 0) {
            if (errno == EINTR)
                continue;
            if (g_stop)
                break;
            fprintf(stderr, "[nbd] accept error: %s\n", strerror(errno));
            continue;
        }

        if (once) {
            char peer[96];
            format_peer(&ss, peer, sizeof(peer));
            handle_client(&state, conn_fd, peer);
            close(conn_fd);
            break;
        }

        struct client_job *job = (struct client_job *)malloc(sizeof(*job));
        if (!job) {
            close(conn_fd);
            continue;
        }
        job->st = &state;
        job->conn_fd = conn_fd;
        format_peer(&ss, job->peer_str, sizeof(job->peer_str));

        pthread_t tid;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&tid, &attr, client_thread, job) != 0) {
            fprintf(stderr, "[nbd] pthread_create failed; handling inline\n");
            handle_client(&state, conn_fd, job->peer_str);
            close(conn_fd);
            free(job);
        }
        pthread_attr_destroy(&attr);
    }

    close(srv_fd);
    if (mode == MODE_COW)
        cow_close(&state.cow);
    else if (mode == MODE_RW)
        (void)host_fsync(img_fd);
    close(img_fd);
    fprintf(stderr, "[nbd] Shutting down.\n");
    return 0;
}
