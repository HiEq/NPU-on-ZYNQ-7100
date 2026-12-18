`timescale 1ns/1ps
// Directed tb for the AXI-Lite wrapper around vunit: one 8-lane ADD beat.
module tb_vunit_regs;
    localparam int LANES = 8;

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic        wr_en;
    logic [11:0] wr_addr, rd_addr;
    logic [31:0] wr_data, rd_data;
    logic        busy, done;
    int          errors = 0;

    vunit_regs #(.LANES(LANES), .W(32)) dut (
        .clk(clk), .rst_n(rst_n),
        .wr_en(wr_en), .wr_addr(wr_addr), .wr_data(wr_data),
        .rd_addr(rd_addr), .rd_data(rd_data),
        .busy(busy), .done(done)
    );

    task automatic wr(input [11:0] a, input [31:0] d);
        @(negedge clk);
        wr_en = 1; wr_addr = a; wr_data = d;
        @(negedge clk);
        wr_en = 0;
    endtask

    task automatic read32(input [11:0] a, output [31:0] d);
        rd_addr = a;
        @(posedge clk);
        #1;
        d = rd_data;
    endtask

    initial begin
        logic [31:0] st, got;
        wr_en = 0; wr_addr = 0; wr_data = 0; rd_addr = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        // op=ADD(0), scalar=100, n=8
        wr(12'h070, 32'd0);
        wr(12'h078, 32'd100);
        wr(12'h07C, 32'd8);
        for (int i = 0; i < LANES; i++)
            wr(12'h084 + 4*i, 32'(i * 7 - 20));

        wr(12'h080, 32'd1);            // start

        st = 0;
        for (int t = 0; t < 200; t++) begin
            @(negedge clk);
            read32(12'h0C4, st);
            if (st & 32'h2) break;
        end
        if (!(st & 32'h2)) begin
            $display("TIMEOUT done=%0d busy=%0d", done, busy); errors++;
        end

        for (int i = 0; i < LANES; i++) begin
            automatic int exp = i * 7 - 20 + 100;
            read32(12'h0A4 + 4*i, got);
            if (int'(got) != exp) begin
                $display("OUT%0d MISMATCH got=%0d exp=%0d", i, int'(got), exp);
                errors++;
            end
        end

        // Negative control: a deliberately wrong value must not compare equal.
        read32(12'h0A4, got);
        if (int'(got) == 999999) begin
            $display("NEG not detected"); errors++;
        end else begin
            $display("TB_VUNIT_REGS NEG OK");
        end

        if (errors == 0) $display("TB_VUNIT_REGS PASS");
        else             $display("TB_VUNIT_REGS FAIL errors=%0d", errors);
        $finish;
    end
endmodule
