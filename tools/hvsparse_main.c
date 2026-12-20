/* hvsparse pack|pack-zsplit|unpack|unpack-parts: see host/hvsparse.h. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "hvsparse.h"

static void cli_progress(uint64_t done, uint64_t total, void *opaque) {
    (void)opaque;
    static uint64_t last_pct = 999;
    uint64_t pct = total ? (done * 100u) / total : 100u;
    if (pct != last_pct && (pct % 5u == 0u || pct == 100u)) {
        last_pct = pct;
        fprintf(stderr, "\r[hvsparse] %llu%%", (unsigned long long)pct);
        fflush(stderr);
    }
}

int main(int argc, char **argv) {
    if (argc == 4 && !strcmp(argv[1], "pack")) {
        int rc = hv_sparse_pack_progress(argv[2], argv[3], cli_progress, NULL);
        fprintf(stderr, "\n");
        return rc ? 1 : 0;
    }
    if (argc == 5 && !strcmp(argv[1], "pack-zsplit")) {
        uint64_t max_mb = strtoull(argv[4], NULL, 10);
        int parts = hv_sparse_pack_zsplit(argv[2], argv[3], max_mb << 20, cli_progress, NULL);
        fprintf(stderr, "\n");
        if (parts <= 0) return 1;
        printf("Packed %d part(s) with prefix %s\n", parts, argv[3]);
        return 0;
    }
    if (argc == 4 && !strcmp(argv[1], "unpack")) {
        int rc = hv_sparse_unpack(argv[2], argv[3], cli_progress, NULL);
        fprintf(stderr, "\n");
        return rc ? 1 : 0;
    }
    if (argc >= 4 && !strcmp(argv[1], "unpack-parts")) {
        int rc = hv_sparse_unpack_parts((const char *const *)&argv[3], (size_t)(argc - 3), argv[2], cli_progress, NULL);
        fprintf(stderr, "\n");
        return rc ? 1 : 0;
    }
    fprintf(stderr, "usage:\n"
                    "  hvsparse pack SRC DST\n"
                    "  hvsparse pack-zsplit SRC DST_PREFIX MAX_PART_MB\n"
                    "  hvsparse unpack SRC DST\n"
                    "  hvsparse unpack-parts DST PART1 [PART2 ...]\n");
    return 2;
}
