// ============================================================================
// pe_tile.sv —— 16x16 INT8 PE 阵列（一个物理 tile）
//
// 端口与 docs/interface-draft.md §7 一致；`NPU_PACK` 宏同时驱动 pe/pe_tile/m0_top。
//
// 逻辑行覆盖（TILE=16）：
//   PACK=0 -> TILE   逻辑行（16），1 MAC/PE
//   PACK=1 -> 2*TILE 逻辑行（32），2 MAC/PE
//
// 操作数约定：
//   w_data[8*c +: 8] : 第 c 列权重  W[k][c]
//   a_data[8*r +: 8] : 逻辑行 r 的激活（r < TILE）
//   PACK=1 时 a_data[8*(TILE+r) +: 8] : 逻辑行 r+TILE 的激活（同一个 PE 的高分量）
//
// 累加器读回（drain）布局：o_psum 第 i 个 ACC_W 字段 = 逻辑行 i（i = 0..PB*TILE-1）
//   PACK=0 : 来自 pe.acc
//   PACK=1 : i<TILE 来自 pe.acc2；i>=TILE 来自 pe.acc
// 时序：o_rd_en 拉高第 j 拍（j=0..TILE-1）-> 第 j+1 拍 o_psum = 第 j 列的 PB*TILE 个累加值；
//       第 TILE 拍（dcnt=TILE-1）的下一拍 o_rd_done 拉高，与最后一列数据同拍。
//
// M0 行为：op_ready 恒 1（不做 BRAM 背压）；drain 期间 op_valid 被忽略（不计数 MAC）。
// ============================================================================
`timescale 1ns/1ps

// 配置宏（与 pe.sv 保持一致，ifndef 保护，不依赖编译顺序）
`ifdef NPU_PACK2
 `define NPU_PACK 1
`endif
`ifndef NPU_PACK
 `define NPU_PACK 0
`endif

module pe_tile #(
    parameter int TILE  = 16,
    parameter int ACC_W = 32,
    parameter bit PACK  = `NPU_PACK
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // k step 操作数
    input  logic [(PACK?2:1)*TILE*8-1:0] a_data,
    input  logic [TILE*8-1:0]        w_data,
    input  logic                     op_valid,
    input  logic                     k_first,        // M0 未使用（上层做地址生成用）
    input  logic                     k_last,         // M0 未使用
    input  logic                     acc_clr,
    output logic                     op_ready,

    // 累加器读回
    input  logic                     o_rd_en,
    output logic [(PACK?2:1)*TILE*ACC_W-1:0] o_psum,
    output logic                     o_rd_done,

    // 计数与状态
    output logic                     mac_active,
    output logic                     err_clr_collision,
    output logic [15:0]              tile_cycles
);

    localparam int PB = PACK ? 2 : 1;
    localparam int NR = PB * TILE;              // 逻辑行数

    // ---- 复位树 -----------------------------------------------------------
    // 全局复位（arr_rst_n）是组合 AND，扇出到 6 个 tile。若直接接到每个 PE
    // 的复位脚，Vivado 会把 1536 个 PE 的复位逻辑合并成一个 LUT，输出要
    // 横穿整个 die（实测 route 3.3ns，250 MHz 下 slack -0.197ns）。
    // 这里做 tile -> row -> PE 三级寄存，PE 内部还有一级 rst_n_pe：
    //   * 每级只驱动下一级的少量寄存器，网络短；
    //   * keep/dont_touch 防止 equivalent-register-removal 再把它们合并；
    //   * 代价是复位释放晚 3 拍。npu_axi_top 的 S_RWAIT 会等这段时间再喂数，
    //     所以功能时序不变（tb 里 reset 后也都有足够空拍）。
    (* keep = "true", dont_touch = "true" *)
    logic rst_n_tile = 1'b0;

    always_ff @(posedge clk)
        rst_n_tile <= rst_n;

    // 每个逻辑行一个本地复位寄存器，驱动本行 16 个 PE。
    genvar grst;
    generate
        for (grst = 0; grst < TILE; grst++) begin : g_rst_row
            (* keep = "true", dont_touch = "true" *)
            logic rst_n_row = 1'b0;
            always_ff @(posedge clk)
                rst_n_row <= rst_n_tile;
        end
    endgenerate

    // ---- 本地分发流水寄存器 ---------------------------------------------
    // 复制后的 abuf/wbuf 已经在 tile 附近；这一拍再把 BRAM 输出到 PE
    // 输入寄存器之间的局部连线缩短。op_valid / acc_clr 与数据同拍延迟，
    // 保持 clr/op 的相对时序 (feeder 保证 clr 比第一个 op 早 2 拍)。
    // 250 MHz 时序修复：这两级局部寄存器必须留在 fabric，不能被
    // Vivado 吸收进 DSP48E1 的输入寄存器。否则 abuf 的 BRAM 输出会经
    // 字节选择 MUX 直接冲到 DSP D 口，形成约 -0.85 ns 的路径。
    // keep/dont_touch 一起用，防止 equivalent-register-removal 和 DSP
    // absorption 把这一拍吃掉。
    // 250 MHz：A 操作数按逻辑行拆成 16 个本地寄存器，每个只驱动本行 16 个 PE。
    // 原来的 256bit 一把寄存器会让某一位横穿 tile 去喂远端 DSP 的 A/D 口
    // （route_top200 里 a_data_r_reg[197] -> DSP A[21] 约 -0.17ns）。
    // keep/dont_touch 防止 Vivado 再把它们吸收进 DSP AREG，否则长线又回来了。
    // V4.2: broadcast registers are replicated into NREP copies (one per
    // group of TILE/NREP columns/rows).  All copies load the same value on
    // the same edge, so behaviour is unchanged; each copy drives only
    // TILE/NREP PEs instead of the whole tile.
    localparam int NREP = 4;
    (* keep = "true", dont_touch = "true" *)
    logic [NREP-1:0][(PACK?2:1)*8-1:0] a_row_r [0:TILE-1];
    (* keep = "true", dont_touch = "true" *)
    logic [NREP-1:0][TILE*8-1:0] w_data_r;
    logic                 op_valid_r, acc_clr_r;

    always_ff @(posedge clk) begin
        // 纯数据寄存器：不复位。复位期间 op_valid_r=0，数据值不会被消费。
        for (int r = 0; r < TILE; r++) begin
            for (int g = 0; g < NREP; g++) begin
                if (PACK)
                    a_row_r[r][g] <= {a_data[8*(r+TILE) +: 8], a_data[8*r +: 8]};
                else
                    a_row_r[r][g] <= a_data[8*r +: 8];
            end
        end
        for (int g = 0; g < NREP; g++) w_data_r[g] <= w_data;
        if (!rst_n_tile) begin
            op_valid_r <= 1'b0;
            acc_clr_r  <= 1'b0;
        end else begin
            op_valid_r <= op_valid;
            acc_clr_r  <= acc_clr;
        end
    end

    logic feed_en;
    assign op_ready  = 1'b1;
    assign feed_en   = op_valid_r & op_ready & ~o_rd_en;   // drain 期间不喂数
    assign mac_active = feed_en;

    // ---- clr 与 op 同拍：错误标志（粘滞）---------------------------------
    always_ff @(posedge clk) begin
        if (!rst_n_tile)                   err_clr_collision <= 1'b0;
        else if (acc_clr_r & op_valid_r)   err_clr_collision <= 1'b1;
    end

    // ---- 协议核对计数器：本 tile 自 acc_clr 起的有效 k step 数 --------------
    always_ff @(posedge clk) begin
        if (!rst_n_tile)      tile_cycles <= '0;
        else if (acc_clr_r)   tile_cycles <= '0;
        else if (feed_en)     tile_cycles <= tile_cycles + 1'b1;
    end

    // ---- PE 阵列 ----------------------------------------------------------
    logic [ACC_W-1:0] pe_acc  [0:TILE-1][0:TILE-1];   // 高分量 / PACK=0 的唯一累加器
    logic [ACC_W-1:0] pe_acc2 [0:TILE-1][0:TILE-1];   // 低分量（PACK=1）

    genvar gr, gc;
    generate
        for (gr = 0; gr < TILE; gr++) begin : g_row
            for (gc = 0; gc < TILE; gc++) begin : g_col
                if (PACK) begin : g_p2
                    pe #(.ACC_W(ACC_W), .PACK(1'b1)) u_pe (
                        .clk(clk), .rst_n(g_rst_row[gr].rst_n_row),
                        .a_data(a_row_r[gr][gc / (TILE/NREP)]),
                        .w_data(w_data_r[gr / (TILE/NREP)][8*gc +: 8]),
                        .en(feed_en), .clr(acc_clr_r),
                        .acc(pe_acc[gr][gc]), .acc2(pe_acc2[gr][gc])
                    );
                end else begin : g_p1
                    pe #(.ACC_W(ACC_W), .PACK(1'b0)) u_pe (
                        .clk(clk), .rst_n(g_rst_row[gr].rst_n_row),
                        .a_data(a_row_r[gr][gc / (TILE/NREP)]),
                        .w_data(w_data_r[gr / (TILE/NREP)][8*gc +: 8]),
                        .en(feed_en), .clr(acc_clr_r),
                        .acc(pe_acc[gr][gc]), .acc2(pe_acc2[gr][gc])
                    );
                end
            end
        end
    endgenerate

    // ---- drain ------------------------------------------------------------
    // V4.3 timing fix: the old dcnt_? fanout was 1025 mux selects inside one
    // tile (5.6 ns route delay, WNS +0.002 ns @6 ns).  Keep the exact 1-cycle
    // drain protocol, but drive each output row's 16:1 mux from a local,
    // registered copy of the next column index.  The copies update on o_rd_en
    // with dcnt+1, so back-to-back pulses (tb_pe_tile) also see the right
    // column and o_rd_done timing is unchanged.
    logic [4:0] dcnt;
    always_ff @(posedge clk) begin
        if (!rst_n_tile) dcnt <= '0;
        else if (o_rd_en) dcnt <= dcnt + 1'b1;
    end

    (* keep = "true", dont_touch = "true" *)
    logic [3:0] dcnt_row [0:TILE-1];
    always_ff @(posedge clk) begin
        if (!rst_n_tile) begin
            for (int rr = 0; rr < TILE; rr++) dcnt_row[rr] <= 4'd0;
        end else if (o_rd_en) begin
            for (int rr = 0; rr < TILE; rr++) dcnt_row[rr] <= dcnt[3:0] + 4'd1;
        end
    end

    logic [NR*ACC_W-1:0] col_sel;
    always_comb begin
        for (int r = 0; r < TILE; r++) begin
            if (PACK) begin
                col_sel[r*ACC_W        +: ACC_W] = pe_acc2[r][dcnt_row[r]];   // 逻辑行 r
                col_sel[(TILE+r)*ACC_W +: ACC_W] = pe_acc [r][dcnt_row[r]];   // 逻辑行 r+TILE
            end else begin
                col_sel[r*ACC_W +: ACC_W] = pe_acc[r][dcnt_row[r]];           // 逻辑行 r
            end
        end
    end

    always_ff @(posedge clk) begin
        // 纯数据输出寄存器：不复位。只有 o_rd_en 有效时才装载，
        // drain 之前的值不会被读走。
        if (o_rd_en)    o_psum <= col_sel;
    end

    always_ff @(posedge clk) begin
        if (!rst_n_tile) o_rd_done <= 1'b0;
        else             o_rd_done <= o_rd_en & (dcnt == TILE-1);
    end

endmodule
