// ============================================================================
// vunit.sv -- V4.1 vector / mixed-precision unit (standalone module)
//
// Not wired into npu_axi_top / the block design yet.  The interface below is
// the contract that the integration step will use.
//
// Ops (op[3:0]):
//   0 OP_ADD    out = sat32(in + scalar)
//   1 OP_MUL    out = sat32((in * scalar) >>> shift)   (64-bit intermediate)
//   2 OP_MAX    out = max(in, scalar)
//   3 OP_MIN    out = min(in, scalar)
//   4 OP_RELU   out = (in < 0) ? 0 : in
//   5 OP_SHIFT  out = in >>> shift (arithmetic)
//   6 OP_SUM    saturating sum of the LANES lanes -> lane 0, other lanes 0
//               (lane 0 + lane 1 + ... + lane LANES-1, saturating each add)
//   7 OP_MAXR   max of the LANES lanes -> lane 0, other lanes 0
//   8 OP_EXP2   2^x.  x is Q16.16 signed, result is Q16.16 scaled
//               (0x00010000 == 1.0), clipped to 0xFFFFFFFF on overflow.
//               Uses a 64-entry LUT over the fractional part plus linear
//               interpolation and an integer left/right shift.
//   9 OP_RSQRT  1/sqrt(x).  x is Q16.16, x > 0 (designed for x <= 2^20).
//               Result is Q16.16.  x <= 0 is clipped to 0xFFFFFFFF.
//               Uses a 48-entry LUT (v in [1,4), step 1/16) as the initial
//               guess plus one Newton-Raphson step.
//
// Streaming:
//   * start is a one-cycle pulse.  op/shift/scalar/n_elems are latched and
//     busy rises.  A start while busy is ignored.  The first input beat must
//     be presented in the cycle after start (in_ready is low in the start
//     cycle).
//   * in_ready = busy && (elements received < n_elems).  One beat per cycle
//     is accepted; a beat carries LANES elements.
//   * V4.1-b: deep pipeline, one beat/cycle throughput in every case.
//     S0 is a plain input register (no CDC).  After it, ADD/MUL/MAX/MIN/RELU/
//     SHIFT/MAXR/EXP2 have four stages: a beat accepted in cycle T produces
//     out_valid/out_data/out_last in cycle T+5.  OP_SUM and OP_RSQRT have seven
//     stages (out at T+8): SUM needs seven serial saturating adds, RSQRT needs
//     one multiply (or one small add) per stage.  op is latched for the whole
//     transaction, so the latencies never mix, and start/done is identical for
//     every op.
//
// Pipeline (all stages advance together on ce):
//   S0  input register (beat + valid/last)
//   S1  multiply product (64b), elementwise precompute, SUM lane0+lane1,
//       EXP2 LUT base+slope*frac, RSQRT normalisation (m2, eu)
//   S2  MUL: product >>> shift (64b barrel shifter only);  EXP2: interpolation;
//       RSQRT: M, mo and LUT seed y0;  SUM: + lane2
//   S3  MUL: saturate the shifted product;  EXP2: n-dependent shift + clip;
//       RSQRT: p1 = M*y0;  SUM: + lane3
//   S4  RSQRT: p2 = t*y0;  SUM: + lane4;  short ops register out_q here
//   S5  RSQRT: u, vv = 1.5 - 0.5*u (Q14);  SUM: + lane5
//   S6  RSQRT: p3 = y0*vv, y1 = p3 >>> 14;  SUM: + lane6
//   S7  RSQRT: final shift + saturate -> out_rs;  SUM: + lane7 -> r7_sum
//   * out_last is high on the final output beat.
//   * busy stays high until the final output beat, then falls.
//   * done pulses for one cycle, one cycle after the final output beat.
//   * n_elems must be a non-zero multiple of LANES.
//   * Reset is synchronous, active low.
//
// Fixed-point notes:
//   * OP_EXP2 works on 32-bit Q16.16 only (W must be 32).  For other W the
//     result is 0 (the module is still legal SystemVerilog).
//   * OP_RSQRT likewise works on 32-bit Q16.16 only.
//   * No $pow/$exp/$sqrt inside RTL; the LUTs are plain constants.  The EXP2
//     base table is pinned to LUT ROMs with (* rom_style = "distributed" *);
//     left alone, Vivado merges it into 8 RAMB18s.
// ============================================================================
`timescale 1ns/1ps

module vunit #(
    parameter int LANES = 8,
    parameter int W     = 32
) (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    ce,          // clock enable (tie 1 for 200 MHz)
    input  logic                    start,       // 1-cycle pulse
    input  logic [3:0]              op,
    input  logic [4:0]              shift,       // for OP_SHIFT / OP_MUL scaling
    input  logic signed [W-1:0]     scalar,      // for OP_ADD/OP_MUL/OP_MAX/OP_MIN
    input  logic [15:0]             n_elems,     // total elements, multiple of LANES
    input  logic                    in_valid,
    input  logic [LANES*W-1:0]      in_data,
    output logic                    in_ready,
    output logic                    out_valid,
    output logic [LANES*W-1:0]      out_data,
    output logic                    out_last,
    output logic                    busy,
    output logic                    done         // 1-cycle pulse
);

    // ------------------------------------------------------------------
    // Op codes
    // ------------------------------------------------------------------
    localparam logic [3:0] OP_ADD   = 4'd0;
    localparam logic [3:0] OP_MUL   = 4'd1;
    localparam logic [3:0] OP_MAX   = 4'd2;
    localparam logic [3:0] OP_MIN   = 4'd3;
    localparam logic [3:0] OP_RELU  = 4'd4;
    localparam logic [3:0] OP_SHIFT = 4'd5;
    localparam logic [3:0] OP_SUM   = 4'd6;
    localparam logic [3:0] OP_MAXR  = 4'd7;
    localparam logic [3:0] OP_EXP2  = 4'd8;
    localparam logic [3:0] OP_RSQRT = 4'd9;

    localparam logic signed [W-1:0] VMAX = {1'b0, {(W-1){1'b1}}};
    localparam logic signed [W-1:0] VMIN = {1'b1, {(W-1){1'b0}}};

    // ------------------------------------------------------------------
    // 2^x LUT: 64 nodes over the fractional part, Q22
    //   base [i] = 2^(i/64)                      * 2^22
    //   slope[i] = (2^((i+1)/64) - 2^(i/64))     * 2^22
    // Interpolation: 2^(i/64 + r/1024/64) ~= base + slope*r/1024
    // ------------------------------------------------------------------
    function automatic logic [23:0] exp2_base_q22(input logic [5:0] i);
        case (i)
            6'd0: exp2_base_q22 = 24'h400000;
            6'd1: exp2_base_q22 = 24'h40B269;
            6'd2: exp2_base_q22 = 24'h4166C3;
            6'd3: exp2_base_q22 = 24'h421D14;
            6'd4: exp2_base_q22 = 24'h42D562;
            6'd5: exp2_base_q22 = 24'h438FB1;
            6'd6: exp2_base_q22 = 24'h444C07;
            6'd7: exp2_base_q22 = 24'h450A6B;
            6'd8: exp2_base_q22 = 24'h45CAE1;
            6'd9: exp2_base_q22 = 24'h468D70;
            6'd10: exp2_base_q22 = 24'h47521D;
            6'd11: exp2_base_q22 = 24'h4818EE;
            6'd12: exp2_base_q22 = 24'h48E1EA;
            6'd13: exp2_base_q22 = 24'h49AD16;
            6'd14: exp2_base_q22 = 24'h4A7A78;
            6'd15: exp2_base_q22 = 24'h4B4A17;
            6'd16: exp2_base_q22 = 24'h4C1BF8;
            6'd17: exp2_base_q22 = 24'h4CF023;
            6'd18: exp2_base_q22 = 24'h4DC69D;
            6'd19: exp2_base_q22 = 24'h4E9F6D;
            6'd20: exp2_base_q22 = 24'h4F7A99;
            6'd21: exp2_base_q22 = 24'h505829;
            6'd22: exp2_base_q22 = 24'h513822;
            6'd23: exp2_base_q22 = 24'h521A8B;
            6'd24: exp2_base_q22 = 24'h52FF6B;
            6'd25: exp2_base_q22 = 24'h53E6CA;
            6'd26: exp2_base_q22 = 24'h54D0AD;
            6'd27: exp2_base_q22 = 24'h55BD1D;
            6'd28: exp2_base_q22 = 24'h56AC1F;
            6'd29: exp2_base_q22 = 24'h579DBC;
            6'd30: exp2_base_q22 = 24'h5891FB;
            6'd31: exp2_base_q22 = 24'h5988E2;
            6'd32: exp2_base_q22 = 24'h5A827A;
            6'd33: exp2_base_q22 = 24'h5B7EC9;
            6'd34: exp2_base_q22 = 24'h5C7DD8;
            6'd35: exp2_base_q22 = 24'h5D7FAD;
            6'd36: exp2_base_q22 = 24'h5E8452;
            6'd37: exp2_base_q22 = 24'h5F8BCD;
            6'd38: exp2_base_q22 = 24'h609626;
            6'd39: exp2_base_q22 = 24'h61A366;
            6'd40: exp2_base_q22 = 24'h62B395;
            6'd41: exp2_base_q22 = 24'h63C6BA;
            6'd42: exp2_base_q22 = 24'h64DCDF;
            6'd43: exp2_base_q22 = 24'h65F60A;
            6'd44: exp2_base_q22 = 24'h671246;
            6'd45: exp2_base_q22 = 24'h68319A;
            6'd46: exp2_base_q22 = 24'h69540F;
            6'd47: exp2_base_q22 = 24'h6A79AD;
            6'd48: exp2_base_q22 = 24'h6BA27E;
            6'd49: exp2_base_q22 = 24'h6CCE8B;
            6'd50: exp2_base_q22 = 24'h6DFDDC;
            6'd51: exp2_base_q22 = 24'h6F307A;
            6'd52: exp2_base_q22 = 24'h70666F;
            6'd53: exp2_base_q22 = 24'h719FC5;
            6'd54: exp2_base_q22 = 24'h72DC83;
            6'd55: exp2_base_q22 = 24'h741CB5;
            6'd56: exp2_base_q22 = 24'h756063;
            6'd57: exp2_base_q22 = 24'h76A798;
            6'd58: exp2_base_q22 = 24'h77F25D;
            6'd59: exp2_base_q22 = 24'h7940BC;
            6'd60: exp2_base_q22 = 24'h7A92BF;
            6'd61: exp2_base_q22 = 24'h7BE870;
            6'd62: exp2_base_q22 = 24'h7D41D9;
            6'd63: exp2_base_q22 = 24'h7E9F06;
            default: exp2_base_q22 = 24'h0;
        endcase
    endfunction

    function automatic logic [17:0] exp2_slope_q22(input logic [5:0] i);
        case (i)
            6'd0: exp2_slope_q22 = 18'h0B269;
            6'd1: exp2_slope_q22 = 18'h0B45A;
            6'd2: exp2_slope_q22 = 18'h0B651;
            6'd3: exp2_slope_q22 = 18'h0B84D;
            6'd4: exp2_slope_q22 = 18'h0BA4F;
            6'd5: exp2_slope_q22 = 18'h0BC56;
            6'd6: exp2_slope_q22 = 18'h0BE63;
            6'd7: exp2_slope_q22 = 18'h0C076;
            6'd8: exp2_slope_q22 = 18'h0C28F;
            6'd9: exp2_slope_q22 = 18'h0C4AD;
            6'd10: exp2_slope_q22 = 18'h0C6D1;
            6'd11: exp2_slope_q22 = 18'h0C8FC;
            6'd12: exp2_slope_q22 = 18'h0CB2C;
            6'd13: exp2_slope_q22 = 18'h0CD62;
            6'd14: exp2_slope_q22 = 18'h0CF9F;
            6'd15: exp2_slope_q22 = 18'h0D1E2;
            6'd16: exp2_slope_q22 = 18'h0D42B;
            6'd17: exp2_slope_q22 = 18'h0D67A;
            6'd18: exp2_slope_q22 = 18'h0D8D0;
            6'd19: exp2_slope_q22 = 18'h0DB2C;
            6'd20: exp2_slope_q22 = 18'h0DD8F;
            6'd21: exp2_slope_q22 = 18'h0DFF9;
            6'd22: exp2_slope_q22 = 18'h0E269;
            6'd23: exp2_slope_q22 = 18'h0E4E0;
            6'd24: exp2_slope_q22 = 18'h0E75F;
            6'd25: exp2_slope_q22 = 18'h0E9E4;
            6'd26: exp2_slope_q22 = 18'h0EC70;
            6'd27: exp2_slope_q22 = 18'h0EF03;
            6'd28: exp2_slope_q22 = 18'h0F19D;
            6'd29: exp2_slope_q22 = 18'h0F43E;
            6'd30: exp2_slope_q22 = 18'h0F6E7;
            6'd31: exp2_slope_q22 = 18'h0F998;
            6'd32: exp2_slope_q22 = 18'h0FC4F;
            6'd33: exp2_slope_q22 = 18'h0FF0F;
            6'd34: exp2_slope_q22 = 18'h101D6;
            6'd35: exp2_slope_q22 = 18'h104A4;
            6'd36: exp2_slope_q22 = 18'h1077B;
            6'd37: exp2_slope_q22 = 18'h10A5A;
            6'd38: exp2_slope_q22 = 18'h10D40;
            6'd39: exp2_slope_q22 = 18'h1102F;
            6'd40: exp2_slope_q22 = 18'h11325;
            6'd41: exp2_slope_q22 = 18'h11624;
            6'd42: exp2_slope_q22 = 18'h1192C;
            6'd43: exp2_slope_q22 = 18'h11C3C;
            6'd44: exp2_slope_q22 = 18'h11F54;
            6'd45: exp2_slope_q22 = 18'h12275;
            6'd46: exp2_slope_q22 = 18'h1259F;
            6'd47: exp2_slope_q22 = 18'h128D1;
            6'd48: exp2_slope_q22 = 18'h12C0C;
            6'd49: exp2_slope_q22 = 18'h12F51;
            6'd50: exp2_slope_q22 = 18'h1329E;
            6'd51: exp2_slope_q22 = 18'h135F5;
            6'd52: exp2_slope_q22 = 18'h13955;
            6'd53: exp2_slope_q22 = 18'h13CBF;
            6'd54: exp2_slope_q22 = 18'h14032;
            6'd55: exp2_slope_q22 = 18'h143AE;
            6'd56: exp2_slope_q22 = 18'h14735;
            6'd57: exp2_slope_q22 = 18'h14AC5;
            6'd58: exp2_slope_q22 = 18'h14E5F;
            6'd59: exp2_slope_q22 = 18'h15203;
            6'd60: exp2_slope_q22 = 18'h155B1;
            6'd61: exp2_slope_q22 = 18'h1596A;
            6'd62: exp2_slope_q22 = 18'h15D2D;
            6'd63: exp2_slope_q22 = 18'h160FA;
            default: exp2_slope_q22 = 18'h0;
        endcase
    endfunction

    function automatic logic [15:0] rsqrt_lut_q14(input logic [5:0] i);
        case (i)
            6'd0: rsqrt_lut_q14 = 16'h4000;
            6'd1: rsqrt_lut_q14 = 16'h3E17;
            6'd2: rsqrt_lut_q14 = 16'h3C57;
            6'd3: rsqrt_lut_q14 = 16'h3ABB;
            6'd4: rsqrt_lut_q14 = 16'h393E;
            6'd5: rsqrt_lut_q14 = 16'h37DD;
            6'd6: rsqrt_lut_q14 = 16'h3694;
            6'd7: rsqrt_lut_q14 = 16'h3561;
            6'd8: rsqrt_lut_q14 = 16'h3441;
            6'd9: rsqrt_lut_q14 = 16'h3333;
            6'd10: rsqrt_lut_q14 = 16'h3235;
            6'd11: rsqrt_lut_q14 = 16'h3144;
            6'd12: rsqrt_lut_q14 = 16'h3061;
            6'd13: rsqrt_lut_q14 = 16'h2F8A;
            6'd14: rsqrt_lut_q14 = 16'h2EBD;
            6'd15: rsqrt_lut_q14 = 16'h2DFB;
            6'd16: rsqrt_lut_q14 = 16'h2D41;
            6'd17: rsqrt_lut_q14 = 16'h2C90;
            6'd18: rsqrt_lut_q14 = 16'h2BE7;
            6'd19: rsqrt_lut_q14 = 16'h2B46;
            6'd20: rsqrt_lut_q14 = 16'h2AAB;
            6'd21: rsqrt_lut_q14 = 16'h2A16;
            6'd22: rsqrt_lut_q14 = 16'h2987;
            6'd23: rsqrt_lut_q14 = 16'h28FE;
            6'd24: rsqrt_lut_q14 = 16'h287A;
            6'd25: rsqrt_lut_q14 = 16'h27FB;
            6'd26: rsqrt_lut_q14 = 16'h2780;
            6'd27: rsqrt_lut_q14 = 16'h270A;
            6'd28: rsqrt_lut_q14 = 16'h2698;
            6'd29: rsqrt_lut_q14 = 16'h262A;
            6'd30: rsqrt_lut_q14 = 16'h25BF;
            6'd31: rsqrt_lut_q14 = 16'h2557;
            6'd32: rsqrt_lut_q14 = 16'h24F3;
            6'd33: rsqrt_lut_q14 = 16'h2492;
            6'd34: rsqrt_lut_q14 = 16'h2434;
            6'd35: rsqrt_lut_q14 = 16'h23D9;
            6'd36: rsqrt_lut_q14 = 16'h2380;
            6'd37: rsqrt_lut_q14 = 16'h232A;
            6'd38: rsqrt_lut_q14 = 16'h22D6;
            6'd39: rsqrt_lut_q14 = 16'h2285;
            6'd40: rsqrt_lut_q14 = 16'h2236;
            6'd41: rsqrt_lut_q14 = 16'h21E8;
            6'd42: rsqrt_lut_q14 = 16'h219D;
            6'd43: rsqrt_lut_q14 = 16'h2154;
            6'd44: rsqrt_lut_q14 = 16'h210D;
            6'd45: rsqrt_lut_q14 = 16'h20C7;
            6'd46: rsqrt_lut_q14 = 16'h2083;
            6'd47: rsqrt_lut_q14 = 16'h2041;
            default: rsqrt_lut_q14 = 16'h0;
        endcase
    endfunction

    // ------------------------------------------------------------------
    // Saturating helpers
    // ------------------------------------------------------------------
    function automatic logic signed [W-1:0] sat_w(input logic signed [2*W-1:0] v);
        logic ovf;
        // fits in W bits iff all bits above the sign equal the sign bit
        ovf   = |(v[2*W-1:W] ^ {(W){v[W-1]}});
        sat_w = ovf ? (v[2*W-1] ? VMIN : VMAX) : v[W-1:0];
    endfunction

    // W+1-bit sum (no saturation) and its saturation as two separate steps.
    // In the integrated build the "add + saturate + 5-way op mux" in S1 was
    // 5.5 ns; the adder stays in S1, the saturation moves to S2 (the stage
    // that used to be a pure pass-through), so no latency is added.
    function automatic logic [W:0] add33(
        input logic signed [W-1:0] a,
        input logic signed [W-1:0] b
    );
        add33 = {a[W-1], a} + {b[W-1], b};
    endfunction

    function automatic logic signed [W-1:0] sat33(input logic [W:0] s);
        sat33 = (s[W] != s[W-1]) ? (s[W] ? VMIN : VMAX) : s[W-1:0];
    endfunction

    // W-bit signed add with saturation (W+1-bit adder)
    function automatic logic signed [W-1:0] add_sat(
        input logic signed [W-1:0] a,
        input logic signed [W-1:0] b
    );
        logic signed [W:0] s;
        logic              ovf;
        s   = {a[W-1], a} + {b[W-1], b};
        // Same sign in, different sign out = overflow.  One adder + 2 LUT
        // levels instead of two wide magnitude compares (that compare chain
        // was the critical path in the integrated build).
        ovf = (a[W-1] == b[W-1]) && (s[W-1] != a[W-1]);
        if (ovf)    add_sat = a[W-1] ? VMIN : VMAX;
        else        add_sat = s[W-1:0];
    endfunction

    // ------------------------------------------------------------------
    // OP_EXP2: y = 2^x, x Q16.16 signed -> Q16.16 unsigned, clip 0xFFFFFFFF
    // ------------------------------------------------------------------
    function automatic logic [31:0] exp2_q16(input logic signed [31:0] x);
        logic signed [31:0] n;
        logic [5:0]         idx;
        logic [9:0]         r;
        logic [23:0]        base;
        logic [17:0]        slp;
        logic [27:0]        sp;
        logic [24:0]        interp;
        logic [31:0]        res;
        int                 sh;
        begin
            n    = x >>> 16;          // floor(x), arithmetic
            idx  = x[15:10];          // 64 fractional nodes
            r    = x[9:0];            // residual inside the node
            base = exp2_base_q22(idx);
            slp  = exp2_slope_q22(idx);
            sp   = slp * r;           // 18 x 10 -> fits 28 bits
            interp = {1'b0, base} + {3'b0, (sp >> 10)};

            sh = int'(n) - 6;         // interp is Q22, result is Q16.16
            if (sh >= 0) begin
                // interp < 2^23, so sh=9 still fits in 32 bits (x < 16);
                // from sh=10 (x >= 16) the result is always >= 2^32.
                if (sh > 9) res = 32'hFFFF_FFFF;
                else        res = 32'({8'b0, interp} << sh);
            end else begin
                if (sh < -25) res = 32'h0000_0000;
                else          res = 32'(interp >> (-sh));
            end
            exp2_q16 = res;
        end
    endfunction

    // ------------------------------------------------------------------
    // OP_RSQRT: y = 1/sqrt(x), x Q16.16 positive -> Q16.16
    //   normalize to x = 2^eu * v, v in [1,4), eu even
    //   y0 = LUT(v), then one Newton-Raphson step on v
    //   y  = y0' * 2^(10 - eu/2)   (Q1.14 -> Q16.16)
    // ------------------------------------------------------------------
    function automatic logic [31:0] rsqrt_q16(input logic signed [31:0] x);
        logic [31:0]       xu;
        logic [31:0]       m2;
        logic [15:0]       mo;
        logic [5:0]        idx;
        logic [15:0]       M;
        logic [15:0]       y0;
        logic [31:0]       p1, p2;
        logic [15:0]       t, u;
        logic signed [16:0] vv;
        logic signed [33:0] p3;
        logic signed [16:0] y1;
        logic [31:0]       res;
        int                e, eu, sh, bi;
        begin
            if (x <= 0) begin
                rsqrt_q16 = 32'hFFFF_FFFF;   // negative / zero -> saturated
            end else begin
                xu = x;                      // two's complement bits, positive
                e  = 0;
                for (bi = 0; bi < 32; bi++)
                    if (xu[bi]) e = bi;      // msb position

                if (e >= 20) m2 = xu >> (e - 20);
                else         m2 = xu << (20 - e);   // v in [1,2), Q20

                if (e[0]) begin
                    m2 = m2 << 1;            // v in [2,4)
                    eu = e - 1;
                end else begin
                    eu = e;
                end

                M   = m2[21:6];              // v in Q2.14
                mo  = M - 16'd16384;
                idx = mo[15:10];             // 0..47
                y0  = rsqrt_lut_q14(idx);

                p1 = M * y0;                 // v*y0   in Q2.14
                t  = p1[29:14];
                p2 = t * y0;                 // v*y0^2 in Q2.14
                u  = p2[29:14];
                vv = 17'sd24576 - $signed({1'b0, u[15:1]});   // 1.5 - 0.5*v*y0^2
                p3 = $signed({1'b0, y0}) * vv;
                y1 = p3 >>> 14;

                sh = 10 - (eu >> 1);
                if (y1 <= 0) begin
                    res = 32'h0000_0000;
                end else if (sh >= 0) begin
                    // y1 < 2^15 and sh <= 10, so the result always fits
                    res = 32'(y1[16:0]) << sh;
                end else begin
                    res = 32'(y1 >> (-sh));
                end
                rsqrt_q16 = res;
            end
        end
    endfunction

    // ------------------------------------------------------------------
    // Pipeline registers
    //
    // NOTE: every payload register below is written explicitly, one value
    // per array element, from a single always_ff.  Nothing here is a RAM
    // array and nothing may be inferred as distributed RAM/FFRAM.
    //
    // Two ops need a deeper chain than the rest:
    //   OP_SUM   serial saturating reduction, one add per stage -> 7 stages
    //   OP_RSQRT two LUT/multiply groups plus the Newton step and the final
    //            shift, one multiply (or one small add) per stage -> 7 stages
    // Everything else (ADD/MUL/MAX/MIN/RELU/SHIFT/MAXR/EXP2) finishes at S4.
    // op_q is constant for a whole start..done transaction, so the different
    // output latencies never mix.
    // ------------------------------------------------------------------
    logic [3:0]          op_q;
    logic [4:0]          shift_q;
    logic signed [W-1:0] scalar_q;
    logic [15:0]         n_q;
    logic [15:0]         cnt_q;
    logic                busy_q;
    logic                done_q;

    // valid/last flags travel with the payload, one per stage
    logic                v1, l1, v2, l2, v3, l3, v4, l4;
    logic                v5, l5, v6, l6, v7, l7;

    // Input stage (S0): one plain register between the AXI-Lite wrapper and the
    // S1 adders.  Same clock, no CDC; it keeps the wrapper->adder route out of
    // the datapath (that route was the worst path in the integrated build).
    logic                r0_v, r0_l;
    logic [LANES*W-1:0]  r0_data;

    // S1 payload
    logic signed [2*W-1:0] r1_prod     [LANES];
    logic signed [W-1:0]   r1_lin      [LANES];   // S1 only registers the input
    // Force the 64-entry EXP2 base table (plus its output register) into LUT
    // ROMs.  Without the attribute Vivado merges it into 8 RAMB18s, which adds
    // ~1.5 ns of clock-to-out and competes with the weight-cache BRAMs.
    (* rom_style = "distributed" *)
    logic [23:0]           r1_e2_base  [LANES];
    logic [27:0]           r1_e2_sp    [LANES];
    logic signed [16:0]    r1_e2_n     [LANES];
    logic [31:0]           r1_rs_m2    [LANES];
    logic [5:0]            r1_rs_eu    [LANES];
    logic                  r1_rs_neg   [LANES];

    // S2 payload
    logic        [W-1:0]   r2_res      [LANES];
    logic [24:0]           r2_interp   [LANES];
    logic signed [16:0]    r2_e2_n     [LANES];
    logic [2*W-1:0]        r2_sh       [LANES];   // MUL: shifted 64b product
    logic [15:0]           r2_M        [LANES];   // RSQRT seed input
    logic [15:0]           r2_y0       [LANES];   // RSQRT LUT seed
    logic [5:0]            r2_eu       [LANES];
    logic                  r2_neg      [LANES];

    // S3 payload
    logic        [W-1:0]   r3_res      [LANES];
    logic [31:0]           r3_p1       [LANES];   // RSQRT p1 = M*y0
    logic [15:0]           r3_y0       [LANES];
    logic [5:0]            r3_eu       [LANES];
    logic                  r3_neg      [LANES];

    // S4 payload
    logic [31:0]           r4_p2       [LANES];   // RSQRT p2 = t*y0
    logic [15:0]           r4_y0       [LANES];
    logic [5:0]            r4_eu       [LANES];
    logic                  r4_neg      [LANES];

    // S5 payload
    logic signed [16:0]    r5_vv       [LANES];   // 1.5 - 0.5*u (Q14)
    logic [15:0]           r5_y0       [LANES];
    logic [5:0]            r5_eu       [LANES];
    logic                  r5_neg      [LANES];

    // S6/S7 payload
    logic signed [16:0]    r6_y1       [LANES];
    logic [5:0]            r6_eu       [LANES];
    logic                  r6_neg      [LANES];
    logic [LANES*W-1:0]    out_rs;

    // S4 / output register (all ops except SUM and RSQRT)
    logic [LANES*W-1:0]    out_q;

    // OP_SUM serial saturating chain: one lane consumed per stage.  The queue
    // holds the lanes that stages 2..7 still have to add, in order.
    logic signed [W-1:0]   r1_sum;
    logic signed [W-1:0]   r1_sq [6];   // lanes 2..7
    logic signed [W-1:0]   r2_sum;
    logic signed [W-1:0]   r2_sq [5];   // lanes 3..7
    logic signed [W-1:0]   r3_sum;
    logic signed [W-1:0]   r3_sq [4];   // lanes 4..7
    logic signed [W-1:0]   r4_sum;
    logic signed [W-1:0]   r4_sq [3];   // lanes 5..7
    logic signed [W-1:0]   r5_sum;
    logic signed [W-1:0]   r5_sq [2];   // lanes 6..7
    logic signed [W-1:0]   r6_sum;
    logic signed [W-1:0]   r6_sq [1];   // lane 7
    logic signed [W-1:0]   r7_sum;

    logic                  accept;
    logic                  last_beat;
    logic                  sum_sel;
    logic                  rs_sel;
    logic                  slow_sel;
    logic [LANES*W-1:0]    sum_out;

    assign in_ready  = busy_q && (cnt_q < n_q);
    assign accept    = in_valid && in_ready;
    assign last_beat = (cnt_q + 16'(LANES)) >= n_q;

    assign sum_sel   = (op_q == OP_SUM);
    assign rs_sel    = (op_q == OP_RSQRT);
    assign slow_sel  = sum_sel || rs_sel;
    assign sum_out   = {{(LANES-1)*W{1'b0}}, r7_sum};

    assign out_valid = slow_sel ? v7 : v4;
    assign out_data  = sum_sel ? sum_out : (rs_sel ? out_rs : out_q);
    assign out_last  = slow_sel ? l7 : l4;
    assign busy      = busy_q;
    assign done      = done_q;

    // ------------------------------------------------------------------
    // Stage 1 combinational: straight off in_data (no extra input register)
    // ------------------------------------------------------------------
    logic signed [W-1:0]   s1_lin     [LANES];
    logic signed [2*W-1:0] s1_prod    [LANES];
    logic [23:0]           s1_e2_base [LANES];
    logic [27:0]           s1_e2_sp   [LANES];
    logic signed [16:0]    s1_e2_n    [LANES];
    logic [31:0]           s1_m2      [LANES];
    logic [5:0]            s1_eu      [LANES];
    logic                  s1_neg     [LANES];
    logic signed [W-1:0]   s1_sum;
    logic signed [W-1:0]   s1_sq  [6];

    function automatic logic [5:0] msb_idx32(input logic [31:0] x);
        // 5-level binary search instead of a 32-iteration priority loop
        logic [5:0]  r;
        logic [31:0] v;
        r = 6'd0;
        v = x;
        if (|v[31:16]) begin r[4] = 1'b1; v = v[31:16]; end
        if (|v[15:8])  begin r[3] = 1'b1; v = v[15:8];  end
        if (|v[7:4])   begin r[2] = 1'b1; v = v[7:4];   end
        if (|v[3:2])   begin r[1] = 1'b1; v = v[3:2];   end
        r[0] = v[1];
        msb_idx32 = r;
    endfunction

    always_comb begin
        for (int k = 0; k < LANES; k++) begin
            s1_lin[k]     = r0_data[k*W +: W];
            s1_prod[k]    = $signed(s1_lin[k]) * $signed(scalar_q);
            s1_e2_base[k] = '0;
            s1_e2_sp[k]   = '0;
            s1_e2_n[k]    = '0;
            s1_m2[k]      = '0;
            s1_eu[k]      = '0;
            s1_neg[k]     = 1'b0;
        end
        s1_sum = '0;
        for (int i = 0; i < 6; i++) s1_sq[i] = '0;

        // OP_SUM stage 1: lanes 0 + 1, queue lanes 2..7 for stages 2..7.
        if (op_q == OP_SUM) begin
            s1_sum = add_sat(s1_lin[0], s1_lin[1]);
            for (int i = 0; i < 6; i++) s1_sq[i] = s1_lin[i + 2];
        end

        // OP_EXP2 partials: LUT over the fractional part + slope*residual
        if (W == 32) begin
            for (int k = 0; k < LANES; k++) begin
                logic signed [31:0] x;
                x = s1_lin[k];
                s1_e2_n[k]    = 17'(x >>> 16);
                s1_e2_base[k] = exp2_base_q22(x[15:10]);
                s1_e2_sp[k]   = exp2_slope_q22(x[15:10]) * x[9:0];
            end
        end

        // OP_RSQRT partials: normalise x to m2 with v in [1,4)
        if (W == 32) begin
            for (int k = 0; k < LANES; k++) begin
                logic [31:0] xu, m2;
                int          e;
                xu = s1_lin[k];
                e  = int'(msb_idx32(xu));
                m2 = (e >= 20) ? (xu >> (e - 20)) : (xu << (20 - e));
                if (e[0]) begin
                    m2       = m2 << 1;
                    s1_eu[k] = 6'(e - 1);
                end else begin
                    s1_eu[k] = 6'(e);
                end
                s1_m2[k]  = m2;
                s1_neg[k] = (s1_lin[k] <= 0);
            end
        end
    end

    // ------------------------------------------------------------------
    // Stage 2 combinational (reads S1 registers)
    //   MUL: product >>> shift (64-bit barrel shifter only)
    //   EXP2: interpolation    RSQRT: M and the 64-entry LUT seed y0
    // ------------------------------------------------------------------
    logic [W-1:0]   c2_res    [LANES];
    logic [24:0]    c2_interp [LANES];
    logic [15:0]    c2_M      [LANES];
    logic [15:0]    c2_y0     [LANES];
    logic [2*W-1:0] c2_sh     [LANES];   // MUL: shifted product, sat at S3

    always_comb begin
        for (int k = 0; k < LANES; k++) begin
            logic [15:0] M, mo;
            M            = r1_rs_m2[k][21:6];
            mo           = M - 16'd16384;
            c2_res[k]    = '0;
            c2_interp[k] = {1'b0, r1_e2_base[k]} + {3'b0, (r1_e2_sp[k] >> 10)};
            c2_M[k]      = M;
            c2_y0[k]     = rsqrt_lut_q14(mo[15:10]);
            c2_sh[k]     = r1_prod[k] >>> shift_q;
        end

        // Elementwise ops live in S2 now (they were the S1 critical path in
        // the integrated build); S1 just registers the input into r1_lin.
        for (int k = 0; k < LANES; k++) begin
            case (op_q)
                OP_ADD:   c2_res[k] = add_sat(r1_lin[k], scalar_q);
                OP_MAX:   c2_res[k] = (r1_lin[k] > scalar_q) ? r1_lin[k] : scalar_q;
                OP_MIN:   c2_res[k] = (r1_lin[k] < scalar_q) ? r1_lin[k] : scalar_q;
                OP_RELU:  c2_res[k] = (r1_lin[k] < 0) ? {W{1'b0}} : r1_lin[k];
                OP_SHIFT: c2_res[k] = r1_lin[k] >>> shift_q;
                default:  c2_res[k] = '0;
            endcase
        end

        // OP_MAXR: first two levels here, final compare in S3
        if (op_q == OP_MAXR) begin
            logic signed [W-1:0] a01, a23, a45, a67, a0123, a4567;
            a01   = (r1_lin[0] > r1_lin[1]) ? r1_lin[0] : r1_lin[1];
            a23   = (r1_lin[2] > r1_lin[3]) ? r1_lin[2] : r1_lin[3];
            a45   = (r1_lin[4] > r1_lin[5]) ? r1_lin[4] : r1_lin[5];
            a67   = (r1_lin[6] > r1_lin[7]) ? r1_lin[6] : r1_lin[7];
            a0123 = (a01 > a23) ? a01 : a23;
            a4567 = (a45 > a67) ? a45 : a67;
            for (int k = 0; k < LANES; k++) c2_res[k] = '0;
            c2_res[0] = a0123;
            c2_res[1] = a4567;
        end
    end

    // ------------------------------------------------------------------
    // Stage 3 combinational (reads S2 registers)
    //   MUL: saturate the already-shifted product
    //   EXP2: n-dependent shift + clip    RSQRT: p1 = M*y0
    // ------------------------------------------------------------------
    logic [W-1:0] c3_res [LANES];
    logic [31:0]  c3_p1  [LANES];

    always_comb begin
        for (int k = 0; k < LANES; k++) begin
            c3_res[k] = r2_res[k];
            c3_p1[k]  = '0;
        end

        if (op_q == OP_MUL) begin
            for (int k = 0; k < LANES; k++)
                c3_res[k] = sat_w(r2_sh[k]);
        end

        if (op_q == OP_MAXR) begin
            for (int k = 0; k < LANES; k++) c3_res[k] = '0;
            c3_res[0] = ($signed(r2_res[0]) > $signed(r2_res[1])) ? r2_res[0] : r2_res[1];
        end

        if (op_q == OP_EXP2) begin
            for (int k = 0; k < LANES; k++) begin
                int sh;
                sh = int'(r2_e2_n[k]) - 6;
                if (sh >= 0)
                    c3_res[k] = (sh > 9) ? 32'hFFFF_FFFF
                                         : 32'({7'b0, r2_interp[k]} << sh);
                else if (sh < -25)
                    c3_res[k] = 32'h0;
                else
                    c3_res[k] = 32'(r2_interp[k]) >> (-sh);
            end
        end

        if (op_q == OP_RSQRT) begin
            for (int k = 0; k < LANES; k++)
                c3_p1[k] = r2_M[k] * r2_y0[k];
        end
    end

    // ------------------------------------------------------------------
    // Stage 4 combinational (reads S3 registers)
    //   RSQRT: p2 = t*y0
    // ------------------------------------------------------------------
    logic [31:0] c4_p2 [LANES];

    always_comb begin
        for (int k = 0; k < LANES; k++) begin
            c4_p2[k] = '0;
            if (op_q == OP_RSQRT)
                c4_p2[k] = 32'(r3_p1[k][29:14]) * r3_y0[k];
        end
    end

    // ------------------------------------------------------------------
    // Stage 5 combinational (reads S4 registers)
    //   RSQRT: u and vv = 1.5 - 0.5*u   (small add only)
    // ------------------------------------------------------------------
    logic signed [16:0] c5_vv [LANES];

    always_comb begin
        for (int k = 0; k < LANES; k++) begin
            logic [15:0] u;
            u         = r4_p2[k][29:14];
            c5_vv[k]  = 17'sd24576 - $signed({1'b0, u[15:1]});
        end
    end

    // ------------------------------------------------------------------
    // Stage 6 combinational (reads S5 registers)
    //   RSQRT: p3 = y0*vv and the Newton result y1 = p3 >>> 14
    // ------------------------------------------------------------------
    logic signed [16:0] c6_y1 [LANES];

    always_comb begin
        for (int k = 0; k < LANES; k++) begin
            logic signed [33:0] p3;
            p3        = $signed({1'b0, r5_y0[k]}) * r5_vv[k];
            c6_y1[k]  = p3 >>> 14;
        end
    end

    // ------------------------------------------------------------------
    // Stage 7 combinational (reads S6 registers -> out_rs)
    //   RSQRT: final exponent shift + saturation
    // ------------------------------------------------------------------
    logic [W-1:0] c7_res [LANES];

    always_comb begin
        for (int k = 0; k < LANES; k++) begin
            int sh;
            sh = 10 - int'(r6_eu[k] >> 1);
            if (r6_neg[k])       c7_res[k] = 32'hFFFF_FFFF;
            else if (r6_y1[k] <= 0) c7_res[k] = 32'h0;
            else if (sh >= 0)    c7_res[k] = 32'($unsigned(r6_y1[k])) << sh;
            else                 c7_res[k] = 32'($unsigned(r6_y1[k])) >> (-sh);
        end
    end

    // ------------------------------------------------------------------
    // Stage 4 output for the short ops (ADD/MUL/MAX/MIN/RELU/SHIFT/MAXR/EXP2)
    // ------------------------------------------------------------------
    logic [W-1:0] c4_res [LANES];

    always_comb begin
        for (int k = 0; k < LANES; k++) c4_res[k] = r3_res[k];
    end

    // ------------------------------------------------------------------
    // Sequential: parameters, beat counter, pipeline, done
    // ------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            op_q     <= 4'd0;
            shift_q  <= 5'd0;
            scalar_q <= '0;
            n_q      <= 16'd0;
            cnt_q    <= 16'd0;
            busy_q   <= 1'b0;
            done_q   <= 1'b0;
            v1 <= 1'b0; l1 <= 1'b0;
            v2 <= 1'b0; l2 <= 1'b0;
            v3 <= 1'b0; l3 <= 1'b0;
            v4 <= 1'b0; l4 <= 1'b0;
            v5 <= 1'b0; l5 <= 1'b0;
            v6 <= 1'b0; l6 <= 1'b0;
            v7 <= 1'b0; l7 <= 1'b0;
            r0_v <= 1'b0; r0_l <= 1'b0;
            r0_data <= '0;
            out_q  <= '0;
            out_rs <= '0;
            r1_sum <= '0;
            r2_sum <= '0;
            r3_sum <= '0;
            r4_sum <= '0;
            r5_sum <= '0;
            r6_sum <= '0;
            r7_sum <= '0;
            for (int i = 0; i < 6; i++) r1_sq[i] <= '0;
            for (int i = 0; i < 5; i++) r2_sq[i] <= '0;
            for (int i = 0; i < 4; i++) r3_sq[i] <= '0;
            for (int i = 0; i < 3; i++) r4_sq[i] <= '0;
            for (int i = 0; i < 2; i++) r5_sq[i] <= '0;
            r6_sq[0] <= '0;
            for (int k = 0; k < LANES; k++) begin
                r1_prod[k]    <= '0;
                r1_lin[k]     <= '0;
                r1_e2_base[k] <= '0;
                r1_e2_sp[k]   <= '0;
                r1_e2_n[k]    <= '0;
                r1_rs_m2[k]   <= '0;
                r1_rs_eu[k]   <= '0;
                r1_rs_neg[k]  <= 1'b0;
                r2_res[k]     <= '0;
                r2_interp[k]  <= '0;
                r2_e2_n[k]    <= '0;
                r2_sh[k]      <= '0;
                r2_M[k]       <= '0;
                r2_y0[k]      <= '0;
                r2_eu[k]      <= '0;
                r2_neg[k]     <= 1'b0;
                r3_res[k]     <= '0;
                r3_p1[k]      <= '0;
                r3_y0[k]      <= '0;
                r3_eu[k]      <= '0;
                r3_neg[k]     <= 1'b0;
                r4_p2[k]      <= '0;
                r4_y0[k]      <= '0;
                r4_eu[k]      <= '0;
                r4_neg[k]     <= 1'b0;
                r5_vv[k]      <= '0;
                r5_y0[k]      <= '0;
                r5_eu[k]      <= '0;
                r5_neg[k]     <= 1'b0;
                r6_y1[k]      <= '0;
                r6_eu[k]      <= '0;
                r6_neg[k]     <= 1'b0;
            end
        end else if (ce) begin
            // S0: register the accepted beat (one clean FF boundary)
            r0_v <= accept;
            r0_l <= accept && last_beat;
            if (accept) r0_data <= in_data;

            // S1: sample the S0 register
            v1 <= r0_v;
            l1 <= r0_l;
            for (int k = 0; k < LANES; k++) begin
                r1_prod[k]    <= s1_prod[k];
                r1_lin[k]     <= s1_lin[k];
                r1_e2_base[k] <= s1_e2_base[k];
                r1_e2_sp[k]   <= s1_e2_sp[k];
                r1_e2_n[k]    <= s1_e2_n[k];
                r1_rs_m2[k]   <= s1_m2[k];
                r1_rs_eu[k]   <= s1_eu[k];
                r1_rs_neg[k]  <= s1_neg[k];
            end
            r1_sum <= s1_sum;
            for (int i = 0; i < 6; i++) r1_sq[i] <= s1_sq[i];

            // S2
            for (int k = 0; k < LANES; k++) begin
                r2_res[k]    <= c2_res[k];
                r2_sh[k]     <= c2_sh[k];
                r2_interp[k] <= c2_interp[k];
                r2_e2_n[k]   <= r1_e2_n[k];
                r2_M[k]      <= c2_M[k];
                r2_y0[k]     <= c2_y0[k];
                r2_eu[k]     <= r1_rs_eu[k];
                r2_neg[k]    <= r1_rs_neg[k];
            end
            r2_sum <= add_sat(r1_sum, r1_sq[0]);
            for (int i = 0; i < 5; i++) r2_sq[i] <= r1_sq[i + 1];

            // S3
            for (int k = 0; k < LANES; k++) begin
                r3_res[k]  <= c3_res[k];
                r3_p1[k]   <= c3_p1[k];
                r3_y0[k]   <= r2_y0[k];
                r3_eu[k]   <= r2_eu[k];
                r3_neg[k]  <= r2_neg[k];
            end
            r3_sum <= add_sat(r2_sum, r2_sq[0]);
            for (int i = 0; i < 4; i++) r3_sq[i] <= r2_sq[i + 1];

            // S4
            for (int k = 0; k < LANES; k++) begin
                r4_p2[k]   <= c4_p2[k];
                r4_y0[k]   <= r3_y0[k];
                r4_eu[k]   <= r3_eu[k];
                r4_neg[k]  <= r3_neg[k];
                out_q[k*W +: W] <= c4_res[k];
            end
            r4_sum <= add_sat(r3_sum, r3_sq[0]);
            for (int i = 0; i < 3; i++) r4_sq[i] <= r3_sq[i + 1];

            // S5
            for (int k = 0; k < LANES; k++) begin
                r5_vv[k]   <= c5_vv[k];
                r5_y0[k]   <= r4_y0[k];
                r5_eu[k]   <= r4_eu[k];
                r5_neg[k]  <= r4_neg[k];
            end
            r5_sum <= add_sat(r4_sum, r4_sq[0]);
            for (int i = 0; i < 2; i++) r5_sq[i] <= r4_sq[i + 1];

            // S6
            for (int k = 0; k < LANES; k++) begin
                r6_y1[k]   <= c6_y1[k];
                r6_eu[k]   <= r5_eu[k];
                r6_neg[k]  <= r5_neg[k];
            end
            r6_sum <= add_sat(r5_sum, r5_sq[0]);
            r6_sq[0] <= r5_sq[1];

            // S7
            for (int k = 0; k < LANES; k++)
                out_rs[k*W +: W] <= c7_res[k];
            r7_sum <= add_sat(r6_sum, r6_sq[0]);

            v2 <= v1; l2 <= l1;
            v3 <= v2; l3 <= l2;
            v4 <= v3; l4 <= l3;
            v5 <= v4; l5 <= l4;
            v6 <= v5; l6 <= l5;
            v7 <= v6; l7 <= l6;

            if (accept) cnt_q <= cnt_q + 16'(LANES);

            // final output beat seen -> done pulses, busy falls next cycle
            if (out_valid && out_last) begin
                done_q <= 1'b1;
                busy_q <= 1'b0;
            end else begin
                done_q <= 1'b0;
            end

            if (start && !busy_q) begin
                op_q     <= op;
                shift_q  <= shift;
                scalar_q <= scalar;
                n_q      <= n_elems;
                cnt_q    <= 16'd0;
                busy_q   <= 1'b1;
            end
        end
    end

endmodule
