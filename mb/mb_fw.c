/* ============================================================================
 * mb_fw.c -- V4.3 MicroBlaze control-plane coprocessor (general firmware v4)
 *
 * Role: PS->MB command acceptance, layer scheduling, NPU monitoring/watchdog.
 * It does NOT replace the PS for CNN offline inference and does not move
 * image/weight data itself: PS preloads PL DDR3 / W cache and mailbox tables;
 * MB programs NPU registers layer by layer and reports progress/telemetry.
 *
 * Mailbox layout (words):
 *   [0]  doorbell   PS->MB: 0x0001_0001 = run queue, 0x0001_0002 = soft reset
 *   [1]  ack        MB->PS: 0x600D_0000 | last layer/desc | (err << 24)
 *   [2]  heartbeat  MB->PS: 10 Hz software liveness tick (from PERF_CYCLE)
 *   [3]  telemetry  id_low16 | wd_error_count<<16
 *   [4]  progress   MB->PS: current layer id (layer mode) or descriptor index
 *   [5]  last_cyc   last DMA_CYC (or 0)
 *   [6]  magic      0x4D42_0003
 *   [7]  NPU ID
 *   [8]  q_head     next descriptor index (MB updates)
 *   [9]  q_tail     total descriptor count (PS sets)
 *   [10] status/flags: bit0 run, bit1 error, bit2 done
 *   [11] MB busy cycles (FCLK0, PERF_CYCLE 0x140)
 *   [12] MB total cycles (FCLK0)
 *   [13] completed jobs (doorbell runs)
 *   [14] layer_count (PS sets before doorbell; 0 = legacy flat descriptor mode)
 *   [15] NPU monitor: [15:0]=NPU STATUS, [23:16]=STALL low8, [31:24]=ERR flags
 *   [16..911] descriptor table, 8 words each (max 112 descriptors)
 *      d[0] type:
 *        1 = im2col (zero-copy to abuf, M<=64)
 *            d[1]=H d[2]=W d[3]=C d[4]=R d[5]=S d[6]={stride,pad} d[7]=ignore
 *        2 = GEMM
 *            d[1]=A PL-DDR3 addr, d[2]=W PL-DDR3 addr, d[3]=K (8..2048, mult 8)
 *            d[4]=abuf page, d[5]=W-cache base step
 *            d[6] flags: bit0 skip_w (W cache resident), bit1 host_gemm
 *                        (run on resident abuf A, no DMA)
 *            d[7]=C PL-DDR3 addr for DMA C store
 *        3 = SET_QTBL
 *            d[1]=QCTRL (0=bypass,1=requant,3=requant+ReLU), d[2]=CPOST
 *            d[3]=mode: 0=copy 48ch table from mailbox staging, 1=scalar
 *            d[4]=mul, d[5]=add (mode=1)
 *        4 = HOST_GEMM (same fields as type2 with host_gemm forced)
 *   [912..927] layer table, up to 16 entries (used when word14 layer_count>0):
 *      entry = start_desc[7:0] | count[15:8] | layer_id[31:16]
 *      MB executes the table entries in order (MB-owned layer sequencing) and
 *      reports layer_id in word4.
 *   [928..1023] 96-word per-channel 48 x (mul, add) QTBL staging:
 *      word 928+2*n = mul[n], 929+2*n = add[n]
 * ==========================================================================*/
#define R(o)       (*(volatile unsigned int *)(0x43C00000u + (o)))
#define MBX(i)     (*(volatile unsigned int *)(0x43C10000u + 4u * (i)))

/* NPU register offsets */
#define A_CTRL     0x004u
#define A_STATUS   0x008u
#define A_K        0x00Cu
#define A_PAGE     0x010u
#define A_KSTEP    0x014u
#define A_STALL    0x018u
#define A_QCTRL    0x038u
#define D_CTRL     0x040u
#define D_STATUS   0x044u
#define D_A        0x048u
#define D_W        0x04Cu
#define D_C        0x050u
#define D_CYC      0x054u
#define A_CPOST    0x060u
#define W_BASE     0x05Cu
#define I_JUMP     0x03Cu
#define I_SC       0x068u
#define I_OSTEP    0x06Cu
#define I_STATUS   0x0C8u
#define I_H        0x0D8u
#define I_W        0x0DCu
#define I_C        0x0E0u
#define I_RS       0x0E4u
#define I_CFG      0x0E8u
#define I_OH       0x0ECu
#define I_OW       0x0F0u
#define I_BASE     0x0F4u
#define I_M        0x0F8u
#define I_CTRL     0x0FCu
#define A_QTBL     0x200u
#define A_PERF_CYCLE 0x140u

#define MAGIC      0x4D420003u
#define ACK        0x600D0000u
#define DBT_RUN    0x00010001u
#define DBT_RESET  0x00010002u
#define DESC_BASE  16u
#define DESC_MAX   112u
#define LAYER_TBL  912u
#define MAX_LAYERS 16u
#define QTBL_STAGE 928u
#define HB_CYCLES  16666667u          /* 10 Hz at FCLK0 166.667 MHz */

static unsigned int id;
static unsigned int wd;               /* watchdog/timeout/error count */
static unsigned int busy_cyc, total_cyc, last_cyc, jobs;
static unsigned int hb, hb_acc;

static int wait_done(unsigned int st_reg, unsigned int busy_mask, unsigned int done_mask,
                     unsigned int limit, unsigned int *out)
{
    unsigned int st = 0, i;
    for (i = 0; i < limit; i++) {
        st = R(st_reg);
        if (st & done_mask) { if (out) *out = st; return 0; }
    }
    if (out) *out = st;
    (void)busy_mask;
    wd++;
    return -1;                        /* watchdog timeout */
}

static void update_monitor(void)
{
    unsigned int st = R(A_STATUS);
    unsigned int stall = R(A_STALL);
    MBX(15) = (st & 0xFFFFu) | ((stall & 0xFFu) << 16) | (((st >> 8) & 0xFFu) << 24);
}

/* ---------- one im2col descriptor (payload already in d[]) ---------------- */
static int run_im2col(volatile unsigned int *d)
{
    unsigned int H = d[1], W = d[2], C = d[3], Rr = d[4], Ss = d[5];
    unsigned int cfg = d[6], stride = cfg >> 8, pad = cfg & 0xFFu;
    int OW, OH, K, NW, M;
    unsigned int st;

    if (!H || !W || !C || !Rr || !Ss || !stride) return -1;
    OW = ((int)W + 2 * (int)pad - (int)Ss) / (int)stride + 1;
    OH = ((int)H + 2 * (int)pad - (int)Rr) / (int)stride + 1;
    if (OW <= 0 || OH <= 0) return -1;
    K  = (int)Rr * (int)Ss * (int)C;
    NW = (K + 7) / 8;
    M  = OW * OH;
    if (M > 64) return -1;            /* zero-copy bank limit */

    R(I_H) = H; R(I_W) = W; R(I_C) = C;
    R(I_RS) = (Rr << 8) | Ss;
    R(I_CFG) = cfg;
    R(I_OH) = (unsigned int)OH;
    R(I_OW) = (unsigned int)OW;
    R(I_M) = (unsigned int)M;
    R(I_BASE) = (unsigned int)((-(int)pad) * (int)W * (int)C + (-(int)pad) * (int)C);
    R(I_SC) = (unsigned int)((int)stride * (int)C);
    R(I_OSTEP) = (unsigned int)((int)stride * (int)W * (int)C - (OW - 1) * (int)stride * (int)C);
    R(I_JUMP) = (unsigned int)((int)W * (int)C - (int)Ss * (int)C + 1);
    __sync_synchronize();
    R(I_CTRL) = 0x3u;                 /* bit0 start, bit1 zero-copy -> abuf */
    return wait_done(I_STATUS, 1u, 2u, 2000000u, &st);
}

/* ---------- set hardware requant table + QCTRL/CPOST --------------------- */
static int run_set_qtbl(volatile unsigned int *d)
{
    unsigned int qctrl = d[1], cpost = d[2], mode = d[3];
    unsigned int mul = d[4], add = d[5];
    unsigned int n;
    for (n = 0; n < 48u; n++) {
        unsigned int m, a;
        if (mode == 0u) {
            m = MBX(QTBL_STAGE + 2u * n);
            a = MBX(QTBL_STAGE + 2u * n + 1u);
        } else {
            m = mul;
            a = add;
        }
        R(A_QTBL + n * 8u) = m;
        R(A_QTBL + n * 8u + 4u) = a;
    }
    R(A_QCTRL) = qctrl;
    R(A_CPOST) = cpost;
    __sync_synchronize();
    return 0;
}

/* ---------- one GEMM descriptor (DMA path or resident-A host path) -------- */
static int run_gemm(volatile unsigned int *d, unsigned int force_host)
{
    unsigned int a = d[1], w = d[2], k = d[3], page = d[4], wstep = d[5];
    unsigned int flags = d[6] | (force_host ? 2u : 0u);
    unsigned int st = 0;
    if ((k < 8u) || (k > 2048u) || (k & 7u)) return -1;
    if (wstep >= 8192u) return -1;
    R(A_K) = k;
    R(A_PAGE) = page & 1u;
    R(W_BASE) = wstep;
    if (flags & 2u) {                 /* host GEMM on resident A/W tile */
        __sync_synchronize();
        R(A_CTRL) = 1u;
        if (wait_done(A_STATUS, 1u, 2u, 4000000u, &st)) return -1;
        if ((st >> 8) & 0xFFu) { wd++; return -1; }
        return 0;
    }
    R(D_A) = a;
    R(D_W) = w;
    if (d[7] != 0u) R(D_C) = d[7];
    __sync_synchronize();
    R(D_CTRL) = 1u | ((flags & 1u) ? 2u : 0u);
    if (wait_done(D_STATUS, 1u, 2u, 4000000u, &st)) return -1;
    if (st & 4u) { wd++; return -1; }
    /* DMA D_RUN already ran the GEMM and D_STORE_C saved C; do not issue a
     * redundant second host GEMM. */
    MBX(5) = R(D_CYC);
    return 0;
}

static int run_desc(unsigned int idx)
{
    volatile unsigned int *d = (volatile unsigned int *)(0x43C10000u + 4u * (DESC_BASE + 8u * idx));
    unsigned int t = d[0];
    int rc;
    switch (t) {
    case 1u: rc = run_im2col(d); break;
    case 2u: rc = run_gemm(d, 0u); break;
    case 3u: rc = run_set_qtbl(d); break;
    case 4u: rc = run_gemm(d, 2u); break;
    default: rc = -1; break;
    }
    update_monitor();
    return rc;
}

int main(void)
{
    id = R(0);
    MBX(0) = 0u;
    MBX(1) = 0u;
    MBX(4) = 0u;
    MBX(5) = 0u;
    MBX(6) = MAGIC;
    MBX(7) = id;
    MBX(8) = 0u;
    MBX(9) = 0u;
    MBX(10) = 0u;
    MBX(11) = 0u; MBX(12) = 0u; MBX(13) = 0u;
    MBX(14) = 0u;
    MBX(15) = 0u;
    last_cyc = R(A_PERF_CYCLE);
    wd = 0u;
    busy_cyc = 0u;
    total_cyc = 0u;
    jobs = 0u;
    hb_acc = 0u;
    hb = 0u;

    for (;;) {
        unsigned int cmd = MBX(0);
        unsigned int ncyc = R(A_PERF_CYCLE);
        unsigned int dt = ncyc - last_cyc;
        total_cyc += dt;
        last_cyc = ncyc;
        hb_acc += dt;
        if (hb_acc >= HB_CYCLES) {
            hb += hb_acc / HB_CYCLES;
            hb_acc %= HB_CYCLES;
        }
        MBX(2) = hb;
        MBX(3) = (id & 0xFFFFu) | (wd << 16);
        MBX(11) = busy_cyc;
        MBX(12) = total_cyc;
        MBX(13) = jobs;
        update_monitor();

        if (cmd == DBT_RESET) {
            MBX(8) = 0u; MBX(9) = 0u; MBX(10) = 0u; MBX(1) = 0u;
            MBX(0) = 0u; wd = 0;
            continue;
        }

        if (cmd == DBT_RUN) {
            unsigned int tail = MBX(9), nlayers = MBX(14), ok = 1;
            unsigned int j0 = R(A_PERF_CYCLE);
            unsigned int last_id = 0;
            MBX(1) = 0u;
            MBX(10) = 1u;             /* run */
            if (tail > DESC_MAX || nlayers > MAX_LAYERS) {
                MBX(1) = ACK | (1u << 24) | (tail & 0xFFu);
                MBX(10) = 3u;
                MBX(0) = 0u;
                continue;
            }
            if (nlayers == 0u) {
                /* legacy flat descriptor queue */
                for (unsigned int i = MBX(8); i < tail; i++) {
                    MBX(4) = i;
                    if (run_desc(i)) {
                        ok = 0; MBX(1) = ACK | (1u << 24) | (i & 0xFFu); break;
                    }
                    MBX(8) = i + 1u;
                }
                if (ok) last_id = MBX(8) & 0xFFu;
            } else {
                /* MB layer-table scheduler: run each layer's descriptor block
                 * in table order and report the true layer id in word4. */
                for (unsigned int li = 0; li < nlayers && ok; li++) {
                    unsigned int ent = MBX(LAYER_TBL + li);
                    unsigned int st_i = ent & 0xFFu;
                    unsigned int cnt  = (ent >> 8) & 0xFFu;
                    unsigned int lid  = (ent >> 16) & 0xFFFFu;
                    if ((st_i + cnt) > tail) { ok = 0; MBX(1) = ACK | (1u << 24) | (li & 0xFFu); break; }
                    MBX(4) = lid;
                    last_id = lid;
                    for (unsigned int k = 0; k < cnt; k++) {
                        unsigned int di = st_i + k;
                        if (run_desc(di)) {
                            ok = 0; MBX(1) = ACK | (1u << 24) | (li & 0xFFu); break;
                        }
                        MBX(8) = di + 1u;
                    }
                }
                if (ok) MBX(1) = ACK | (last_id & 0xFFu);
            }
            {
                unsigned int j1 = R(A_PERF_CYCLE);
                busy_cyc += j1 - j0;
                total_cyc += j1 - last_cyc;
                last_cyc = j1;
                jobs++;
                MBX(11) = busy_cyc;
                MBX(12) = total_cyc;
                MBX(13) = jobs;
            }
            if (ok && nlayers == 0u) MBX(1) = ACK | (MBX(8) & 0xFFu);
            MBX(10) = ok ? 5u : 3u;   /* done|run / error|run */
            MBX(0) = 0u;
            wd = 0;
            continue;
        }
    }
}
