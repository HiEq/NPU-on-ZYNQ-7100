// ============================================================================
// cpost.sv -- C 输出后处理（V4.1）：ReLU + 算术右移（量化）+ int8 饱和
//
//   d32 = (relu && din < 0) ? 0 : din
//   d32 = d32 >>> shift
//   d8  = saturate_int8(d32)
//
// shift=0 / relu=0 时 d32 == din（可做旁路）。
// ============================================================================
`timescale 1ns/1ps

module cpost #(
    parameter int W = 32
) (
    input  logic signed [W-1:0] din,
    input  logic                relu,
    input  logic [4:0]          shift,
    output logic signed [W-1:0] d32,
    output logic signed [7:0]   d8
);

    logic signed [W-1:0] s;
    always_comb begin
        s  = (relu && (din < 0)) ? '0 : din;
        s  = s >>> shift;
        d32 = s;
        if (s > 127)
            d8 = 8'sd127;
        else if (s < -128)
            d8 = -8'sd128;
        else
            d8 = s[7:0];
    end

endmodule
