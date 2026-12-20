/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Dual-mapped RX/RW JIT allocator for iOS 17..27 (non-TXM A14 & TXM A15..A20),
 * hardened for LiveContainer + BariStore + StikDebug.
 * Adapted from WindowsiOS (ammaarreshi/WindowsiOS) & Henge (Leviidev/Henge, GPL-2.0-or-later).
 */
#ifndef WINIOS_JIT_H
#define WINIOS_JIT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WinIosDualMapping {
    uint8_t *rw_addr;
    uint8_t *rx_addr;
    size_t   size;
} WinIosDualMapping;

/* 256 MiB default JIT region fits comfortably inside 6 GB devices (iPhone 12 Pro Max)
 * and LiveContainer's shared virtual address space; falls back to 192 / 128 MiB if tight. */
#define WINIOS_JIT_DEFAULT_BYTES ((size_t)256u << 20)

void winios_jit_install_trap_handler(void);
bool winios_jit_is_debugger_attached(void);
bool winios_is_livecontainer(void);
void winios_jit_set_preferred_ram_mb(uint64_t ram_mb);
uint64_t winios_jit_recommended_ram_mb(void);
uint64_t winios_physical_memory_mb(void);
bool winios_jit_acquire(size_t bytes, bool detach_after);
bool winios_jit_is_live(void);
WinIosDualMapping winios_jit_mapping(void);
void *winios_jit_guest_ram(uint64_t *out_bytes);
const char *winios_jit_status_text(void);
size_t winios_available_memory_bytes(void);

#ifdef __cplusplus
}
#endif

#endif
