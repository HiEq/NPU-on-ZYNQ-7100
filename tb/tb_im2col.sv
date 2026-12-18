`timescale 1ns/1ps
// Self-checking tb: 8x8 image, 3x3 conv, im2col -> [woff][m] A stream.
module tb_im2col;
    localparam int IMG_W = 8, IMG_H = 8, KS = 3;
    localparam int OUT_W = IMG_W - KS + 1;
    localparam int OUT_H = IMG_H - KS + 1;
    localparam int M = OUT_W * OUT_H;   // 36
    localparam int K = KS * KS;         // 9
    localparam int NW = (K + 7) / 8;    // 2

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic        img_we;
    logic [15:0] img_addr;
    logic [7:0]  img_data;
    logic        start, busy, done;
    logic        a_valid, a_last, a_ready;
    logic [63:0] a_data;
    logic [5:0]  a_m;
    logic [1:0]  a_woff;

    im2col #(.IMG_W(IMG_W), .IMG_H(IMG_H), .KS(KS)) dut (
        .clk(clk), .rst_n(rst_n),
        .img_we(img_we), .img_addr(img_addr), .img_data(img_data),
        .start(start), .busy(busy), .done(done),
        .a_valid(a_valid), .a_last(a_last), .a_ready(a_ready),
        .a_data(a_data), .a_m(a_m), .a_woff(a_woff)
    );

    logic [7:0] img [0:IMG_W*IMG_H-1];
    logic [7:0] exp_data [0:NW*M-1][0:7];
    int errors = 0, beats = 0;

    initial begin
        a_ready = 1'b1;
        img_we  = 1'b0;
        for (int i = 0; i < IMG_W*IMG_H; i++) begin
            img[i] = (i * 37 + 11) & 8'hFF;
            @(negedge clk);
            img_we = 1'b1; img_addr = i[15:0]; img_data = img[i];
        end
        @(negedge clk);
        img_we = 1'b0;

        // expected A stream
        for (int w = 0; w < NW; w++)
            for (int m = 0; m < M; m++)
                for (int b = 0; b < 8; b++) begin
                    automatic int kk = 8*w + b;
                    if (kk < K) begin
                        automatic int orow = m / OUT_W;
                        automatic int ocol = m % OUT_W;
                        exp_data[w*M+m][b] = img[(orow + kk/KS)*IMG_W + (ocol + kk%KS)];
                    end else
                        exp_data[w*M+m][b] = 8'h00;
                end

        rst_n = 1'b1;
        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;

        forever begin
            @(posedge clk);
            if (a_valid) begin
                if (a_m !== beats % M || a_woff !== beats / M) begin
                    $display("ADDR MISMATCH beat=%0d m=%0d(exp %0d) woff=%0d(exp %0d)",
                             beats, a_m, beats % M, a_woff, beats / M);
                    errors++;
                end
                for (int b = 0; b < 8; b++)
                    if (a_data[8*b +: 8] !== exp_data[beats][b]) begin
                        $display("DATA MISMATCH beat=%0d b=%0d got=%0d exp=%0d",
                                 beats, b, a_data[8*b +: 8], exp_data[beats][b]);
                        errors++;
                    end
                if (a_last !== (beats == NW*M-1)) begin
                    $display("LAST MISMATCH beat=%0d last=%0d", beats, a_last);
                    errors++;
                end
                beats++;
            end
            if (done) break;
        end

        if (beats != NW*M) begin
            $display("BEAT COUNT got=%0d exp=%0d", beats, NW*M);
            errors++;
        end
        if (errors == 0) $display("TB_IM2COL PASS beats=%0d", beats);
        else             $display("TB_IM2COL FAIL errors=%0d beats=%0d", errors, beats);
        $finish;
    end
endmodule
