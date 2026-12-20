#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "hvsparse.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#define CHUNK  (8u << 20)
#define ZCHUNK (4u << 20)

static int write_all(int fd, const void *p, size_t n) {
    const uint8_t *b = p;
    while (n) {
        ssize_t w = write(fd, b, n);
        if (w <= 0) return -1;
        b += w, n -= (size_t)w;
    }
    return 0;
}

static int all_zero(const uint8_t *p, size_t n) {
    const uint64_t *w = (const uint64_t *)p;
    size_t nw = n / 8;
    for (size_t i = 0; i < nw; i++)
        if (w[i]) return 0;
    for (size_t i = nw * 8; i < n; i++)
        if (p[i]) return 0;
    return 1;
}

/* ---- Sequential multi-part writer ---- */
typedef struct PartWriter {
    const char *prefix;
    uint64_t    max_part_bytes;
    int         fd;
    int         part_num;
    uint64_t    part_written;
} PartWriter;

static int pw_open_next(PartWriter *pw) {
    if (pw->fd >= 0) {
        if (fsync(pw->fd) != 0) return -1;
        if (close(pw->fd) != 0) return -1;
        pw->fd = -1;
    }
    pw->part_num++;
    pw->part_written = 0;
    char path[1024];
    if (pw->max_part_bytes == 0) {
        snprintf(path, sizeof path, "%s", pw->prefix);
    } else {
        snprintf(path, sizeof path, "%s.part%d", pw->prefix, pw->part_num);
    }
    pw->fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    return pw->fd >= 0 ? 0 : -1;
}

static int pw_write(PartWriter *pw, const void *data, size_t n) {
    const uint8_t *p = (const uint8_t *)data;
    while (n > 0) {
        if (pw->fd < 0 && pw_open_next(pw) != 0) return -1;
        size_t chunk = n;
        if (pw->max_part_bytes > 0) {
            if (pw->part_written >= pw->max_part_bytes) {
                if (pw_open_next(pw) != 0) return -1;
            }
            uint64_t room = pw->max_part_bytes - pw->part_written;
            if ((uint64_t)chunk > room) chunk = (size_t)room;
        }
        if (write_all(pw->fd, p, chunk) != 0) return -1;
        pw->part_written += chunk;
        p += chunk;
        n -= chunk;
    }
    return 0;
}

static int pw_close(PartWriter *pw) {
    if (pw->fd < 0) return 0;
    int rc = fsync(pw->fd);
    if (close(pw->fd) != 0) rc = -1;
    pw->fd = -1;
    return rc;
}

/* ---- Sequential multi-part reader ---- */
typedef struct PartReader {
    const char *const *parts;
    size_t             nparts;
    size_t             idx;
    int                fd;
} PartReader;

static int pr_read_all(PartReader *pr, void *dst, size_t n) {
    uint8_t *b = (uint8_t *)dst;
    while (n > 0) {
        if (pr->fd < 0) {
            if (pr->idx >= pr->nparts) return -1;
            pr->fd = open(pr->parts[pr->idx++], O_RDONLY);
            if (pr->fd < 0) return -1;
        }
        ssize_t r = read(pr->fd, b, n);
        if (r < 0) return -1;
        if (r == 0) {
            close(pr->fd);
            pr->fd = -1;
            continue;
        }
        b += r;
        n -= (size_t)r;
    }
    return 0;
}

static void pr_close(PartReader *pr) {
    if (pr->fd >= 0) {
        close(pr->fd);
        pr->fd = -1;
    }
}

int hv_sparse_pack_progress(const char *src, const char *dst,
                            void (*progress)(uint64_t, uint64_t, void *), void *opaque) {
    int in = open(src, O_RDONLY), out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    struct stat st;
    uint8_t *buf = malloc(CHUNK);
    int rc = -1;
    if (in < 0 || out < 0 || fstat(in, &st) != 0 || !buf) goto done;
    uint64_t size = (uint64_t)st.st_size;
    if (write_all(out, "HVSPARSE", 8) || write_all(out, &size, 8)) goto done;
    off_t pos = 0;
    while ((uint64_t)pos < size) {
        off_t data = lseek(in, pos, SEEK_DATA);
        if (data < 0) break;
        off_t hole = lseek(in, data, SEEK_HOLE);
        if (hole < 0) hole = (off_t)size;
        for (off_t at = data; at < hole;) {
            size_t n = (size_t)(hole - at < CHUNK ? hole - at : CHUNK);
            if (pread(in, buf, n, at) != (ssize_t)n) goto done;
            if (!all_zero(buf, n)) {
                uint64_t rec[2] = {(uint64_t)at, n};
                if (write_all(out, rec, 16) || write_all(out, buf, n)) goto done;
            }
            at += (off_t)n;
            if (progress) progress((uint64_t)at, size, opaque);
        }
        pos = hole;
    }
    uint64_t end[2] = {0, 0};
    if (write_all(out, end, 16)) goto done;
    if (fsync(out) != 0) goto done;
    rc = 0;
done:
    free(buf);
    if (in >= 0) close(in);
    if (out >= 0 && close(out) != 0) rc = -1;
    return rc;
}

int hv_sparse_pack(const char *src, const char *dst) {
    return hv_sparse_pack_progress(src, dst, NULL, NULL);
}

int hv_sparse_pack_zsplit(const char *src, const char *dst_prefix, uint64_t max_part_bytes,
                          void (*progress)(uint64_t, uint64_t, void *), void *opaque) {
    int in = open(src, O_RDONLY);
    struct stat st;
    uint8_t *raw_buf = malloc(ZCHUNK);
    uLongf comp_cap = compressBound(ZCHUNK);
    uint8_t *comp_buf = malloc(comp_cap);
    PartWriter pw = {.prefix = dst_prefix, .max_part_bytes = max_part_bytes, .fd = -1, .part_num = 0, .part_written = 0};
    int rc = -1;

    if (in < 0 || fstat(in, &st) != 0 || !raw_buf || !comp_buf) goto done;
    uint64_t size = (uint64_t)st.st_size;
    if (pw_write(&pw, "HVSPZ001", 8) || pw_write(&pw, &size, 8)) goto done;

    off_t pos = 0;
    while ((uint64_t)pos < size) {
        off_t data = lseek(in, pos, SEEK_DATA);
        if (data < 0) break;
        off_t hole = lseek(in, data, SEEK_HOLE);
        if (hole < 0) hole = (off_t)size;
        for (off_t at = data; at < hole;) {
            size_t n = (size_t)(hole - at < ZCHUNK ? hole - at : ZCHUNK);
            if (pread(in, raw_buf, n, at) != (ssize_t)n) goto done;
            if (!all_zero(raw_buf, n)) {
                uLongf clen = comp_cap;
                int zrc = compress2(comp_buf, &clen, raw_buf, (uLong)n, 6);
                uint64_t off64 = (uint64_t)at;
                uint32_t hdr[2];
                hdr[0] = (uint32_t)n;
                if (zrc == Z_OK && clen < n) {
                    hdr[1] = (uint32_t)clen;
                    if (pw_write(&pw, &off64, 8) || pw_write(&pw, hdr, 8) || pw_write(&pw, comp_buf, (size_t)clen)) goto done;
                } else {
                    hdr[1] = 0; /* stored uncompressed */
                    if (pw_write(&pw, &off64, 8) || pw_write(&pw, hdr, 8) || pw_write(&pw, raw_buf, n)) goto done;
                }
            }
            at += (off_t)n;
            if (progress) progress((uint64_t)at, size, opaque);
        }
        pos = hole;
    }

    uint64_t zero_off = 0;
    uint32_t zero_hdr[2] = {0, 0};
    if (pw_write(&pw, &zero_off, 8) || pw_write(&pw, zero_hdr, 8)) goto done;
    if (pw_close(&pw) != 0) goto done;
    rc = pw.part_num;

done:
    if (pw.fd >= 0) close(pw.fd);
    free(comp_buf);
    free(raw_buf);
    if (in >= 0) close(in);
    return rc;
}

int hv_sparse_unpack_parts(const char *const *parts, size_t nparts, const char *dst,
                           void (*progress)(uint64_t, uint64_t, void *), void *opaque) {
    if (!parts || nparts == 0 || !dst) return -1;
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    PartReader pr = {.parts = parts, .nparts = nparts, .idx = 0, .fd = -1};
    uint8_t *buf = malloc(CHUNK);
    uint8_t *comp_buf = malloc(compressBound(ZCHUNK));
    int rc = -1;
    char magic[8];
    uint64_t size = 0;

    if (out < 0 || !buf || !comp_buf) goto done;
    if (pr_read_all(&pr, magic, 8) || pr_read_all(&pr, &size, 8)) goto done;
    if (ftruncate(out, (off_t)size) != 0) goto done;

    if (memcmp(magic, "HVSPARSE", 8) == 0) {
        for (;;) {
            uint64_t rec[2];
            if (pr_read_all(&pr, rec, 16)) goto done;
            if (!rec[1]) break;
            if (rec[1] > CHUNK || rec[0] + rec[1] > size) goto done;
            if (pr_read_all(&pr, buf, (size_t)rec[1]) ||
                pwrite(out, buf, (size_t)rec[1], (off_t)rec[0]) != (ssize_t)rec[1]) goto done;
            if (progress) progress(rec[0] + rec[1], size, opaque);
        }
        rc = fsync(out);
    } else if (memcmp(magic, "HVSPZ001", 8) == 0) {
        for (;;) {
            uint64_t off64 = 0;
            uint32_t hdr[2] = {0, 0};
            if (pr_read_all(&pr, &off64, 8) || pr_read_all(&pr, hdr, 8)) goto done;
            uint32_t raw_len = hdr[0];
            uint32_t comp_len = hdr[1];
            if (raw_len == 0) break;
            if (raw_len > ZCHUNK || off64 + raw_len > size) goto done;
            if (comp_len == 0) {
                if (pr_read_all(&pr, buf, raw_len)) goto done;
            } else {
                if (comp_len > compressBound(ZCHUNK)) goto done;
                if (pr_read_all(&pr, comp_buf, comp_len)) goto done;
                uLongf dst_len = raw_len;
                if (uncompress(buf, &dst_len, comp_buf, comp_len) != Z_OK || dst_len != raw_len) goto done;
            }
            if (pwrite(out, buf, raw_len, (off_t)off64) != (ssize_t)raw_len) goto done;
            if (progress) progress(off64 + raw_len, size, opaque);
        }
        rc = fsync(out);
    }

done:
    pr_close(&pr);
    free(comp_buf);
    free(buf);
    if (out >= 0 && close(out) != 0) rc = -1;
    return rc;
}

int hv_sparse_unpack(const char *src, const char *dst,
                     void (*progress)(uint64_t, uint64_t, void *), void *opaque) {
    return hv_sparse_unpack_parts(&src, 1, dst, progress, opaque);
}
