// ============================================================================
// wbuf.sv —— 权重缓存（W 侧 operand fabric），对应 docs/interface-draft.md §6.5
//
// 布局：一个字 = 一整段 k 的 W_BYTES 字节（= 本 col-tile 的 TILE = 16），
//       字地址 = **绝对 step 号**（0 .. NPAGE*K_DEPTH-1），不再有“页 + 偏移”
//       的拼接。这样一层权重可以从任意 step 起放，小 K 层不会浪费一整页。
//   w_data[8*c +: 8] = W[step][c]（第 c 个输出列），与 pe_tile 的 w_data 一致
//
// 写：8 字节 / beat，2 个 beat 填满一个字（16 = 2*8）。
//     单 beat 写口按 wr_off 选 lane；256bit 写口一次给 4 个全局 lane，
//     operand_feeder 已把属于本 col-tile 的最多 2 个挑出来。
// 读：一拍给 W_BYTES*8 = 128 bit，1 拍延迟，与 abuf 一致。
//
// V4.0（2026-12-13）：从“2 页乒乓”扩成 NPAGE 页平铺缓存。
//   地址 = 基址 + k，读写共用同一个基址寄存器（R_W_BASE）。
//   NPAGE=6、K_DEPTH=2048 -> 12288 step = 576 KB 逻辑（每个 (row,col) tile
//   各存一份，物理 1.125 MB = 288 BRAM36；V4.1 的两页只占 96）。
//   再大就会挤掉 MicroBlaze / im2col 行缓存，也会加重布线（V4.1 WNS 仅 +3 ps）。
//
// 存储形状：每个 64bit lane 一份 NPAGE*K_DEPTH × 64bit 的 RAM。
//   不要写成 mem[K_DEPTH][W_BYTES] 再按字节使能写 64bit 切片 —— 那个形状
//   Vivado 推断不出 BRAM，会铺成触发器（abuf 踩过同样的坑）。
// ============================================================================
`timescale 1ns/1ps

(* dont_touch = "true" *)
module wbuf #(
    parameter int W_BYTES = 16,       // 本 col-tile 一个 step 的权重字节数
    parameter int K_DEPTH = 512,      // 一个“页”的 step 数（= NPU 的 K 上限）
    parameter int NPAGE   = 2,        // 页数：总 step 数 = NPAGE*K_DEPTH
    parameter int WABW    = $clog2(NPAGE*K_DEPTH)   // 绝对 step 地址宽度
) (
    input  logic                          clk,

    // ---- DMA 写口（8 字节 / beat）----------------------------------------
    input  logic                          wr_en,
    input  logic [WABW-1:0]               wr_base,     // 本层权重基址（step）
    input  logic [$clog2(K_DEPTH)-1:0]    wr_k,        // 相对基址的 k
    input  logic [2:0]                    wr_off,      // 以 8 字节为单位的字内偏移
    input  logic [63:0]                   wr_data,

    // ---- DMA 2-lane 写口（256bit beat 拆到本 col-tile 的最多 2 个 lane）----
    input  logic [1:0]                    wr2_en,
    input  logic [2*$clog2(K_DEPTH)-1:0]  wr2_k,       // 2 × 相对 k
    input  logic [127:0]                  wr2_data,    // 2 × 64bit

    // ---- 阵列读口（W_BYTES*8 bit / 拍）-----------------------------------
    input  logic [WABW-1:0]               rd_base,     // 本层权重基址（step）
    input  logic [$clog2(K_DEPTH)-1:0]    rd_k,
    output logic [W_BYTES*8-1:0]          rd_data
);

    localparam int NLANE = W_BYTES / 8;                 // 64bit lane 数
    localparam int KW    = $clog2(K_DEPTH);
    localparam int DEPTH = NPAGE * K_DEPTH;

    logic [63:0] rword [0:NLANE-1];                     // 寄存的读字（每 lane 一份）

    generate
        for (genvar l = 0; l < NLANE; l++) begin : g_lane
            (* ram_style = "block" *)
            logic [63:0] mem [0:DEPTH-1];
            logic          we_mux;
            logic [WABW-1:0] wa_mux;
            logic [63:0]   wd_mux;

            // 两路写合成一个单写口，否则 Vivado 会当成多写口 RAM 退化成 LUTRAM。
            always_comb begin
                if (wr2_en[l]) begin
                    we_mux = 1'b1;
                    wa_mux = wr_base + wr2_k[l*KW +: KW];
                    wd_mux = wr2_data[l*64 +: 64];
                end else begin
                    we_mux = wr_en && (wr_off == l);
                    wa_mux = wr_base + wr_k;
                    wd_mux = wr_data;
                end
            end

            always_ff @(posedge clk) begin
                if (we_mux) mem[wa_mux] <= wd_mux;
                rword[l] <= mem[rd_base + rd_k];
            end
        end
    endgenerate

    generate
        for (genvar l = 0; l < NLANE; l++) begin : g_pack
            assign rd_data[64*l +: 64] = rword[l];
        end
    endgenerate

endmodule
