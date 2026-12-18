// ============================================================================
// abuf.sv —— 激活缓冲（A 侧 operand fabric），对应 docs/interface-draft.md §6.5
//
// 数据布局：
//   bank 数 N_BANKS = R_TILES*TILE*PB（PACK=1 时 = 64）= 阵列的逻辑行数
//   bank b 的第 w 个字（8 字节）= A 的第 b 逻辑行、k = 8w .. 8w+7 这 8 个字节
//   -> 一个 64bit 的搬运 beat 正好写一个 bank 的一个字
//      （DDR 里 A 是行主序：一行 k 连续 -> 一个 bank k 连续，天然对上）
//
// 带宽（两侧不对称是设计使然，不是缺陷）：
//   写：8 B/cycle（DMA 侧，1 beat/cycle）
//   读：N_BANKS B/cycle = 64 B/cycle（阵列侧，一拍给一整段 k 的 64 个逻辑行）
//   A 在一块输出 tile 内被复用 C_TILES*TILE = 48 次（§6.5 复用表），
//   所以 8:64 的不对称是赚的；想对称反而会要求 PS 端做转置（§6.5 已否决）。
//
// 乒乓：wr_page / rd_page 各 1 bit，物理上就是 k 地址的最高位，
//       所以"写 B 页的同时读 A 页"天然成立（同一块双口 RAM，地址不同）。
//
// 读延迟 = 1 拍：T 拍给 rd_k -> T+1 拍 rd_data 有效。
//   T 拍内 rword 用 rd_k(T) 组合取数、在该沿寄存；Vivado 会把这一级
//   吸收成 BRAM 的输出寄存器（DOA_REG=1），仿真/综合都是 1 拍。
//   rd_k 保持不变 -> rd_data 也保持不变（上游背压靠"保持地址"实现）。
// ============================================================================
`timescale 1ns/1ps

(* dont_touch = "true" *)
module abuf #(
    parameter int N_BANKS = 64,       // = 逻辑行数（R_TILES*TILE*PB）
    parameter int K_BYTES = 512       // 每个 bank 在 k 方向的字节数（8 的倍数）
) (
    input  logic                         clk,

    // ---- DMA 写口（8 字节 / beat）----------------------------------------
    input  logic                          wr_en,
    input  logic                          wr_page,
    input  logic [$clog2(N_BANKS)-1:0]    wr_bank,
    input  logic [$clog2(K_BYTES/8)-1:0]  wr_waddr,     // 字地址 = k/8
    input  logic [63:0]                   wr_data,

    // ---- DMA 4-bank 写口（256 bit / beat，V2）----------------------------
    // 一个 256bit beat = 同一个 woff 的 4 个连续 bank（A 流按 [woff][m] 存）。
    input  logic                          wr4_en,
    input  logic                          wr4_page,
    input  logic [$clog2(N_BANKS)-1:0]    wr4_bank0,    // 首 bank，必为 4 的倍数
    input  logic [$clog2(K_BYTES/8)-1:0]  wr4_waddr,
    input  logic [255:0]                  wr4_data,

    // ---- 阵列读口（N_BANKS 字节 / 拍）------------------------------------
    input  logic                         rd_page,
    input  logic [$clog2(K_BYTES)-1:0]   rd_k,
    output logic [N_BANKS*8-1:0]         rd_data
);

    localparam int NW  = K_BYTES / 8;                    // 每个 bank 的字数
    localparam int DW  = $clog2(2*NW);                   // 含 ping-pong 位的字地址宽度

    // 每个 bank 一个独立 RAM：2*NW 个字 × 64 bit（页位是地址最高位）。
    //
    // 注意：不要写成 mem[N_BANKS][2*NW] 这种二维打包数组 —— Vivado 不会把它
    // 推断成 BRAM，而是铺成 524288 个触发器，place_design 直接报 FDRE 超限
    // （实测 641332 > 555886）。放进 generate、每个 bank 一份，意图才明确。
    logic [63:0] rword [0:N_BANKS-1];                    // 寄存的读字

    generate
        for (genvar b = 0; b < N_BANKS; b++) begin : g_bank
            (* ram_style = "block" *)
            logic [63:0] mem [0:2*NW-1];
            logic          we_mux;
            logic [DW-1:0] wa_mux;
            logic [63:0]   wd_mux;

            // 两路写（4-bank / 1-bank）先合成一个单写口，否则 Vivado 会把
            // 它当成多写口存储器并退化成分布式 RAM（实测 RAMD64E 8.3 万）。
            always_comb begin
                if (wr4_en && (b >= wr4_bank0) && (b < wr4_bank0 + 4)) begin
                    we_mux = 1'b1;
                    wa_mux = {wr4_page, wr4_waddr};
                    wd_mux = wr4_data[(b % 4)*64 +: 64];
                end else begin
                    we_mux = wr_en && (wr_bank == b);
                    wa_mux = {wr_page, wr_waddr};
                    wd_mux = wr_data;
                end
            end

            always_ff @(posedge clk) begin
                if (we_mux) mem[wa_mux] <= wd_mux;
                rword[b] <= mem[{rd_page, rd_k[$clog2(K_BYTES)-1:3]}];
            end
        end
    endgenerate

    logic [2:0] bsel_q;                                  // 与之对齐的字节选线

    always_ff @(posedge clk)
        bsel_q <= rd_k[2:0];

    // 字节选择：64 个 bank 共用同一条选线（k%8），只要 8:1 mux，代价很低
    generate
        for (genvar b = 0; b < N_BANKS; b++) begin : g_byte
            assign rd_data[8*b +: 8] = rword[b][8*bsel_q +: 8];
        end
    endgenerate

endmodule
