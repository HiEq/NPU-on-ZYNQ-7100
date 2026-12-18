/* npu_wide_run.c -- high-occupancy wide-channel CNN inference runner (V4.3).
 *
 * Weights for all 3 groups of the 3 conv layers + FC (8088 steps) are loaded
 * once into the NPU W cache from /tmp/wide_weights.bin.  Pre-staged int8 A
 * tiles for 8 MNIST test images are loaded into PL DDR3 through ddrwin from
 * /tmp/wide_activations.bin.  Every forward pass:
 *   - for each conv layer: program one shared per-tensor requant table, then
 *     for each image load A once via DMA (skip_w=1; group0 GEMM + C store),
 *     then run output groups 1 and 2 back-to-back on the resident A tile via
 *     host R_CTRL (no A reload / C store) -> high GEMM duty cycle
 *   - final FC (K=144, QCTRL=0 raw int32) via DMA, read C_AUTO on first pass
 *     and compare exact logits with PC reference
 *   - first pass also checks FNV1a32 of layer group0 output for image0
 * Built on board: gcc -O2 -I/tmp -o /tmp/npu_wide_run /tmp/npu_wide_run.c
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <time.h>

#include "wide_plan.h"

#define NPU_BASE   0x43C00000UL
#define DDRWIN_BASE 0x80000000UL

static volatile uint32_t *npu, *ddr;

static inline void nwr(uint32_t o, uint32_t v) { npu[o / 4] = v; }
static inline uint32_t nrd(uint32_t o) { return npu[o / 4]; }

#define R_CTRL        0x004
#define R_STATUS      0x008
#define R_K           0x00C
#define R_PAGE        0x010
#define R_QCTRL       0x038
#define R_DMA_CTRL    0x040
#define R_DMA_STATUS  0x044
#define R_DMA_A       0x048
#define R_DMA_W       0x04C
#define R_DMA_C       0x050
#define R_W_BASE      0x05C
#define R_CPOST       0x060
#define R_W_K         0x114
#define R_W_OFF       0x118
#define R_W_LO        0x11C
#define R_W_HI        0x120
#define R_C_OFF       0x124
#define R_C_AUTO      0x12C
#define R_QTBL        0x200

static void *map_page(uint32_t base)
{
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    void *p;
    if (fd < 0) return MAP_FAILED;
    p = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
    close(fd);
    return p;
}

static int wait_clear_set(uint32_t off, uint32_t mask, uint32_t limit)
{
    uint32_t spins = 0;
    while (nrd(off) & mask) {
        if (++spins > 2000000u)
            return -1;                  /* done never cleared: start missed/stuck */
    }
    spins = 0;
    while (!(nrd(off) & mask)) {
        if (++spins > limit)
            return -2;                  /* done never set */
    }
    return 0;
}

static void load_wcache(const char *path)
{
    /* W cache is organized in groups: c1 g0..2 (56 steps each),
     * c2 g0..2 / c3 g0..2 (1296 steps each), fc (144 steps).
     * The host write pointer r_w_k wraps at K_BYTES=2048, so program
     * W_BASE for each group (all groups are <=2048 steps). */
    static const int gsteps[10] = {56, 56, 56, 1296, 1296, 1296,
                                   1296, 1296, 1296, 144};
    FILE *f = fopen(path, "rb");
    unsigned char row[48];
    uint32_t base = 0, steps = 0;
    int gi, k;
    if (!f) { perror(path); exit(1); }
    for (gi = 0; gi < 10; gi++) {
        nwr(R_W_BASE, base);
        nwr(R_W_K, 0);
        nwr(R_W_OFF, 0);
        for (k = 0; k < gsteps[gi]; k++) {
            int j;
            if (fread(row, 1, 48, f) != 48) {
                fprintf(stderr, "short weights at step %u\n", steps);
                exit(1);
            }
            for (j = 0; j < 6; j++) {
                uint64_t v = 0;
                int b;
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
    fflush(stdout);
}

static void load_pl_ddr(const char *path)
{
    FILE *f = fopen(path, "rb");
    unsigned char buf[4096];
    size_t n, i;
    if (!f) { perror(path); exit(1); }
    ddr[0x04 / 4] = 0u;                 /* WIN_ADDR = 0 */
    __sync_synchronize();
    while ((n = fread(buf, 1, sizeof(buf), f)) != 0) {
        for (i = 0; i + 4 <= n; i += 4) {
            uint32_t v = (uint32_t)buf[i] | ((uint32_t)buf[i + 1] << 8) |
                         ((uint32_t)buf[i + 2] << 16) | ((uint32_t)buf[i + 3] << 24);
            ddr[0x08 / 4] = v;          /* WIN_DATA write, auto-inc */
        }
        __sync_synchronize();
    }
    fclose(f);
    /* readback verify */
    f = fopen(path, "rb");
    if (f) {
        uint32_t bad = 0, words = 0, first = 0xFFFFFFFFu;
        unsigned char b4[4];
        __sync_synchronize();
        ddr[0x04 / 4] = 0u;
        __sync_synchronize();
        for (;;) {
            size_t got = fread(b4, 1, 4, f);
            uint32_t exp, rdv;
            if (got != 4) break;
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
        fflush(stdout);
    }
    printf("ALOAD to PL_DDR3 ok\n");
    fflush(stdout);
}

static void prog_qtbl(int l)
{
    int n;
    for (n = 0; n < 48; n++) {
        nwr(R_QTBL + n * 8, (uint32_t)wide_qmul[l]);
        nwr(R_QTBL + n * 8 + 4, (uint32_t)wide_qadd[l]);
    }
    nwr(R_QCTRL, 3);
    __sync_synchronize();
}

static int dma_go(uint32_t a_addr, int wbase, int k, int qctl)
{
    int rc = 0, try;
    nwr(R_W_BASE, (uint32_t)wbase);
    nwr(R_K, (uint32_t)k);
    nwr(R_PAGE, 0);
    nwr(R_CPOST, 0);
    nwr(R_QCTRL, (uint32_t)qctl);
    __sync_synchronize();
    nwr(R_DMA_A, a_addr);
    nwr(R_DMA_W, 0);
    nwr(R_DMA_C, WIDE_C_SCRATCH);
    __sync_synchronize();
    for (try = 0; try < 3; try++) {
        nwr(R_DMA_CTRL, 1u | 2u);       /* start + skip_w (W cache resident) */
        rc = wait_clear_set(R_DMA_STATUS, 2u, 50000000u);
        if (rc == 0)
            break;
        printf("DMA_RETRY try=%d rc=%d dma_st=0x%08x st=0x%08x\n",
               try, rc, nrd(R_DMA_STATUS), nrd(R_STATUS));
        fflush(stdout);
    }
    if (rc) return -10;
    if (nrd(R_DMA_STATUS) & 4u) return -11;
    return 0;
}

static int manual_go(int wbase, int k, int qctl)
{
    int rc = 0, try;
    nwr(R_W_BASE, (uint32_t)wbase);
    nwr(R_K, (uint32_t)k);
    nwr(R_PAGE, 0);
    nwr(R_CPOST, 0);
    nwr(R_QCTRL, (uint32_t)qctl);
    __sync_synchronize();
    for (try = 0; try < 3; try++) {
        nwr(R_CTRL, 1u);
        rc = wait_clear_set(R_STATUS, 2u, 5000000u);
        if (rc == 0)
            break;
        printf("MAN_RETRY try=%d rc=%d st=0x%08x dma_st=0x%08x\n",
               try, rc, nrd(R_STATUS), nrd(R_DMA_STATUS));
        fflush(stdout);
    }
    if (rc) return -20;
    if ((nrd(R_STATUS) >> 8) & 0xFFu) return -21;
    return 0;
}

static void dbg_c(const char *tag, int l, int g)
{
    int n;
    nwr(R_C_OFF, 0);
    __sync_synchronize();
    printf("DBG %s l=%d g=%d:", tag, l, g);
    for (n = 0; n < 8; n++)
        printf(" %d", (int)(int32_t)nrd(R_C_AUTO));
    printf(" | st=%08x run=%u kst=%u stall=%u dcyc=%u dcalc=%u mac=%u\n",
           nrd(R_STATUS), nrd(0x034), nrd(0x014), nrd(0x018),
           nrd(0x054), nrd(0x058), nrd(0x144));
    fflush(stdout);
}

static uint32_t hash_group0(int mimg)
{
    uint32_t h = 2166136261u;
    int r, n;
    usleep(20);
    for (r = 0; r < mimg; r++) {
        nwr(R_C_OFF, (uint32_t)(r * 48));
        __sync_synchronize();
        for (n = 0; n < 48; n++) {
            uint32_t v = nrd(R_C_AUTO);
            h ^= (v & 0xFFu);
            h *= 16777619u;
        }
    }
    return h;
}

static int verify_fc(void)
{
    int i, n, bad = 0;
    for (i = 0; i < WIDE_NIMG; i++) {
        nwr(R_C_OFF, (uint32_t)(i * 48));
        __sync_synchronize();
        for (n = 0; n < 10; n++) {
            int32_t got = (int32_t)nrd(R_C_AUTO);
            if (got != (int32_t)wide_expected_c[i][n]) {
                if (bad < 6)
                    fprintf(stderr, "FC_MISMATCH img=%d n=%d got=%d exp=%d\n",
                            i, n, (int)got, (int)wide_expected_c[i][n]);
                bad++;
            }
        }
    }
    return bad;
}

int main(void)
{
    int pass = 0, verified = 0;
    npu = (volatile uint32_t *)map_page(NPU_BASE);
    ddr = (volatile uint32_t *)map_page(DDRWIN_BASE);
    if (npu == MAP_FAILED || ddr == MAP_FAILED) {
        fprintf(stderr, "MAP_FAILED\n");
        return 1;
    }
    printf("NPU_ID=0x%08x W_CACHE=%u DMA_STATUS0=0x%08x STATUS0=0x%08x\n",
           nrd(0x000), nrd(0x064), nrd(R_DMA_STATUS), nrd(R_STATUS));
    fflush(stdout);
    load_wcache("/tmp/wide_weights.bin");
    load_pl_ddr("/tmp/wide_activations.bin");
    nwr(R_CPOST, 0);
    nwr(R_QCTRL, 0);
    __sync_synchronize();

    for (;;) {
        int l, i, g, rc;
        uint32_t lhash[3][3];
        for (l = 0; l < WIDE_NLAYERS; l++) {
            prog_qtbl(l);
            for (i = 0; i < WIDE_NIMG; i++) {
                uint32_t a_addr = wide_layer_base[l] + (uint32_t)i * wide_tile_bytes[l];
                rc = dma_go(a_addr, wide_wbase[l], wide_k[l], 3);
                if (rc) {
                    fprintf(stderr, "DMA_ERR l=%d i=%d rc=%d st=0x%08x dma=0x%08x\n",
                            l, i, rc, nrd(R_STATUS), nrd(R_DMA_STATUS));
                    return 2;
                }
                if (!verified && i == 0) {
                    __sync_synchronize();
                    lhash[l][0] = hash_group0(wide_mimg[l]);
                }
                for (g = 1; g < 3; g++) {
                    rc = manual_go(wide_wbase[l] + g * wide_k[l], wide_k[l], 3);
                    if (rc) {
                        fprintf(stderr, "GEMM_ERR l=%d i=%d g=%d rc=%d st=0x%08x dma=0x%08x\n",
                                l, i, g, rc, nrd(R_STATUS), nrd(R_DMA_STATUS));
                        return 3;
                    }
                    if (!verified && i == 0) {
                        __sync_synchronize();
                        lhash[l][g] = hash_group0(wide_mimg[l]);
                    }
                }
            }
        }
        /* final FC: raw int32 logits, 8 image rows in one GEMM */
        rc = dma_go(WIDE_FC_A_BASE, WIDE_FC_WBASE, WIDE_FC_K, 0);
        if (rc) { fprintf(stderr, "DMA_FC_ERR rc=%d\n", rc); return 4; }
        if (!verified) {
            int fbad, ok = 0;
            __sync_synchronize();
            fbad = verify_fc();
            for (l = 0; l < 3; l++)
                for (g = 0; g < 3; g++)
                    ok += (lhash[l][g] == wide_layer_hash[l][g]);
            printf("WIDE_VERIFY layer_hash=%d/9 fc_logits_bad=%d\n", ok, fbad);
            fflush(stdout);
            verified = 1;
        }
        pass++;
        if ((pass % 5000) == 0) {
            printf("WIDE_PASS pass=%d\n", pass);
            fflush(stdout);
        }
    }
}
