`timescale 1ns/1ps
// ============================================================================
// tb_im2col_gen.sv -- self-checking tb for the V4.2 generic im2col engine
//
//   case 1  3x3 / stride 1 / pad 1 / C=3   (CIFAR-ish)
//   case 2  3x3 / stride 2 / pad 1 / C=8
//   case 3  2x2 / stride 1 / pad 0 / C=2
//   case 4  negative control: pad* written wrong on purpose (engine pad 0,
//           golden pad 1) -> the checker must report mismatches
// Everything is compared byte-exactly against the golden model below.
// ============================================================================
module tb_im2col_gen;
    localparam int IMG_AW = 13;
    localparam int A_AW   = 15;

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic        we;
    logic [11:0] waddr, raddr;
    logic [31:0] wdata, rdata;
    logic        busy, done;

    im2col_gen #(.IMG_AW(IMG_AW), .A_AW(A_AW)) dut (
        .clk(clk), .rst_n(rst_n),
        .we(we), .waddr(waddr), .wdata(wdata), .raddr(raddr), .rd_stb(1'b0), .rdata(rdata),
        .busy(busy), .done(done)
    );

    localparam logic [11:0] R_JUMP = 12'h03C;
    localparam logic [11:0] R_SC   = 12'h068;
    localparam logic [11:0] R_OSTEP= 12'h06C;
    localparam logic [11:0] R_STAT = 12'h0C8;
    localparam logic [11:0] R_ARD  = 12'h0CC;
    localparam logic [11:0] R_IMWR = 12'h0D0;
    localparam logic [11:0] R_IMRD = 12'h0D4;
    localparam logic [11:0] R_H    = 12'h0D8;
    localparam logic [11:0] R_W    = 12'h0DC;
    localparam logic [11:0] R_C    = 12'h0E0;
    localparam logic [11:0] R_RS   = 12'h0E4;
    localparam logic [11:0] R_CFG  = 12'h0E8;
    localparam logic [11:0] R_OH   = 12'h0EC;
    localparam logic [11:0] R_OW   = 12'h0F0;
    localparam logic [11:0] R_BASE = 12'h0F4;
    localparam logic [11:0] R_M    = 12'h0F8;
    localparam logic [11:0] R_CTRL = 12'h0FC;

    task automatic wr(input [11:0] a, input [31:0] d);
        @(negedge clk); we = 1; waddr = a; wdata = d;
        @(negedge clk); we = 0;
    endtask

    task automatic rd(input [11:0] a, output [31:0] d);
        @(negedge clk); raddr = a;
        #1 d = rdata;
    endtask

    task automatic rd_byte(input int addr, output [7:0] d);
        logic [31:0] t;
        wr(R_ARD, addr[31:0]);
        rd(R_ARD, t); rd(R_ARD, t); rd(R_ARD, t);
        d = t[7:0];
    endtask

    int errors = 0;
    int im[0:(1<<IMG_AW)-1];

    task automatic wr_img_byte(input int a, input [7:0] d);
        wr(R_IMWR, (32'(a) & 32'h1FFF) | (32'(d) << 16));
    endtask

    // engine geometry uses pad_cfg; the golden uses pad_ref.  They are equal
    // for the positive cases and differ for the negative control.
    task automatic run_case(input int W, H, C, R, S, stride, pad_cfg, pad_ref,
                            input bit expect_bad);
        int OW, OH, K, NW, M, BASE, SC, OSTEP, JUMP;
        int ih, iw, r, s, c, m, k, oh, ow, exp, got, bad, pad;
        logic [7:0] v;

        pad = pad_ref;
        OW = (W + 2*pad - S) / stride + 1;
        OH = (H + 2*pad - R) / stride + 1;
        K  = R*S*C;  NW = (K + 7) / 8;  M = OW*OH;
        BASE  = (-pad_cfg)*W*C + (-pad_cfg)*C;
        SC    = stride*C;
        OSTEP = stride*W*C - (OW-1)*stride*C;
        JUMP  = W*C - S*C + 1;

        for (int i = 0; i < W*H*C; i++) begin
            im[i] = $urandom_range(0, 255);
            wr_img_byte(i, im[i][7:0]);
        end

        // debug: verify the image buffer itself through the host port
        begin
            logic [31:0] t;
            int badimg;
            badimg = 0;
            for (int i = 0; i < W*H*C; i++) begin
                wr(R_IMRD, i);
                rd(R_IMRD, t); rd(R_IMRD, t); rd(R_IMRD, t);
                if (t[7:0] != im[i][7:0]) begin
                    badimg++;
                    if (badimg <= 3)
                        $display("  IMG MISMATCH off=%0d got=%02x exp=%02x", i, t[7:0], im[i][7:0]);
                end
            end
            $display("  image buffer: %0d bad of %0d", badimg, W*H*C);
        end
        wr(R_H, H); wr(R_W, W); wr(R_C, C);
        wr(R_RS, {8'(R), 8'(S)});
        wr(R_CFG, {8'(stride), 8'(pad_cfg)});
        wr(R_OH, OH); wr(R_OW, OW); wr(R_M, M);
        wr(R_BASE, BASE[23:0]);
        wr(R_SC, SC[23:0]);
        wr(R_OSTEP, OSTEP[23:0]);
        wr(R_JUMP, JUMP[23:0]);
        wr(R_CTRL, 32'h1);

        begin : wait_done
            logic [31:0] st;
            for (int t = 0; t < 2000000; t++) begin
                rd(R_STAT, st);
                if (st[1]) break;
            end
            if (!st[1]) begin
            $display("  TIMEOUT W%0d H%0d C%0d R%0d S%0d", W, H, C, R, S);
            errors++;
            return;
            end
        end

        bad = 0;
        for (m = 0; m < M; m++) begin
            oh = m / OW;  ow = m % OW;
            for (k = 0; k < NW*8; k++) begin
                if (k < K) begin
                    r = k / (S*C);  s = (k / C) % S;  c = k % C;
                    ih = oh*stride + r - pad;
                    iw = ow*stride + s - pad;
                    if (ih >= 0 && ih < H && iw >= 0 && iw < W)
                        exp = im[(ih*W + iw)*C + c];
                    else exp = 0;
                end else exp = 0;
                begin
                    logic [7:0] g;
                    rd_byte((m*NW + k/8)*8 + (k % 8), g);
                    got = g;
                end
                if (got != exp) begin
                    bad++;
                    if (bad <= 4)
                        $display("  MISMATCH m=%0d k=%0d got=%02x exp=%02x",
                                 m, k, got, exp);
                end
            end
        end
        $display("  W%0d H%0d C%0d R%0d S%0d s%0d pad%0d: %0d/%0d bytes bad",
                 W, H, C, R, S, stride, pad_cfg, bad, M*NW*8);
        if (expect_bad) begin
            if (bad == 0) begin
                $display("  NEG FAILED: expected mismatches, got none");
                errors++;
            end else $display("  NEG OK");
        end else if (bad != 0) errors++;
    endtask

    initial begin
        we = 0; waddr = 0; wdata = 0; raddr = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        $display("IM2COL_GEN case 1");
        run_case(8, 6, 3, 3, 3, 1, 1, 1, 0);
        $display("IM2COL_GEN case 2");
        run_case(10, 4, 8, 3, 3, 2, 1, 1, 0);
        $display("IM2COL_GEN case 3");
        run_case(5, 5, 2, 2, 2, 1, 0, 0, 0);
        $display("IM2COL_GEN case 4 (negative control: pad 0 vs golden pad 1)");
        run_case(8, 6, 3, 3, 3, 1, 0, 1, 1);

        if (errors == 0) $display("TB_IM2COL_GEN PASS");
        else             $display("TB_IM2COL_GEN FAIL (%0d)", errors);
        $finish;
    end
endmodule
