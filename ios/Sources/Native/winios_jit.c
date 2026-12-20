/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Dual-mapped RX/RW JIT allocator for iOS 17..27 (non-TXM A14 & TXM A15..A20),
 * hardened for LiveContainer + BariStore + StikDebug.
 * Adapted from WindowsiOS (ammaarreshi/WindowsiOS) & Henge (Leviidev/Henge, GPL-2.0-or-later).
 */
#include "winios_jit.h"
#include "winvirt.h"

#include <TargetConditionals.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <mach/task.h>
#include <mach/task_info.h>
#include <mach/vm_map.h>
#include <os/log.h>
#include <os/proc.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/ucontext.h>
#include <unistd.h>

/* Provide pipe2 if referenced by static glib/slirp on older iOS runtimes. */
__attribute__((weak, visibility("default")))
int pipe2(int fds[2], int flags) {
    if (!fds) {
        errno = EFAULT;
        return -1;
    }
    if (pipe(fds) < 0) return -1;
    if ((flags & O_CLOEXEC) &&
        (fcntl(fds[0], F_SETFD, FD_CLOEXEC) < 0 || fcntl(fds[1], F_SETFD, FD_CLOEXEC) < 0)) {
        int e = errno;
        close(fds[0]);
        close(fds[1]);
        errno = e;
        return -1;
    }
    if (flags & O_NONBLOCK) {
        int f0 = fcntl(fds[0], F_GETFL), f1 = fcntl(fds[1], F_GETFL);
        if (f0 < 0 || f1 < 0 ||
            fcntl(fds[0], F_SETFL, f0 | O_NONBLOCK) < 0 ||
            fcntl(fds[1], F_SETFL, f1 | O_NONBLOCK) < 0) {
            int e = errno;
            close(fds[0]);
            close(fds[1]);
            errno = e;
            return -1;
        }
    }
    return 0;
}

extern void    *winios_brk_get_jit_mapping(void *addr, size_t len);
extern void     winios_brk_jit_detach(void);
extern uint64_t winios_brk_probe(void);

#define WINIOS_LOG(fmt, ...)                                              \
    do {                                                                  \
        os_log(OS_LOG_DEFAULT, "[winphone-jit] " fmt, ##__VA_ARGS__);     \
        fprintf(stderr, "[winphone-jit] " fmt "\n", ##__VA_ARGS__);       \
        fflush(stderr);                                                   \
    } while (0)

/* Executable JIT pages above 0x7000000000 hang on iOS 26/27 TXM devices.
 * Note: Unlike standalone builds, we do NOT embed a giant 384 MiB static __DATA
 * BSS array so LiveContainer's dlopen() loads this guest binary cleanly with tiny
 * initial footprint. Instead, we reserve a dynamic low-VA hint via vm_allocate()
 * only when needed. */
#define WINIOS_JIT_LOW_LIMIT 0x7000000000ull

static _Thread_local bool g_expecting_jit_trap;
static _Thread_local bool g_expecting_selftest_fault;
static _Thread_local sigjmp_buf g_selftest_jmp;

static struct sigaction g_prev_sigtrap;
static struct sigaction g_prev_sigbus;
static struct sigaction g_prev_sigsegv;
static struct sigaction g_prev_sigill;
static bool g_trap_handler_installed;

static WinIosDualMapping g_mapping;
static void *g_guest_ram;
static uint64_t g_guest_ram_bytes;
static uint64_t g_preferred_ram_mb;
static atomic_bool g_jit_live;
static char g_status[256] = "Not initialized";

bool winios_is_livecontainer(void) {
    return getenv("LC_HOME_PATH") != NULL ||
           getenv("LC_MAIN_BUNDLE_PATH") != NULL ||
           getenv("LC_ROOT_PATH") != NULL ||
           getenv("LC_GLOBAL_TWEAK_FOLDER") != NULL;
}

uint64_t winios_physical_memory_mb(void) {
    uint64_t phys_mem = 0;
    size_t len = sizeof phys_mem;
    if (sysctlbyname("hw.memsize", &phys_mem, &len, NULL, 0) != 0) return 0;
    return phys_mem >> 20;
}

uint64_t winios_jit_recommended_ram_mb(void) {
    uint64_t phys_mb = winios_physical_memory_mb();
    if (phys_mb >= 10000) return 4096;
    if (phys_mb >= 7500)  return 3584;
    if (phys_mb >= 5200)  return 2560; /* iPhone 12 Pro Max (6 GB RAM): sweet spot for Win10 ARM64 + LiveContainer */
    return 2048;
}

void winios_jit_set_preferred_ram_mb(uint64_t ram_mb) {
    if (ram_mb >= 1536 && ram_mb <= 4608) {
        g_preferred_ram_mb = ram_mb;
    } else {
        g_preferred_ram_mb = 0;
    }
}

static void prealloc_ledger_exempt_ram(void) {
    if (g_guest_ram) return;
    uint64_t phys_mb = winios_physical_memory_mb();
    uint64_t want_mb = g_preferred_ram_mb ? g_preferred_ram_mb : winios_jit_recommended_ram_mb();
    /* Leave at least ~2.2 GiB for iOS 27 + LiveContainer + JIT tables */
    uint64_t safe_cap = (phys_mb > 2304) ? (phys_mb - 2304) : 2048;
    if (want_mb > safe_cap) want_mb = safe_cap & ~255ull;
    if (want_mb < 1536) want_mb = 1536;

    uint64_t candidates[6];
    size_t n = 0;
    candidates[n++] = want_mb;
    static const uint64_t fallbacks[] = {3072, 2560, 2048, 1792, 1536};
    for (size_t i = 0; i < sizeof(fallbacks) / sizeof(fallbacks[0]) && n < 6; i++) {
        if (fallbacks[i] < want_mb) candidates[n++] = fallbacks[i];
    }

    for (size_t i = 0; i < n; i++) {
        uint64_t mb = candidates[i];
        if (phys_mb > 0 && mb + 2048 > phys_mb) continue;
        uint8_t *p = hv_alloc_no_footprint(mb << 20);
        if (p) {
            g_guest_ram = p;
            g_guest_ram_bytes = mb << 20;
            WINIOS_LOG("pre-allocated %llu MiB ledger-exempt Guest RAM at %p (phys=%llu MiB, LC=%d)",
                       (unsigned long long)mb, (void *)p, (unsigned long long)phys_mb,
                       winios_is_livecontainer() ? 1 : 0);
            return;
        }
    }
    WINIOS_LOG("ledger-exempt Guest RAM unavailable; VM will use file-backed RAM fallback");
}

static void set_status(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void set_status(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(g_status, sizeof g_status, fmt, ap);
    va_end(ap);
}

static void winios_trap_handler(int sig, siginfo_t *info, void *ctx) {
    (void)info;
    if (g_expecting_selftest_fault) {
        siglongjmp(g_selftest_jmp, sig ? sig : 1);
    }
    if (g_expecting_jit_trap && ctx != NULL && (sig == SIGTRAP || sig == SIGBUS)) {
        ucontext_t *uc = (ucontext_t *)ctx;
#if defined(__aarch64__) || defined(__arm64__)
        uc->uc_mcontext->__ss.__pc += 4;
        uc->uc_mcontext->__ss.__x[0] = 0;
#endif
        return;
    }
    struct sigaction *prev =
        (sig == SIGTRAP) ? &g_prev_sigtrap :
        (sig == SIGBUS)  ? &g_prev_sigbus  :
        (sig == SIGSEGV) ? &g_prev_sigsegv : &g_prev_sigill;
    sigaction(sig, prev, NULL);
    raise(sig);
}

void winios_jit_install_trap_handler(void) {
    if (g_trap_handler_installed) return;
    g_trap_handler_installed = true;

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sa.sa_sigaction = winios_trap_handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTRAP, &sa, &g_prev_sigtrap);
    sigaction(SIGBUS,  &sa, &g_prev_sigbus);
    sigaction(SIGSEGV, &sa, &g_prev_sigsegv);
    sigaction(SIGILL,  &sa, &g_prev_sigill);

    set_status(winios_is_livecontainer() ? "LiveContainer ready · Waiting for JIT" : "Trap guard ready");
    WINIOS_LOG("trap guard installed (LiveContainer=%d, phys=%llu MiB)",
               winios_is_livecontainer() ? 1 : 0, (unsigned long long)winios_physical_memory_mb());
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
bool winios_jit_is_debugger_attached(void) {
    uint32_t flags = 0;
    return syscall(169 /* SYS_csops */, getpid(), 0 /* CS_OPS_STATUS */, &flags, sizeof flags) == 0 &&
           (flags & 0x10000000u) != 0; /* CS_DEBUGGED */
}
#pragma clang diagnostic pop

size_t winios_available_memory_bytes(void) {
#if TARGET_OS_IPHONE
    return os_proc_available_memory();
#else
    return 4ull << 30;
#endif
}

static bool jit_selftest(const WinIosDualMapping *m) {
    /* movz w0, #42 ; ret */
    static const uint32_t kCode[2] = {0x52800540u, 0xD65F03C0u};
    if (!m->rw_addr || !m->rx_addr || m->size < 16384) return false;

    const size_t offsets[2] = {0, m->size - 16384};
    for (int i = 0; i < 2; i++) {
        size_t off = offsets[i];
        memcpy(m->rw_addr + off, kCode, sizeof kCode);
        sys_icache_invalidate(m->rx_addr + off, sizeof kCode);

        uint32_t rb[2] = {0, 0};
        memcpy(rb, m->rx_addr + off, sizeof rb);
        if (rb[0] != kCode[0] || rb[1] != kCode[1]) {
            WINIOS_LOG("selftest FAIL at +%#zx: alias mismatch (%08x %08x)", off, rb[0], rb[1]);
            return false;
        }

        g_expecting_selftest_fault = true;
        int fault_sig = sigsetjmp(g_selftest_jmp, 1);
        if (fault_sig != 0) {
            g_expecting_selftest_fault = false;
            WINIOS_LOG("selftest caught signal %d at +%#zx (TXM/W^X rejected plain RX)", fault_sig, off);
            return false;
        }
        int (*fn)(void) = (int (*)(void))(void *)(m->rx_addr + off);
        int rc = fn();
        g_expecting_selftest_fault = false;

        if (rc != 42) {
            WINIOS_LOG("selftest FAIL at +%#zx: expected 42, got %d", off, rc);
            return false;
        }
    }
    WINIOS_LOG("selftest PASS: executed RX code at %p and +%#zx -> 42",
               (void *)m->rx_addr, m->size - 16384);
    return true;
}

static bool map_rw_alias_and_verify(void *rx, size_t bytes, WinIosDualMapping *out) {
    vm_address_t rw = 0;
    vm_prot_t cur_prot = VM_PROT_NONE, max_prot = VM_PROT_NONE;
    kern_return_t kr = KERN_NO_SPACE;
    const uintptr_t step = 16u << 20, reach = (uintptr_t)2 << 30;
    for (uintptr_t off = 0; off <= reach && kr != KERN_SUCCESS; off += step) {
        for (int side = 0; side < 2 && kr != KERN_SUCCESS; side++) {
            uintptr_t want = side == 0 ? (uintptr_t)rx + bytes + off : (uintptr_t)rx - bytes - off;
            if (side == 1 && (uintptr_t)rx < bytes + off + step) continue;
            rw = (vm_address_t)want;
            kr = vm_remap(mach_task_self(), &rw, (vm_size_t)bytes, 0, VM_FLAGS_FIXED,
                          mach_task_self(), (vm_address_t)rx, FALSE, &cur_prot, &max_prot, VM_INHERIT_NONE);
        }
    }
    if (kr != KERN_SUCCESS) {
        rw = 0;
        kr = vm_remap(mach_task_self(), &rw, (vm_size_t)bytes, 0, VM_FLAGS_ANYWHERE,
                      mach_task_self(), (vm_address_t)rx, FALSE, &cur_prot, &max_prot, VM_INHERIT_NONE);
    }
    if (kr != KERN_SUCCESS) {
        set_status("Failed: vm_remap (%s)", mach_error_string(kr));
        return false;
    }

    kr = vm_protect(mach_task_self(), rw, (vm_size_t)bytes, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        set_status("Failed: vm_protect RW (%s)", mach_error_string(kr));
        vm_deallocate(mach_task_self(), rw, bytes);
        return false;
    }

    WinIosDualMapping m = {(uint8_t *)rw, (uint8_t *)rx, bytes};
    if (!jit_selftest(&m)) {
        vm_deallocate(mach_task_self(), rw, bytes);
        return false;
    }
    *out = m;
    return true;
}

/* Direct CS_DEBUGGED split RX/RW path: works natively on non-TXM chips (such as A14
 * Bionic on iPhone 12 Pro Max) across iOS 17..27 with plain StikDebug / BariStore JIT! */
static bool try_plain_cs_debugged_jit(size_t bytes) {
    const size_t sizes[3] = {bytes, (size_t)192u << 20, (size_t)128u << 20};
    for (int i = 0; i < 3; i++) {
        size_t sz = sizes[i];
        if (i > 0 && sz >= bytes) continue;
        uint8_t *rx = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (rx == MAP_FAILED) continue;

        kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)rx, sz, FALSE,
                                      VM_PROT_READ | VM_PROT_EXECUTE);
        if (kr != KERN_SUCCESS) {
            munmap(rx, sz);
            continue;
        }

        WinIosDualMapping m = {0};
        if (map_rw_alias_and_verify(rx, sz, &m)) {
            g_mapping = m;
            prealloc_ledger_exempt_ram();
            atomic_store(&g_jit_live, true);
            set_status("Live (%zu MiB A14/CS_DEBUGGED JIT, %llu MiB RAM)",
                       sz >> 20, (unsigned long long)(g_guest_ram_bytes >> 20));
            return true;
        }
        munmap(rx, sz);
    }
    return false;
}

bool winios_jit_acquire(size_t bytes, bool detach_after) {
    if (atomic_load(&g_jit_live)) return true;
    winios_jit_install_trap_handler();

    if (bytes == 0) bytes = WINIOS_JIT_DEFAULT_BYTES;
    bytes = (bytes + 0x3fffu) & ~(size_t)0x3fffu;

    if (!winios_jit_is_debugger_attached()) {
        set_status("Waiting for StikDebug / BariStore JIT");
        WINIOS_LOG("acquire: CS_DEBUGGED not set yet");
        return false;
    }

    /* 1. Probe whether StikDebug / BariStore henge-jit.js (universal.js) is actively servicing BRK traps */
    g_expecting_jit_trap = true;
    uint64_t probe = winios_brk_probe();
    g_expecting_jit_trap = false;

    if (probe == 0) {
        /* 2. On non-TXM hardware (iPhone 12 Pro Max A14 Bionic, even on iOS 27), plain
         *    CS_DEBUGGED permits split RX/RW directly without requiring a JS trap script. */
        WINIOS_LOG("brk #0x69 unanswered; attempting direct CS_DEBUGGED split RX/RW (A14/non-TXM)");
        if (try_plain_cs_debugged_jit(bytes)) {
            return true;
        }
        set_status("CS_DEBUGGED set, load henge-jit.js in StikDebug/BariStore");
        WINIOS_LOG("direct RX/RW blocked; requires StikDebug/BariStore henge-jit.js script");
        return false;
    }

    WINIOS_LOG("probe answered: 0x%llx (StikDebug BRK JIT protocol active)", (unsigned long long)probe);

    const size_t sizes[3] = {bytes, (size_t)192u << 20, (size_t)128u << 20};
    for (int s = 0; s < 3; s++) {
        size_t sz = sizes[s];
        if (s > 0 && sz >= bytes) continue;

        void *rx = NULL;
        for (int attempt = 1; attempt <= 3; attempt++) {
            g_expecting_jit_trap = true;
            rx = winios_brk_get_jit_mapping(NULL, sz);
            g_expecting_jit_trap = false;
            if (rx != NULL) break;
            usleep(50 * 1000);
        }
        if (!rx) continue;

        if ((uint64_t)(uintptr_t)rx + sz > WINIOS_JIT_LOW_LIMIT) {
            WINIOS_LOG("RX region %p (%zu MiB) above %#llx limit; trying smaller size",
                       rx, sz >> 20, WINIOS_JIT_LOW_LIMIT);
            vm_deallocate(mach_task_self(), (vm_address_t)rx, sz);
            continue;
        }

        WinIosDualMapping m = {0};
        if (!map_rw_alias_and_verify(rx, sz, &m)) {
            vm_deallocate(mach_task_self(), (vm_address_t)rx, sz);
            continue;
        }

        g_mapping = m;
        prealloc_ledger_exempt_ram();
        atomic_store(&g_jit_live, true);

        if (detach_after) {
            WINIOS_LOG("detaching debugger; %zu MiB RX=%p RW=%p, GuestRAM=%llu MiB stays live",
                       sz >> 20, (void *)m.rx_addr, (void *)m.rw_addr,
                       (unsigned long long)(g_guest_ram_bytes >> 20));
            g_expecting_jit_trap = true;
            winios_brk_jit_detach();
            g_expecting_jit_trap = false;
        }

        set_status("Live (%zu MiB StikDebug JIT, %llu MiB RAM)", sz >> 20,
                   (unsigned long long)(g_guest_ram_bytes >> 20));
        return true;
    }

    set_status("Failed: could not allocate verified RX/RW JIT region");
    return false;
}

bool winios_jit_is_live(void) {
    return atomic_load(&g_jit_live);
}

WinIosDualMapping winios_jit_mapping(void) {
    return g_mapping;
}

void *winios_jit_guest_ram(uint64_t *out_bytes) {
    if (out_bytes) *out_bytes = g_guest_ram_bytes;
    return g_guest_ram;
}

const char *winios_jit_status_text(void) {
    return g_status;
}
