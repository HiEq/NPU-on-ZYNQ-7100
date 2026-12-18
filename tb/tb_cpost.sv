`timescale 1ns/1ps
// Self-checking tb: cpost (ReLU + arithmetic shift + int8 saturation)
module tb_cpost;
    logic signed [31:0] din;
    logic               relu;
    logic [4:0]         shift;
    logic signed [31:0] d32;
    logic signed [7:0]  d8;

    cpost dut (.din(din), .relu(relu), .shift(shift), .d32(d32), .d8(d8));

    int errors = 0;

    task automatic chk(input signed [31:0] v, input r, input [4:0] sh,
                       input signed [31:0] e32, input signed [7:0] e8);
        din = v; relu = r; shift = sh; #1;
        if (d32 !== e32 || d8 !== e8) begin
            $display("FAIL din=%0d relu=%0d sh=%0d d32=%0d(exp %0d) d8=%0d(exp %0d)",
                     v, r, sh, d32, e32, d8, e8);
            errors++;
        end
    endtask

    initial begin
        chk( 100, 1'b0, 0,  100,  8'sd100);
        chk(-100, 1'b1, 0,    0,  8'sd0);
        chk(-100, 1'b0, 0, -100, -8'sd100);
        chk(1000, 1'b0, 3,  125,  8'sd125);
        chk(2000, 1'b0, 4,  125,  8'sd125);
        chk(-1000,1'b1, 2,    0,  8'sd0);
        chk( 300, 1'b0, 0,  300,  8'sd127);
        chk(-300, 1'b0, 0, -300, -8'sd128);
        chk( 255, 1'b0, 0,  255,  8'sd127);
        chk(-256, 1'b0, 1, -128, -8'sd128);
        if (errors == 0) $display("TB_CPOST PASS");
        else             $display("TB_CPOST FAIL errors=%0d", errors);
        $finish;
    end
endmodule
