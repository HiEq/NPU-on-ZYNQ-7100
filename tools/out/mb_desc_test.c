/* mb_desc_test.c -- PS-side test of the general MB firmware mailbox protocol:
 *  - layer table scheduling (2 layers)
 *  - type3 scalar QTBL
 *  - type2 DMA GEMM (skip_w=1) using preloaded wide layer0/image0 A + W cache
 *  - type4 host GEMM on resident A with next W group
 * Verifies cbuf row0 first 8 values of each group and mailbox ACK/monitor.
 */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>

static volatile uint32_t *npu, *mbx;
static void *map_page(uint32_t base)
{
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    void *p;
    if (fd < 0) return MAP_FAILED;
    p = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
    close(fd);
    return p;
}
static inline void nwr(uint32_t o, uint32_t v) { npu[o / 4] = v; }
static inline uint32_t nrd(uint32_t o) { return npu[o / 4]; }

int main(void)
{
    static const int exp0[8] = {0, 2, 0, 0, 3, 4, 11, 1};
    static const int exp1[8] = {2, 0, 0, 1, 0, 1, 0, 1};
    int i, n, bad = 0;
    npu = (volatile uint32_t *)map_page(0x43C00000UL);
    mbx = (volatile uint32_t *)map_page(0x43C10000UL);
    if (npu == MAP_FAILED || mbx == MAP_FAILED) { printf("MAP_FAILED\n"); return 1; }
    /* doorbell reset */
    mbx[0] = 0x00010002u;
    usleep(20000);
    while (mbx[0] != 0) usleep(1000);
    /* layer table: layer id 5 -> desc 0..1; layer id 2 -> desc 2 */
    mbx[912] = 0u | (2u << 8) | (5u << 16);
    mbx[913] = 2u | (1u << 8) | (2u << 16);
    /* desc0: type3 scalar QTBL mul=1924 add=0 qctrl=3 cpost=0 */
    mbx[16 + 0] = 3u; mbx[17] = 3u; mbx[18] = 0u; mbx[19] = 1u;
    mbx[20] = 1924u; mbx[21] = 0u; mbx[22] = 0u; mbx[23] = 0u;
    /* desc1: type2 DMA GEMM skip_w=1 W_BASE=0 K=56 A=0 C=0x180000 */
    mbx[16 + 8] = 2u; mbx[16 + 9] = 0u; mbx[16 + 10] = 0u; mbx[16 + 11] = 56u;
    mbx[16 + 12] = 0u; mbx[16 + 13] = 0u; mbx[16 + 14] = 1u; mbx[16 + 15] = 0x00180000u;
    /* desc2: type4 host GEMM on resident A, W_BASE=56 K=56 page0 */
    mbx[16 + 16] = 4u; mbx[16 + 17] = 0u; mbx[16 + 18] = 0u; mbx[16 + 19] = 56u;
    mbx[16 + 20] = 0u; mbx[16 + 21] = 56u; mbx[16 + 22] = 0u; mbx[16 + 23] = 0u;
    mbx[9] = 3u;
    mbx[14] = 2u;
    mbx[8] = 0u;
    mbx[1] = 0u;
    __sync_synchronize();
    mbx[0] = 0x00010001u;
    usleep(100000);
    for (i = 0; i < 2000; i++) {
        uint32_t st = mbx[10];
        if (st & 4u) break;
        usleep(1000);
    }
    printf("ACK=0x%08x status=0x%08x prog=%u head=%u jobs=%u mon=0x%08x\n",
           mbx[1], mbx[10], mbx[4], mbx[8], mbx[13], mbx[15]);
    if (mbx[1] != 0x600d0002u) { printf("ACK_BAD\n"); bad++; }
    if (mbx[4] != 2u) { printf("PROG_BAD\n"); bad++; }
    /* cbuf = last GEMM result = group1 row0 first 8 */
    nwr(0x124, 0u);
    __sync_synchronize();
    for (n = 0; n < 8; n++) {
        int got = (int)nrd(0x12C);
        printf("G1[%d]=%d exp=%d\n", n, got, exp1[n]);
        if (got != exp1[n]) bad++;
    }
    /* re-run host group0 to check group0 values via resident A still page0 */
    volatile uint32_t *d = &mbx[16 + 8];
    d[6] = 3u; /* skip_w + host */
    d[5] = 0u; /* W_BASE=0 */
    mbx[912] = 0u | (2u << 8) | (7u << 16);
    mbx[14] = 1u; mbx[9] = 3u; mbx[8] = 0u; mbx[1] = 0u;
    __sync_synchronize();
    mbx[0] = 0x00010001u;
    usleep(50000);
    for (i = 0; i < 2000; i++) {
        if (mbx[10] & 4u) break;
        usleep(1000);
    }
    printf("ACK2=0x%08x prog=%u mon=0x%08x\n", mbx[1], mbx[4], mbx[15]);
    nwr(0x124, 0u);
    __sync_synchronize();
    for (n = 0; n < 8; n++) {
        int got = (int)nrd(0x12C);
        printf("G0[%d]=%d exp=%d\n", n, got, exp0[n]);
        if (got != exp0[n]) bad++;
    }
    printf(bad ? "MB_DESC_TEST_FAIL bad=%d\n" : "MB_DESC_TEST_PASS\n", bad);
    return bad ? 2 : 0;
}
