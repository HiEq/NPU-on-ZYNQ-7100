`timescale 1ns/1ps
// ============================================================================
// tb_vunit.sv -- self-checking testbench for the V4.1 vector unit
//
// Covers all 10 ops with corner + random data:
//   * elementwise ops are compared against a golden model with the same
//     saturating int32 semantics,
//   * OP_SUM / OP_MAXR are checked against a golden reduction (lane 0 only),
//   * OP_EXP2 / OP_RSQRT are checked against real math with the tolerances
//     from the spec (0.01 / 0.02 absolute in Q16.16 units),
//   * a negative control deliberately corrupts one result and confirms the
//     checker reports mismatches.
//
// The driver inserts random input bubbles so the in_ready/in_valid handshake
// and the four-stage output pipeline (V4.1-b) are exercised; the testbench is
// latency-agnostic and only requires that outputs stay in order.
// ============================================================================
module tb_vunit;
    localparam int LANES = 8;
    localparam int W     = 32;
    localparam int NMAX  = 1024;
    localparam int NCORN = 20;

    logic clk = 0;
    always #5 clk = ~clk;

    logic                rst_n = 0;
    logic                start = 0;
    logic [3:0]          op = 0;
    logic [4:0]          shift = 0;
    logic signed [31:0]  scalar = 0;
    logic [15:0]         n_elems = 0;
    logic                in_valid = 0;
    logic [LANES*W-1:0]  in_data = '0;

    logic                in_ready;
    logic                out_valid;
    logic [LANES*W-1:0]  out_data;
    logic                out_last;
    logic                busy;
    logic                done;

    vunit #(.LANES(LANES), .W(W)) dut (
        .clk(clk), .rst_n(rst_n), .ce(1'b1), .start(start),
        .op(op), .shift(shift), .scalar(scalar), .n_elems(n_elems),
        .in_valid(in_valid), .in_data(in_data), .in_ready(in_ready),
        .out_valid(out_valid), .out_data(out_data), .out_last(out_last),
        .busy(busy), .done(done)
    );

    int          errors = 0;
    int          i, j, b, l, q;
    bit          inject = 0;
    real         max_e2_err = 0.0;
    real         max_rs_err = 0.0;
    logic [31:0] src     [0:NMAX-1];
    logic [31:0] exp_out [0:NMAX-1];
    logic [31:0] got     [0:NMAX-1];
    logic [31:0] cvals   [0:NCORN-1];

    // ------------------------------------------------------------------
    // Golden model helpers (same saturating int32 semantics as the DUT)
    // ------------------------------------------------------------------
    function automatic logic signed [31:0] g_sat(input logic signed [63:0] v);
        if (v > 64'sd2147483647)       g_sat = 32'sh7FFF_FFFF;
        else if (v < -64'sd2147483648) g_sat = 32'sh8000_0000;
        else                           g_sat = v[31:0];
    endfunction

    function automatic logic signed [31:0] g_add(
        input logic signed [31:0] a,
        input logic signed [31:0] b
    );
        g_add = g_sat({{32{a[31]}}, a} + {{32{b[31]}}, b});
    endfunction

    function automatic logic signed [31:0] g_mul(
        input logic signed [31:0] a,
        input logic signed [31:0] b,
        input int                 sh
    );
        logic signed [63:0] p;
        p = {{32{a[31]}}, a} * {{32{b[31]}}, b};
        p = p >>> sh;
        g_mul = g_sat(p);
    endfunction

    function automatic logic [31:0] golden(
        input int                o,
        input int                sh,
        input logic signed [31:0] scl,
        input logic [31:0]       d
    );
        logic signed [31:0] a, s;
        a = d;
        s = scl;
        case (o)
            0: golden = g_add(a, s);
            1: golden = g_mul(a, s, sh);
            2: golden = (a > s) ? a : s;
            3: golden = (a < s) ? a : s;
            4: golden = (a < 0) ? 32'sd0 : a;
            5: golden = a >>> sh;
            default: golden = 32'h0;
        endcase
    endfunction

    // ------------------------------------------------------------------
    // Utilities
    // ------------------------------------------------------------------
    task automatic init_corners();
        cvals[0]  = 32'h0000_0000;
        cvals[1]  = 32'h0000_0001;
        cvals[2]  = 32'hFFFF_FFFF;   // -1
        cvals[3]  = 32'h7FFF_FFFF;   // INT32_MAX
        cvals[4]  = 32'h8000_0000;   // INT32_MIN
        cvals[5]  = 32'h0001_0000;
        cvals[6]  = 32'hFFFF_0000;
        cvals[7]  = 32'h4000_0000;
        cvals[8]  = 32'hC000_0000;
        cvals[9]  = 32'h0000_7FFF;
        cvals[10] = 32'h0000_8000;
        cvals[11] = 32'h7FFF_FFFE;
        cvals[12] = 32'h8000_0001;
        cvals[13] = 32'h0000_0002;
        cvals[14] = 32'hFFFF_FFFE;   // -2
        cvals[15] = 32'h1234_5678;
        cvals[16] = 32'hEDCB_A988;
        cvals[17] = 32'h0000_FFFF;
        cvals[18] = 32'h7FFF_8000;
        cvals[19] = 32'h8000_8000;
    endtask

    task automatic fill_mixed(input int n);
        for (int t = 0; t < n; t++) begin
            if (t < NCORN) src[t] = cvals[t];
            else           src[t] = $urandom;
        end
    endtask

    task automatic apply_reset();
        rst_n    = 0;
        start    = 0;
        in_valid = 0;
        op       = 0;
        shift    = 0;
        scalar   = 0;
        n_elems  = 0;
        in_data  = '0;
        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);
    endtask

    // ------------------------------------------------------------------
    // Drive one command: start -> random-gap input beats -> collect outputs
    // ------------------------------------------------------------------
    task automatic run_op(
        input int                 o,
        input int                 sh,
        input logic signed [31:0] scl,
        input int                 n
    );
        int   beats, bidx, oidx, guard, dseen;
        logic accept_now, last_expect;

        beats = n / LANES;
        bidx  = 0;
        oidx  = 0;
        guard = 0;
        dseen = 0;

        @(negedge clk);
        in_valid = 0;
        op       = o[3:0];
        shift    = sh[4:0];
        scalar   = scl;
        n_elems  = n[15:0];
        start    = 1;
        @(negedge clk);
        start = 0;

        while (oidx < n) begin
            if (bidx < beats) begin
                if ($urandom_range(0, 3) != 0) begin
                    in_valid = 1;
                    for (int t = 0; t < LANES; t++)
                        in_data[t*W +: W] = src[bidx*LANES + t];
                end else begin
                    in_valid = 0;
                end
            end else begin
                in_valid = 0;
            end

            accept_now = in_valid && in_ready;

            @(posedge clk); #1;
            if (out_valid) begin
                if (oidx + LANES > n) begin
                    $display("FAIL extra output beat op=%0d oidx=%0d", o, oidx);
                    errors++;
                end else begin
                    for (int t = 0; t < LANES; t++)
                        got[oidx + t] = out_data[t*W +: W];
                    last_expect = ((oidx + LANES) >= n);
                    if (out_last !== last_expect) begin
                        $display("FAIL out_last op=%0d oidx=%0d last=%0b exp=%0b",
                                 o, oidx, out_last, last_expect);
                        errors++;
                    end
                    oidx += LANES;
                end
            end
            if (accept_now) bidx++;

            guard++;
            if (guard > n + beats + 200) begin
                $display("FAIL timeout op=%0d bidx=%0d oidx=%0d", o, bidx, oidx);
                errors++;
                in_valid = 0;
                return;
            end
            @(negedge clk);
        end

        in_valid = 0;
        for (int k = 0; k < 8; k++) begin
            @(posedge clk); #1;
            if (done) begin
                dseen = 1;
                if (busy) begin
                    $display("FAIL busy high with done op=%0d", o);
                    errors++;
                end
                break;
            end
            @(negedge clk);
        end
        if (!dseen) begin
            $display("FAIL missing done op=%0d", o);
            errors++;
        end else begin
            @(posedge clk); #1;
            if (done) begin
                $display("FAIL done wider than 1 cycle op=%0d", o);
                errors++;
            end
            @(negedge clk);
        end
    endtask

    // ------------------------------------------------------------------
    // Checkers
    // ------------------------------------------------------------------
    task automatic cmp_eq(input int n, input string tag);
        logic [31:0] g;
        for (int t = 0; t < n; t++) begin
            g = got[t];
            if (inject && (t == 5)) g = g ^ 32'h0000_0001;
            if (g !== exp_out[t]) begin
                errors++;
                if (errors <= 25)
                    $display("MISMATCH %s idx=%0d got=%08h exp=%08h",
                             tag, t, g, exp_out[t]);
            end
        end
    endtask

    task automatic cmp_exp2(input int n, input string tag);
        real xr, refv, gr, err;
        for (int t = 0; t < n; t++) begin
            xr  = $itor($signed(src[t])) / 65536.0;
            gr  = $itor($signed(got[t])) / 65536.0;
            refv = $exp(xr * 0.6931471805599453);
            err = (gr > refv) ? (gr - refv) : (refv - gr);
            if (err > max_e2_err) max_e2_err = err;
            if (err > 0.01) begin
                errors++;
                if (errors <= 25)
                    $display("EXP2 MISMATCH %s idx=%0d x=%.6f got=%.6f ref=%.6f",
                             tag, t, xr, gr, refv);
            end
        end
    endtask

    task automatic cmp_rsqrt(input int n, input string tag);
        real xr, refv, gr, err;
        for (int t = 0; t < n; t++) begin
            xr  = $itor($signed(src[t])) / 65536.0;
            gr  = $itor($signed(got[t])) / 65536.0;
            refv = 1.0 / $sqrt(xr);
            err = (gr > refv) ? (gr - refv) : (refv - gr);
            if (err > max_rs_err) max_rs_err = err;
            if (err > 0.02) begin
                errors++;
                if (errors <= 25)
                    $display("RSQRT MISMATCH %s idx=%0d x=%.6f got=%.6f ref=%.6f",
                             tag, t, xr, gr, refv);
            end
        end
    endtask

    // ------------------------------------------------------------------
    // Main sequence
    // ------------------------------------------------------------------
    initial begin : main
        init_corners();
        apply_reset();

        // ---------------- OP_ADD ----------------
        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(0, 0, 32'sd0, src[i]);
        run_op(0, 0, 32'sd0, 64);  cmp_eq(64, "ADD 0");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(0, 0, 32'sd12345, src[i]);
        run_op(0, 0, 32'sd12345, 64); cmp_eq(64, "ADD 12345");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(0, 0, 32'sh7FFF_FFFF, src[i]);
        run_op(0, 0, 32'sh7FFF_FFFF, 64); cmp_eq(64, "ADD MAX");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(0, 0, 32'sh8000_0000, src[i]);
        run_op(0, 0, 32'sh8000_0000, 64); cmp_eq(64, "ADD MIN");

        // ---------------- OP_MUL ----------------
        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(1, 0, 32'sd3, src[i]);
        run_op(1, 0, 32'sd3, 64); cmp_eq(64, "MUL 3<<0");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(1, 8, -32'sd123456, src[i]);
        run_op(1, 8, -32'sd123456, 64); cmp_eq(64, "MUL -123456>>8");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(1, 16, 32'sh7FFF_FFFF, src[i]);
        run_op(1, 16, 32'sh7FFF_FFFF, 64); cmp_eq(64, "MUL MAX>>16");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(1, 0, 32'sh8000_0000, src[i]);
        run_op(1, 0, 32'sh8000_0000, 64); cmp_eq(64, "MUL MIN");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(1, 31, -32'sd7, src[i]);
        run_op(1, 31, -32'sd7, 64); cmp_eq(64, "MUL -7>>31");

        // ---------------- OP_MAX / OP_MIN ----------------
        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(2, 0, 32'sd0, src[i]);
        run_op(2, 0, 32'sd0, 64); cmp_eq(64, "MAX 0");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(2, 0, 32'sh7FFF_FFFF, src[i]);
        run_op(2, 0, 32'sh7FFF_FFFF, 64); cmp_eq(64, "MAX MAX");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(3, 0, 32'sd0, src[i]);
        run_op(3, 0, 32'sd0, 64); cmp_eq(64, "MIN 0");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(3, 0, 32'sh8000_0000, src[i]);
        run_op(3, 0, 32'sh8000_0000, 64); cmp_eq(64, "MIN MIN");

        // ---------------- OP_RELU ----------------
        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(4, 0, 32'sd0, src[i]);
        run_op(4, 0, 32'sd0, 64); cmp_eq(64, "RELU");

        // ---------------- OP_SHIFT ----------------
        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(5, 0, 32'sd0, src[i]);
        run_op(5, 0, 32'sd0, 64); cmp_eq(64, "SHIFT 0");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(5, 1, 32'sd0, src[i]);
        run_op(5, 1, 32'sd0, 64); cmp_eq(64, "SHIFT 1");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(5, 16, 32'sd0, src[i]);
        run_op(5, 16, 32'sd0, 64); cmp_eq(64, "SHIFT 16");

        fill_mixed(64);
        for (i = 0; i < 64; i++) exp_out[i] = golden(5, 31, 32'sd0, src[i]);
        run_op(5, 31, 32'sd0, 64); cmp_eq(64, "SHIFT 31");

        // ---------------- OP_SUM ----------------
        fill_mixed(64);
        for (b = 0; b < 8; b++) begin
            logic signed [31:0] acc;
            acc = 0;
            for (l = 0; l < LANES; l++) acc = g_add(acc, src[b*LANES + l]);
            exp_out[b*LANES] = acc;
            for (l = 1; l < LANES; l++) exp_out[b*LANES + l] = 32'h0;
        end
        run_op(6, 0, 32'sd0, 64); cmp_eq(64, "SUM");

        // ---------------- OP_MAXR ----------------
        fill_mixed(64);
        for (b = 0; b < 8; b++) begin
            logic signed [31:0] mx;
            mx = src[b*LANES];
            for (l = 1; l < LANES; l++)
                if ($signed(src[b*LANES + l]) > mx) mx = src[b*LANES + l];
            exp_out[b*LANES] = mx;
            for (l = 1; l < LANES; l++) exp_out[b*LANES + l] = 32'h0;
        end
        run_op(7, 0, 32'sd0, 64); cmp_eq(64, "MAXR");

        // ---------------- OP_EXP2 (accuracy in [-8, 8]) ----------------
        for (q = 0; q < 64; q++) begin
            case (q)
                0:  src[q] = 32'shFFF8_0000;  // -8
                1:  src[q] = 32'shFFFC_0000;  // -4
                2:  src[q] = 32'shFFFF_0000;  // -1
                3:  src[q] = 32'sh0000_0000;  // 0
                4:  src[q] = 32'sh0001_0000;  // 1
                5:  src[q] = 32'sh0002_0000;  // 2
                6:  src[q] = 32'sh0004_0000;  // 4
                7:  src[q] = 32'sh0008_0000;  // 8
                8:  src[q] = 32'sh0000_7FFF;  // +0.49999
                9:  src[q] = 32'shFFFF_8000;  // -0.5
                10: src[q] = 32'sh0003_8000;  // 3.5
                11: src[q] = 32'shFFFA_0000;  // -6
                12: src[q] = 32'sh0003_E000;  // 3.875
                13: src[q] = 32'sh0007_FF00;  // 7.996
                14: src[q] = 32'shFFF9_0000;  // -7
                15: src[q] = 32'sh0000_0100;  // +1/256
                default: src[q] = 32'($urandom_range(0, 1048576)) - 32'sd524288;
            endcase
        end
        run_op(8, 0, 32'sd0, 64); cmp_exp2(64, "EXP2");

        // OP_EXP2 saturation / underflow
        src[0] = 32'sd16  * 65536;   // 2^16 -> overflow, clip
        src[1] = 32'sd20  * 65536;
        src[2] = 32'sd15  * 65536;   // 2^15 -> 0x80000000, still fits
        src[3] = 32'sd100 * 65536;
        src[4] = -32'sd20 * 65536;   // underflow -> 0
        src[5] = -32'sd40 * 65536;
        src[6] = -32'sd100 * 65536;
        src[7] = 32'shFFF8_0000;     // -8 -> 256 (0x100)
        exp_out[0] = 32'hFFFF_FFFF;
        exp_out[1] = 32'hFFFF_FFFF;
        exp_out[2] = 32'h8000_0000;
        exp_out[3] = 32'hFFFF_FFFF;
        for (i = 4; i < 7; i++) exp_out[i] = 32'h0;
        exp_out[7] = 32'h0000_0100;
        run_op(8, 0, 32'sd0, 8); cmp_eq(8, "EXP2 clip");

        // ---------------- OP_RSQRT (accuracy in [0.25, 16]) ----------------
        // Random inputs are log-uniform (uniform inside each octave) so the
        // tight low-x part of the tolerance is actually exercised.
        for (q = 0; q < 128; q++) begin
            case (q)
                0:  src[q] = 32'd16384;     // 0.25
                1:  src[q] = 32'd32768;     // 0.5
                2:  src[q] = 32'd65536;     // 1.0
                3:  src[q] = 32'd131072;    // 2.0
                4:  src[q] = 32'd262144;    // 4.0
                5:  src[q] = 32'd524288;    // 8.0
                6:  src[q] = 32'd1048576;   // 16.0
                7:  src[q] = 32'd1048575;   // just below 16
                8:  src[q] = 32'd16385;
                9:  src[q] = 32'd65535;
                10: src[q] = 32'd200000;
                11: src[q] = 32'd300000;
                12: src[q] = 32'd900000;
                13: src[q] = 32'd777777;
                14: src[q] = 32'd196608;    // 3.0
                15: src[q] = 32'd1048574;
                default: begin
                    int ee;
                    ee = $urandom_range(14, 19);   // raw in [2^14, 2^20)
                    src[q] = (32'd1 << ee) | ($urandom & ((32'd1 << ee) - 32'd1));
                end
            endcase
        end
        run_op(9, 0, 32'sd0, 128); cmp_rsqrt(128, "RSQRT");

        // OP_RSQRT clamp: negative / zero -> 0xFFFFFFFF
        src[0] = 32'h0000_0000;
        src[1] = 32'hFFFF_FFFF;     // -1
        src[2] = 32'h8000_0000;     // INT32_MIN
        src[3] = 32'hFFFF_CFC7;     // -12345
        src[4] = 32'hFFF0_0000;     // -1.0
        src[5] = 32'hFFFF_FFFF;
        src[6] = 32'h8000_0001;
        src[7] = 32'hFFFF_0000;     // -65536
        for (i = 0; i < 8; i++) exp_out[i] = 32'hFFFF_FFFF;
        run_op(9, 0, 32'sd0, 8); cmp_eq(8, "RSQRT clamp");

        // ---------------- Negative control ----------------
        begin
            int err_before, err_after;
            fill_mixed(64);
            for (i = 0; i < 64; i++) exp_out[i] = golden(0, 0, 32'sd7, src[i]);
            err_before = errors;
            inject = 1;
            run_op(0, 0, 32'sd7, 64);
            cmp_eq(64, "NEG");
            inject = 0;
            err_after = errors;
            errors = err_before;
            if (err_after > err_before) $display("TB_VUNIT NEG OK");
            else begin
                $display("FAIL negative control not detected");
                errors++;
            end
        end

        $display("EXP2 max abs err in [-8,8] = %.6f (tol 0.01)", max_e2_err);
        $display("RSQRT max abs err in [0.25,16] = %.6f (tol 0.02)", max_rs_err);
        if (errors == 0) $display("TB_VUNIT PASS");
        else             $display("TB_VUNIT FAIL errors=%0d", errors);
        $finish;
    end

endmodule
