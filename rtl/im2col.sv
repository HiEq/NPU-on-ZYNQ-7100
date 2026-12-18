// ============================================================================
// im2col.sv -- 3x3 / stride-1 / single-channel im2col front-end (V4.1)
//
// 输入：一张 IMG_W x IMG_H 的 int8 特征图（通过 img_we 写入本地缓冲）
// 输出：GEMM A 流，按 NPU 的 [woff][m] 布局：
//   beat 顺序 = for woff in 0..NW-1: for m in 0..M-1
//   一个 beat 的 8 字节 = 输出像素 m 的 kernel 位置 8*woff .. 8*woff+7
//   (K = KS*KS = 9，所以 NW=2；第二个 beat 只有 1 个有效字节)
//
//   A[m][kk] = img[ (m/OUT_W) + kk/KS ][ (m%OUT_W) + kk%KS ]
//
// 握手：a_valid/a_ready 一拍一个 beat；a_last 在最后一个 beat 为 1。
// ============================================================================
`timescale 1ns/1ps

module im2col #(
    parameter int IMG_W = 8,
    parameter int IMG_H = 8,
    parameter int KS    = 3
) (
    input  logic        clk,
    input  logic        rst_n,

    // 图像装载（每拍 1 字节）
    input  logic        img_we,
    input  logic [15:0] img_addr,
    input  logic [7:0]  img_data,

    input  logic        start,
    output logic        busy,
    output logic        done,

    // A 流
    output logic        a_valid,
    output logic        a_last,
    input  logic        a_ready,
    output logic [63:0] a_data,
    output logic [5:0]  a_m,
    output logic [1:0]  a_woff
);

    localparam int OUT_W = IMG_W - KS + 1;
    localparam int OUT_H = IMG_H - KS + 1;
    localparam int M     = OUT_W * OUT_H;      // 输出像素数
    localparam int K     = KS * KS;            // 9
    localparam int NW    = (K + 7) / 8;        // 2
    localparam int MW    = (M <= 1) ? 1 : $clog2(M);
    localparam int NWW   = (NW <= 1) ? 1 : $clog2(NW);

    logic [7:0] img [0:IMG_W*IMG_H-1];
    always_ff @(posedge clk) begin
        if (img_we) img[img_addr] <= img_data;
    end

    logic            busy_r, done_r;
    logic [NWW-1:0]  woff_q;
    logic [MW-1:0]   m_q;

    assign busy    = busy_r;
    assign done    = done_r;
    assign a_valid = busy_r;
    assign a_m     = {{(6-MW){1'b0}}, m_q};
    assign a_woff  = {{(2-NWW){1'b0}}, woff_q};
    assign a_last  = busy_r && (woff_q == NWW'(NW-1)) && (m_q == MW'(M-1));

    // 一个 beat 的 8 字节
    always_comb begin
        a_data = '0;
        for (int b = 0; b < 8; b++) begin
            automatic int kk = 8 * int'(woff_q) + b;
            automatic int orow = int'(m_q) / OUT_W;
            automatic int ocol = int'(m_q) % OUT_W;
            if (kk < K)
                a_data[8*b +: 8] = img[(orow + kk / KS) * IMG_W + (ocol + kk % KS)];
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            busy_r <= 1'b0;
            done_r <= 1'b0;
            woff_q <= '0;
            m_q    <= '0;
        end else begin
            done_r <= 1'b0;
            if (start && !busy_r) begin
                busy_r <= 1'b1;
                woff_q <= '0;
                m_q    <= '0;
            end else if (busy_r && a_ready) begin
                if (a_last) begin
                    busy_r <= 1'b0;
                    done_r <= 1'b1;
                end else if (m_q == MW'(M-1)) begin
                    woff_q <= woff_q + 1'b1;
                    m_q    <= '0;
                end else begin
                    m_q <= m_q + 1'b1;
                end
            end
        end
    end

endmodule
