`timescale 1ns/1ps
// Self-checking tb: flat weight cache with arbitrary base (V4.0)
// 验证点：
//   1) 同一份权重写到基址 0 和基址 4，两处互不覆盖；
//   2) 读口用基址 + k 能取回对应内容（跨页边界也算）；
//   3) 256bit 双 lane 写口也遵守基址。
module tb_wbuf_page;
    localparam int W_BYTES = 16, K_DEPTH = 8, NPAGE = 4;
    localparam int KW  = $clog2(K_DEPTH);
    localparam int WABW= $clog2(NPAGE*K_DEPTH);

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic               wr_en;
    logic [WABW-1:0]    wr_base, rd_base;
    logic [KW-1:0]      wr_k, rd_k;
    logic [2:0]         wr_off;
    logic [63:0]        wr_data;
    logic [1:0]         wr2_en;
    logic [2*KW-1:0]    wr2_k;
    logic [127:0]       wr2_data;
    logic [W_BYTES*8-1:0] rd_data;

    wbuf #(.W_BYTES(W_BYTES), .K_DEPTH(K_DEPTH), .NPAGE(NPAGE)) dut (
        .clk(clk),
        .wr_en(wr_en), .wr_base(wr_base), .wr_k(wr_k),
        .wr_off(wr_off), .wr_data(wr_data),
        .wr2_en(wr2_en), .wr2_k(wr2_k), .wr2_data(wr2_data),
        .rd_base(rd_base), .rd_k(rd_k), .rd_data(rd_data)
    );

    logic [127:0] got;
    int errors = 0;

    task automatic wr1(input [WABW-1:0] base, input [KW-1:0] k,
                       input [2:0] off, input [63:0] d);
        @(negedge clk);
        wr_en = 1; wr2_en = 0; wr_base = base; wr_k = k; wr_off = off; wr_data = d;
        @(negedge clk);
        wr_en = 0;
    endtask

    task automatic wr2(input [WABW-1:0] base, input [KW-1:0] k0,
                       input [KW-1:0] k1, input [127:0] d);
        @(negedge clk);
        wr_en = 0; wr2_en = 2'b11; wr_base = base;
        wr2_k = {k1, k0}; wr2_data = d;
        @(negedge clk);
        wr2_en = 0;
    endtask

    task automatic rd(input [WABW-1:0] base, input [KW-1:0] k);
        @(negedge clk);
        rd_base = base; rd_k = k;
        repeat (2) @(posedge clk);
        got = rd_data;
    endtask

    initial begin
        wr_en = 0; wr2_en = 0; wr_base = 0; rd_base = 0;
        wr_k = 0; rd_k = 0; wr_off = 0; wr_data = 0;
        wr2_k = 0; wr2_data = 0;

        // lane0 -> 字节 0..7，lane1 -> 字节 8..15
        wr1(0,        3'd3, 3'd0, 64'hAAAA_AAAA_AAAA_AAAA);
        wr1(0,        3'd3, 3'd1, 64'hA1A1_A1A1_A1A1_A1A1);
        wr1(4,        3'd3, 3'd0, 64'hBBBB_BBBB_BBBB_BBBB);
        wr1(4,        3'd3, 3'd1, 64'hB1B1_B1B1_B1B1_B1B1);
        // 双 lane 写：基址 4 + k=5，两个 lane 一起
        wr2(4, 3'd5, 3'd6, {64'hD2D2_D2D2_D2D2_D2D2,
                            64'hC1C1_C1C1_C1C1_C1C1});

        rd(0, 3);
        if (got[63:0]   !== 64'hAAAA_AAAA_AAAA_AAAA) begin
            $display("BASE0 lane0 MISMATCH got=%h", got[63:0]); errors++; end
        if (got[127:64] !== 64'hA1A1_A1A1_A1A1_A1A1) begin
            $display("BASE0 lane1 MISMATCH got=%h", got[127:64]); errors++; end

        rd(4, 3);
        if (got[63:0]   !== 64'hBBBB_BBBB_BBBB_BBBB) begin
            $display("BASE4 lane0 MISMATCH got=%h", got[63:0]); errors++; end
        if (got[127:64] !== 64'hB1B1_B1B1_B1B1_B1B1) begin
            $display("BASE4 lane1 MISMATCH got=%h", got[127:64]); errors++; end

        rd(4, 5);
        if (got[63:0]   !== 64'hC1C1_C1C1_C1C1_C1C1) begin
            $display("W2 k5 lane0 MISMATCH got=%h", got[63:0]); errors++; end
        rd(4, 6);
        if (got[127:64] !== 64'hD2D2_D2D2_D2D2_D2D2) begin
            $display("W2 k6 lane1 MISMATCH got=%h", got[127:64]); errors++; end

        // 基址 0 未被基址 4 的写覆盖
        rd(0, 3);
        if (got[63:0] !== 64'hAAAA_AAAA_AAAA_AAAA) begin
            $display("BASE0 clobbered got=%h", got[63:0]); errors++; end

        if (errors == 0) $display("TB_WBUF_FLAT PASS");
        else             $display("TB_WBUF_FLAT FAIL errors=%0d", errors);
        $finish;
    end
endmodule
