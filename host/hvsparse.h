#ifndef HENGEVM_HVSPARSE_H
#define HENGEVM_HVSPARSE_H

#include <stddef.h>
#include <stdint.h>

/* Sparse disk container for moving multi-GB Windows ARM64 images to an iPhone:
 *   v1 ("HVSPARSE"): u64 logical_size, then {u64 offset, u64 length, raw_bytes} until length==0.
 *   v2 ("HVSPZ001"): u64 logical_size, then {u64 offset, u32 raw_len, u32 comp_len, bytes}
 *                    until raw_len==0. When comp_len>0, bytes are zlib-compressed; when
 *                    comp_len==0, raw_len uncompressed bytes follow.
 * Both formats can be split across sequential part files (.part1, .part2, ...) so every
 * asset stays safely under GitHub Releases' 2 GiB file limit, and unpacked in a single
 * streaming pass with ~8 MiB RAM and zero intermediate merge copy on iOS! */

int hv_sparse_pack(const char *src, const char *dst);
int hv_sparse_pack_progress(const char *src, const char *dst,
                            void (*progress)(uint64_t done, uint64_t total, void *opaque), void *opaque);

/* Pack src into zlib-compressed HVSPZ001 split across "<dst_prefix>.part1", ".part2", ...
 * (or a single file at dst_prefix if max_part_bytes == 0). Returns number of parts written (>0) or -1. */
int hv_sparse_pack_zsplit(const char *src, const char *dst_prefix, uint64_t max_part_bytes,
                          void (*progress)(uint64_t done, uint64_t total, void *opaque), void *opaque);

/* Unpack a single HVSPARSE or HVSPZ001 file into a sparse raw image. Returns 0 or -1. */
int hv_sparse_unpack(const char *src, const char *dst,
                     void (*progress)(uint64_t done, uint64_t total, void *opaque), void *opaque);

/* Unpack 1 or more sequential part files (.part1, .part2, ...) directly into a sparse raw image. */
int hv_sparse_unpack_parts(const char *const *parts, size_t nparts, const char *dst,
                           void (*progress)(uint64_t done, uint64_t total, void *opaque), void *opaque);

#endif
