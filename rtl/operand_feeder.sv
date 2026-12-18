// ============================================================================
// operand_feeder.sv —— 操作数供给：abuf/wbuf + 喂入 FSM
// 对应 docs/interface-draft.md §6.1（k 步握手）、§6.5（操作数布局）
//
// 职责：
//   1) 持有一块激活缓冲（abuf，乒乓两页）和一块权重缓冲（wbuf，权重常驻）
//   2) 一次"喂入"把 K 个 k 步按序推给阵列：op_valid / op_k_first / op_k_last
//   3) 背压：op_ready（阵列侧）与 stall_in（输出级 / 测试注入）任一为低 ->
//      本模块保持操作数与 rd_k 不变，且 op_valid 拉低（阵列那一拍不计数）
//   4) 计数器：cnt_kstep（被吃掉的 k 步数，必须 == K）、cnt_stall（被停顿的拍数）
//
// 时序（读延迟 1 拍，与 abuf/wbuf 一致）：
//   T 拍给 rd_k / op_ready 组合 -> T+1 拍 op_* 数据有效
//   op_k_first 只在 k=0 那拍、op_k_last 只在 k=K-1 那拍，都会保持到被吃掉
//
// 约束：
//   * K >= 1，且 K_BYTES 必须是 8 的倍数（写口是 8 字节/beat）
//   * drain（读回累加器）必须在 feed_done 之后，喂入期间不要 drain
//   * cfg_start 在 feed_busy 期间会被忽略（不会打断当前喂入）
// ============================================================================
`timescale 1ns/1ps

module operand_feeder #(
    parameter int N_BANKS = 64,       // = 逻辑行数（R_TILES*TILE*PB）
    parameter int W_BYTES = 48,       // = C_TILES*TILE
    parameter int K_BYTES = 512,      // k 方向深度（字节，8 的倍数）
    // 分发网络：每个 tile 一份本地 abuf/wbuf，BRAM 读口只驱动本 tile。
    // 这样 wbuf BRAM 输出到 PE 的 7 ns 长线被复制到 6 个局部区域，
    // 不再是一根全局广播线。TILE/PACK/R_TILES/C_TILES 必须与阵列一致。
    parameter int TILE    = 16,
    parameter bit PACK    = 1'b1,
    parameter int R_TILES = 2,
    parameter int C_TILES = 3,
    // V4.0：权重缓存总容量 = NPAGE*K_BYTES 个 step（平铺，读写共用一个基址）
    parameter int W_PAGES = 2,
    parameter int WCW     = $clog2(W_PAGES*K_BYTES)
) (
    input  logic                          clk,
    input  logic                          rst_n,

    // ---- 控制 ------------------------------------------------------------
    input  logic                          cfg_start,     // 1 拍脉冲：起一个 output tile
    input  logic [15:0]                   cfg_k_len,     // K
    input  logic                          cfg_page,      // 读哪一页 abuf
    input  logic [WCW-1:0]                w_base,        // V4.0: 权重缓存基址（step）
    output logic                          feed_busy,
    output logic                          feed_done,     // 1 拍脉冲
    output logic                          feed_acc_clr,  // 给阵列清零累加器（1 拍）

    // ---- 外部暂停（obuf 满 / 测试注入背压）-------------------------------
    input  logic                          stall_in,

    // ---- abuf DMA 写口（8 字节 / beat）----------------------------------
    input  logic                          a_wr_en,
    input  logic                          a_wr_page,
    input  logic [$clog2(N_BANKS)-1:0]    a_wr_bank,
    input  logic [$clog2(K_BYTES/8)-1:0]  a_wr_waddr,
    input  logic [63:0]                   a_wr_data,

    // ---- wbuf DMA 写口（8 字节 / beat）----------------------------------
    input  logic                          w_wr_en,
    input  logic [15:0]                   w_wr_k,
    input  logic [2:0]                    w_wr_off,
    input  logic [63:0]                   w_wr_data,

    // ---- V2：256bit DMA 写口（A 4-bank / W 4-lane）------------------------
    input  logic                          a_wr4_en,
    input  logic                          a_wr4_page,
    input  logic [$clog2(N_BANKS)-1:0]    a_wr4_bank0,
    input  logic [$clog2(K_BYTES/8)-1:0]  a_wr4_waddr,
    input  logic [255:0]                  a_wr4_data,
    input  logic [3:0]                    w_wr4_en,
    input  logic [4*$clog2(K_BYTES)-1:0]  w_wr4_k,      // 4 × KW
    input  logic [11:0]                   w_wr4_off,    // 4 × 3
    input  logic [255:0]                  w_wr4_data,

    // ---- 阵列操作数（每个 (row-tile, col-tile) 一份本地总线）--------------
    output logic [R_TILES*C_TILES*(PACK?2:1)*TILE*8-1:0] op_a_data,
    output logic [R_TILES*C_TILES*TILE*8-1:0]             op_w_data,
    output logic                          op_valid,
    output logic                          op_k_first,
    output logic                          op_k_last,
    output logic [15:0]                   op_k,          // 当前呈现的 k（监视/CNT 用）
    input  logic                          op_ready,

    // ---- 计数器 ----------------------------------------------------------
    output logic [31:0]                   cnt_kstep,
    output logic [31:0]                   cnt_stall
);

    localparam int KW       = $clog2(K_BYTES);
    localparam int PB       = PACK ? 2 : 1;
    localparam int BT       = TILE * PB;        // 每个 row-tile 的 bank 数
    localparam int BTW      = $clog2(BT);
    localparam int AWW      = $clog2(K_BYTES/8);
    localparam int WT       = TILE;             // 每个 col-tile 的 W 字节数
    localparam int NT       = R_TILES * C_TILES;
    localparam int AT       = BT * 8;           // 每个 tile 的 A 位宽
    localparam int WTB      = WT * 8;           // 每个 tile 的 W 位宽
    localparam int WT_BEATS = WT / 8;           // 每个 col-tile 的 W lane 数

    // ---- 分布式操作数缓冲 -------------------------------------------------
    // 每个 tile 一份 abuf/wbuf；写口仍然接收同一份 DMA 数据，按 bank / lane
    // 选中对应的 row-tile / col-tile 副本。读口只驱动本地 tile。
    logic [KW-1:0]       rd_k;
    logic [KW-1:0]       ia_nxt;   // next read address (declared early: used by per-tile copies)
    logic                rd_page;
    logic [NT*AT-1:0]    a_tile;
    logic [NT*WTB-1:0]   w_tile;

    // 250 MHz：A 写口先按 row-tile 复制并寄存。原路径是顶层 a_stage_reg ->
    // 跨 die 到 6 个 abuf 的 BRAM DIBDI（route_top200 里 a_stage_reg[63] ->
    // g_bank[25].mem_reg/DIBDI[31] 约 -0.12ns）。现在每个 row-tile 一份本地
    // 寄存副本，BRAM 写口只接本地线；写延迟 +1 拍，DMA 侧不可见。
    logic                 a_we_q   [0:R_TILES-1];
    logic                 a_page_q [0:R_TILES-1];
    logic [BTW-1:0]       a_bank_q [0:R_TILES-1];
    logic [AWW-1:0]       a_waddr_q[0:R_TILES-1];
    (* keep = "true", dont_touch = "true" *)
    logic [63:0]          a_data_q [0:NT-1];

    always_ff @(posedge clk) begin
        for (int i = 0; i < R_TILES; i++) begin
            a_we_q[i]    <= a_wr_en && ((a_wr_bank / BT) == i);
            a_page_q[i]  <= a_wr_page;
            a_bank_q[i]  <= a_wr_bank[BTW-1:0];
            a_waddr_q[i] <= a_wr_waddr;
        end
        for (int i = 0; i < NT; i++) a_data_q[i] <= a_wr_data;
    end

    // V2：256bit A 写口（4 个连续 bank）也按 row-tile 寄存；
    // 4 个 bank 一定在同一个 row-tile 内（首 bank 是 4 的倍数）。
    logic                 a4_we_q   [0:R_TILES-1];
    logic                 a4_page_q [0:R_TILES-1];
    logic [BTW-1:0]       a4_bank_q [0:R_TILES-1];
    logic [AWW-1:0]       a4_waddr_q[0:R_TILES-1];
    (* keep = "true", dont_touch = "true" *)
    logic [255:0]         a4_data_q [0:NT-1];

    always_ff @(posedge clk) begin
        for (int i = 0; i < R_TILES; i++) begin
            a4_we_q[i]    <= a_wr4_en && ((a_wr4_bank0 / BT) == i);
            a4_page_q[i]  <= a_wr4_page;
            a4_bank_q[i]  <= a_wr4_bank0[BTW-1:0];
            a4_waddr_q[i] <= a_wr4_waddr;
        end
        for (int i = 0; i < NT; i++) a4_data_q[i] <= a_wr4_data;
    end

    // V2：256bit W 写口（4 个 lane，可能跨 2 个 k）寄存一份
    logic [3:0]        w4_en_q;
    logic [4*KW-1:0]   w4_k_q;
    logic [11:0]       w4_off_q;
    logic [255:0]      w4_data_q;
    always_ff @(posedge clk) begin
        w4_en_q   <= w_wr4_en;
        w4_k_q    <= w_wr4_k;
        w4_off_q  <= w_wr4_off;
        w4_data_q <= w_wr4_data;
    end

    genvar gr, gc;
    generate
        for (gr = 0; gr < R_TILES; gr++) begin : g_rt
            for (gc = 0; gc < C_TILES; gc++) begin : g_ct
                localparam int IDX = gr * C_TILES + gc;
                // V4.2: each tile keeps its own copy of the read address, placed
                // next to its abuf (keep/dont_touch so Vivado does not merge the
                // equivalent registers back into one).
                (* keep = "true", dont_touch = "true" *)
                logic [KW-1:0] rk_q;
                always_ff @(posedge clk) begin
                    if (!rst_n) rk_q <= '0;
                    else        rk_q <= ia_nxt;
                end

                logic [AT-1:0]  a_rd_t;
                logic [WTB-1:0] w_rd_t;
                logic           w_we;

                // bank 高位选 row-tile；W lane 高位选 col-tile
                assign w_we = w_wr_en && ((w_wr_off / WT_BEATS) == gc);

                abuf #(.N_BANKS(BT), .K_BYTES(K_BYTES)) u_abuf (
                    .clk      (clk),
                    .wr_en    (a_we_q[gr]),
                    .wr_page  (a_page_q[gr]),
                    .wr_bank  (a_bank_q[gr]),
                    .wr_waddr (a_waddr_q[gr]),
                    .wr_data  (a_data_q[IDX]),
                    .wr4_en   (a4_we_q[gr]),
                    .wr4_page (a4_page_q[gr]),
                    .wr4_bank0(a4_bank_q[gr]),
                    .wr4_waddr(a4_waddr_q[gr]),
                    .wr4_data (a4_data_q[IDX]),
                    .rd_page  (rd_page),
                    .rd_k     (rk_q),
                    .rd_data  (a_rd_t)
                );

                // 把 4 个全局 W lane 请求里属于本 col-tile 的挑出来（最多 2 个：
                // 全局 off = 2*gc / 2*gc+1 -> 本地 lane 0/1）。
                logic [1:0]    w2_en;
                logic [KW-1:0] w2_k0, w2_k1;
                logic [63:0]   w2_d0, w2_d1;
                always_comb begin
                    w2_en = 2'b00;
                    w2_k0 = '0; w2_k1 = '0;
                    w2_d0 = '0; w2_d1 = '0;
                    for (int i = 0; i < 4; i++) begin
                        if (w4_en_q[i] && (w4_off_q[3*i +: 3] == (2*gc))) begin
                            w2_en[0] = 1'b1;
                            w2_k0 = w4_k_q[i*KW +: KW];
                            w2_d0 = w4_data_q[i*64 +: 64];
                        end
                        if (w4_en_q[i] && (w4_off_q[3*i +: 3] == (2*gc+1))) begin
                            w2_en[1] = 1'b1;
                            w2_k1 = w4_k_q[i*KW +: KW];
                            w2_d1 = w4_data_q[i*64 +: 64];
                        end
                    end
                end

                wbuf #(.W_BYTES(WT), .K_DEPTH(K_BYTES), .NPAGE(W_PAGES), .WABW(WCW)) u_wbuf (
                    .clk     (clk),
                    .wr_en   (w_we),
                    .wr_base (w_base),
                    .wr_k    (w_wr_k[KW-1:0]),
                    .wr_off  ({2'b00, w_wr_off[0]}),
                    .wr_data (w_wr_data),
                    .wr2_en  (w2_en),
                    .wr2_k   ({w2_k1, w2_k0}),
                    .wr2_data({w2_d1, w2_d0}),
                    .rd_base (w_base),
                    .rd_k    (rk_q),
                    .rd_data (w_rd_t)
                );

                assign a_tile[IDX*AT +: AT]   = a_rd_t;
                assign w_tile[IDX*WTB +: WTB] = w_rd_t;
            end
        end
    endgenerate

    assign op_a_data = a_tile;
    assign op_w_data = w_tile;
    assign rd_page   = cfg_page;

    // ---- 喂入 FSM --------------------------------------------------------
    // 结构保证"数据与 k 永不脱节"：
    //   存储器是 1 拍同步读 -> 这一拍总线上的数据 = mem[上一拍地址]，
    //   所以把"呈现的 k"直接定义成 **地址寄存器的 1 拍延迟副本** pk_q <= ia_q。
    //   地址是唯一真相，pk 只是它的影子，不存在"标签与数据错位"的可能。
    //
    // 背压：若这一拍呈现的 k 没被吃掉，就把地址退回该 k 重发（存储器的读是
    //   幂等的），下一拍先空一拍丢掉已经预取出来的 k+1，再下一拍重放同一个 k。
    //   代价是每次背压 1 拍气泡（而不是在 feeder 里再存一份 896bit 操作数）。
    logic          busy_r, pv_q, done_r;
    logic [KW-1:0] ia_q, pk_q;
    // V4.2: one register copy of the read address per abuf/wbuf tile instance.
    // All copies sample the same next value on the same edge, so the pipeline
    // behaviour is identical, but each copy only drives its own 32 banks
    // instead of one register fanning out to NT x 32 = 192 BRAM address pins.
                              // 地址 / 呈现的 k（= 地址延迟一拍）
    logic [15:0]   k_len_q;

    wire start_w = cfg_start & ~busy_r;
    wire consume = pv_q & op_ready & ~stall_in;             // 阵列这一拍吃掉了操作数
    wire last_w  = (pk_q == k_len_q[KW-1:0] - 1'b1);

    always_comb begin
        ia_nxt = ia_q;
        if (start_w) ia_nxt = '0;
        else if (busy_r) begin
            if (!pv_q)               ia_nxt = ia_q + 1'b1;
            else if (consume)        ia_nxt = last_w ? ia_q : (ia_q + 1'b1);
            else                     ia_nxt = pk_q;
        end
    end

    assign feed_busy    = busy_r | start_w;
    assign feed_done    = done_r;
    assign feed_acc_clr = start_w;                          // 比第一个 op_valid 早 2 拍
    assign op_valid     = pv_q & ~stall_in;
    assign op_k_first   = op_valid & (pk_q == '0);
    assign op_k_last    = op_valid & last_w;
    assign op_k         = {{(16-KW){1'b0}}, pk_q};

    assign rd_k = ia_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            busy_r    <= 1'b0;
            pv_q      <= 1'b0;
            done_r    <= 1'b0;
            ia_q      <= '0;
            pk_q      <= '0;
            k_len_q   <= '0;
            cnt_kstep <= '0;
            cnt_stall <= '0;
        end else begin
            done_r <= 1'b0;
            if (start_w) begin
                busy_r    <= 1'b1;
                pv_q      <= 1'b0;                          // 先取数，下一拍才有数据
                ia_q      <= '0;
                pk_q      <= '0;
                k_len_q   <= cfg_k_len;
                cnt_kstep <= '0;
                cnt_stall <= '0;
            end else if (busy_r) begin
                pk_q <= ia_q;                               // 影子：下一拍的 k = 本拍地址
                if (!pv_q) begin
                    // 引导拍 / 重放拍：地址 +1，下一拍开始呈现
                    ia_q <= ia_q + 1'b1;
                    pv_q <= 1'b1;
                end else if (consume) begin
                    if (last_w) begin                       // 最后一个 k 被吃掉
                        busy_r    <= 1'b0;
                        pv_q      <= 1'b0;
                        done_r    <= 1'b1;
                        cnt_kstep <= cnt_kstep + 1'b1;
                    end else begin
                        ia_q      <= ia_q + 1'b1;           // 继续预取下一个 k
                        pv_q      <= 1'b1;
                        cnt_kstep <= cnt_kstep + 1'b1;
                    end
                end else begin
                    ia_q      <= pk_q;                      // 背压：退回当前 k 重发
                    pv_q      <= 1'b0;                      // 下一拍丢一拍（k+1 已预取）
                    cnt_stall <= cnt_stall + 1'b1;
                end
            end
        end
    end

endmodule
