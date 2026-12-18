/* npu_wide_preload.c -- PS-side preload only for the wide-CNN MB firmware.
 * Loads 8088 weight steps into the NPU W cache from /tmp/wide_weights.bin and
 * the A tile blob into PL DDR3 via ddrwin from /tmp/wide_activations.bin,
 * then verifies DDR content and exits.  The MB firmware then runs the loop.
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>

#define NPU_BASE    0x43C00000UL
#define DDRWIN_BASE 0x80000000UL
static volatile uint32_t *npu, *ddr;
static inline void nwr(uint32_t o, uint32_t v) { npu[o / 4] = v; }
#define R_W_BASE  0x05C
#define R_W_K     0x114
#define R_W_OFF   0x118
#define R_W_LO    0x11C
#define R_W_HI    0x120

static void *map_page(uint32_t base)
{
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    void *p;
    if (fd < 0) return MAP_FAILED;
    p = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
    close(fd);
    return p;
}

int main(void)
{
    static const int gsteps[10] = {56, 56, 56, 1296, 1296, 1296,
                                   1296, 1296, 1296, 144};
    FILE *f;
    unsigned char row[48];
    uint32_t base = 0, steps = 0;
    int gi, k;
    npu = (volatile uint32_t *)map_page(NPU_BASE);
    ddr = (volatile uint32_t *)map_page(DDRWIN_BASE);
    if (npu == MAP_FAILED || ddr == MAP_FAILED) { printf("MAP_FAILED\n"); return 1; }
    printf("NPU_ID=0x%08x W_CACHE=%u\n", npu[0], npu[0x064 / 4]);
    f = fopen("/tmp/wide_weights.bin", "rb");
    if (!f) { perror("weights"); return 1; }
    for (gi = 0; gi < 10; gi++) {
        nwr(R_W_BASE, base);
        nwr(R_W_K, 0);
        nwr(R_W_OFF, 0);
        for (k = 0; k < gsteps[gi]; k++) {
            int j, b;
            if (fread(row, 1, 48, f) != 48) { printf("short weights\n"); return 1; }
            for (j = 0; j < 6; j++) {
                uint64_t v = 0;
                for (b = 0; b < 8; b++) v |= (uint64_t)row[j * 8 + b] << (8 * b);
                nwr(R_W_LO, (uint32_t)v);
                nwr(R_W_HI, (uint32_t)(v >> 32));
            }
            steps++;
        }
        base += (uint32_t)gsteps[gi];
    }
    fclose(f);
    __sync_synchronize();
    printf("WLOAD groups=10 steps=%u ok\n", steps);

    f = fopen("/tmp/wide_activations.bin", "rb");
    if (!f) { perror("acts"); return 1; }
    {
        unsigned char buf[4096];
        size_t n, i;
        ddr[0x04 / 4] = 0u;
        __sync_synchronize();
        while ((n = fread(buf, 1, sizeof(buf), f)) != 0) {
            for (i = 0; i + 4 <= n; i += 4) {
                uint32_t v = (uint32_t)buf[i] | ((uint32_t)buf[i + 1] << 8) |
                             ((uint32_t)buf[i + 2] << 16) | ((uint32_t)buf[i + 3] << 24);
                ddr[0x08 / 4] = v;
            }
            __sync_synchronize();
        }
    }
    fclose(f);
    f = fopen("/tmp/wide_activations.bin", "rb");
    if (f) {
        uint32_t bad = 0, words = 0, first = 0xFFFFFFFFu;
        unsigned char b4[4];
        __sync_synchronize();
        ddr[0x04 / 4] = 0u;
        __sync_synchronize();
        for (;;) {
            uint32_t exp, rdv;
            if (fread(b4, 1, 4, f) != 4) break;
            exp = (uint32_t)b4[0] | ((uint32_t)b4[1] << 8) |
                  ((uint32_t)b4[2] << 16) | ((uint32_t)b4[3] << 24);
            rdv = ddr[0x08 / 4];
            if (rdv != exp) {
                if (first == 0xFFFFFFFFu) first = words;
                bad++;
            }
            words++;
        }
        fclose(f);
        printf("AVERIFY words=%u bad=%u first_bad=%d\n", words, bad,
               first == 0xFFFFFFFFu ? -1 : (int)first);
        if (bad) return 2;
    }
    printf("ALOAD to PL_DDR3 ok\nPRELOAD_DONE\n");
    fflush(stdout);
    return 0;
}
