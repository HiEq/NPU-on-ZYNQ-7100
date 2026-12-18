// ============================================================================
// m0_top.sv —— M0 用的阵列顶层（无 AXI / 无 DMA）
// 目的：① 把真正的阵列形状（R_TILES x C_TILES）综合出来，拿到 DSP/LUT/BRAM 实占；
//       ② 跑 300/250 MHz 的时序报告；③ 让计数器（op/mac/cycle）真实存在。
//
// 宏（由 tcl / xvlog 的 -verilog_define 或 -d 传入）：
//   NPU_PACK = 0|1        每个 DSP 的 MAC 数
//   NPU_RT   = R_TILES    行方向 tile 数（每 tile 覆盖 TILE*PACK 个逻辑行）
//   NPU_CT   = C_TILES    列方向 tile 数
//
// 逻辑阵列尺寸 = (R_TILES*TILE*PACK) x (C_TILES*TILE)，即 MAC 数/周期
// ============================================================================
`timescale 1ns/1ps

// 配置宏（与 pe.sv 保持一致，ifndef 保护，不依赖编译顺序）
`ifdef NPU_PACK2
 `define NPU_PACK 1
`endif
`ifndef NPU_PACK
 `define NPU_PACK 0
`endif
`ifndef NPU_RT
 `define NPU_RT 2
`endif
`ifndef NPU_CT
 `define NPU_CT 3
`endif

module m0_top #(
    parameter int  TILE    = 16,
    parameter int  ACC_W   = 32,
    parameter int  R_TILES = `NPU_RT,
    parameter int  C_TILES = `NPU_CT,
    parameter bit  PACK    = `NPU_PACK
) (
    input  logic                                   pl_clk,
    input  logic                                   pl_rst_n,

    // 操作数总线（每周期一拍 k step；每个 tile 一份本地副本）
    input  logic [R_TILES*C_TILES*TILE*8*(PACK?2:1)-1:0] a_bus,
    input  logic [R_TILES*C_TILES*TILE*8-1:0]            w_bus,
    input  logic                                   op_valid,
    input  logic                                   k_first,
    input  logic                                   k_last,
    input  logic                                   acc_clr,

    // 累加器读回（所有 tile 同时 drain）
    input  logic                                   o_rd_en,
    output logic [R_TILES*C_TILES*(PACK?2:1)*TILE*ACC_W-1:0] o_psum_flat,

    // 状态与计数器（对应 interface-draft §9 的 CNT_* 子集）
    output logic [7:0]                             err_flags,      // [0]=clr/op 同拍
    output logic [63:0]                            op_count,       // 累计 MAC 数（低32+进位+高32）
    output logic [31:0]                            mac_active_cycles,
    output logic [31:0]                            cycle_count
);

    localparam int PB  = PACK ? 2 : 1;
    localparam int AW  = PB * TILE * 8;        // 每个 row-tile 的激活位宽
    localparam int WW  = TILE * 8;             // 每个 col-tile 的权重位宽
    localparam int PW  = PB * TILE * ACC_W;    // 每个 tile 的 drain 位宽
    localparam int NT  = R_TILES * C_TILES;
    localparam int MACS_PER_STEP = NT * TILE * TILE * PB;

    logic feed_en;
    assign feed_en = op_valid & ~o_rd_en;      // 所有 tile 的 op_ready 恒 1（M0）

    // ---- tile 阵列 --------------------------------------------------------
    logic [NT-1:0] tile_err;

    genvar gr, gc;
    generate
        for (gr = 0; gr < R_TILES; gr++) begin : g_rt
            for (gc = 0; gc < C_TILES; gc++) begin : g_ct
                pe_tile #(.TILE(TILE), .ACC_W(ACC_W), .PACK(PACK)) u_tile (
                    .clk(pl_clk), .rst_n(pl_rst_n),
                    .a_data(a_bus[(gr*C_TILES+gc)*AW +: AW]),
                    .w_data(w_bus[(gr*C_TILES+gc)*WW +: WW]),
                    .op_valid(op_valid),
                    .k_first(k_first), .k_last(k_last),
                    .acc_clr(acc_clr),
                    .o_rd_en(o_rd_en),
                    .o_psum(o_psum_flat[(gr*C_TILES+gc)*PW +: PW]),
                    .o_rd_done(),
                    .op_ready(),
                    .mac_active(),
                    .err_clr_collision(tile_err[gr*C_TILES+gc]),
                    .tile_cycles()
                );
            end
        end
    endgenerate

    assign err_flags = {7'b0, |tile_err};

    // ---- 计数器 -----------------------------------------------------------
    // 64 bit 累加器拆成 低32位 + 进位 + 高32位：避免 64 位进位链成为关键路径
    // （M0 第一次综合实测：64 位一体的进制链 1.84ns，成了 300MHz 的最差路径）
    logic        cnt_carry;
    logic [31:0] op_lo, op_hi;

    always_ff @(posedge pl_clk) begin
        if (!pl_rst_n) begin
            cycle_count       <= '0;
            mac_active_cycles <= '0;
            cnt_carry         <= 1'b0;
            {op_hi, op_lo}    <= '0;
        end else begin
            cycle_count <= cycle_count + 1'b1;
            if (feed_en) begin
                mac_active_cycles <= mac_active_cycles + 1'b1;
                {cnt_carry, op_lo} <= {1'b0, op_lo} + MACS_PER_STEP[31:0];
                if (cnt_carry) op_hi <= op_hi + 1'b1;
            end
        end
    end

    assign op_count = {op_hi, op_lo};

endmodule
