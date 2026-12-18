// ============================================================================
// vunit_regs.sv -- AXI-Lite register bank + V4.1 vector unit
//
// The unit is single-beat from the host's point of view: write 8 int32 lanes,
// pulse V_CTRL.start, poll V_STATUS.done, read 8 int32 lanes. For longer
// vectors the PS/Baremetal loops over 8-element groups. This keeps the
// integration small; the unit itself is fully stream-capable.
//
// Address map (relative to the NPU 4 KB window; top decodes 0x070..0x0C7):
//   0x070 V_OP      [3:0]
//   0x074 V_SHIFT   [4:0]
//   0x078 V_SCALAR  [31:0]
//   0x07C V_N       [15:0] (must be 8 for this wrapper)
//   0x080 V_CTRL    [0] start
//   0x084..0x0A0 V_IN0..7
//   0x0A4..0x0C0 V_OUT0..7 (RO)
//   0x0C4 V_STATUS  [0] busy, [1] done (sticky until next start)
// ============================================================================
`timescale 1ns/1ps

module vunit_regs #(
    parameter int LANES = 8,
    parameter int W     = 32
) (
    input  logic         clk,
    input  logic         rst_n,
    // register write strobe from the AXI-Lite block
    input  logic         wr_en,
    input  logic [11:0]  wr_addr,
    input  logic [31:0]  wr_data,
    // read mux (combinational)
    input  logic [11:0]  rd_addr,
    output logic [31:0]  rd_data,
    output logic         busy,
    output logic         done,
    // sideband for the C-window read-time post processor (V4.2 inline VU):
    // V_OP[4] enables it; V_OP[3:0]/V_SHIFT/V_SCALAR are shared with the unit.
    output logic [3:0]   o_op,
    output logic [4:0]   o_shift,
    output logic [31:0]  o_scalar,
    output logic         o_post_en
);

    localparam logic [11:0] V_OP     = 12'h070;
    localparam logic [11:0] V_SHIFT  = 12'h074;
    localparam logic [11:0] V_SCALAR = 12'h078;
    localparam logic [11:0] V_N      = 12'h07C;
    localparam logic [11:0] V_CTRL   = 12'h080;
    localparam logic [11:0] V_IN0    = 12'h084;
    localparam logic [11:0] V_OUT0   = 12'h0A4;
    localparam logic [11:0] V_STATUS = 12'h0C4;

    logic [3:0]  r_op;
    logic        r_post_en;
    logic [4:0]  r_shift;
    logic [31:0] r_scalar;

    assign o_op      = r_op;
    assign o_shift   = r_shift;
    assign o_scalar  = r_scalar;
    assign o_post_en = r_post_en;
    logic [15:0] r_n;
    logic [31:0] r_in [0:LANES-1];
    logic [31:0] r_out[0:LANES-1];
    logic        r_start, r_in_valid, r_done;
    logic [4:0]  r_in_hold;

    // The vunit is a true 4-stage pipeline at the full 200 MHz now: no clock
    // enable, no multicycle path, and no CDC anywhere in this wrapper.

    wire [LANES*W-1:0] v_in_data;
    wire [LANES*W-1:0] v_out_data;
    wire               v_out_valid, v_out_last;
    wire               v_busy, v_done;

    genvar i;
    generate
        for (i = 0; i < LANES; i++) begin : g_pack
            assign v_in_data[W*i +: W] = r_in[i];
        end
    endgenerate

    vunit #(.LANES(LANES), .W(W)) u_vunit (
        .clk      (clk),
        .rst_n    (rst_n),
        .ce       (1'b1),
        .start    (r_start),
        .op       (r_op),
        .shift    (r_shift),
        .scalar   ($signed(r_scalar)),
        .n_elems  (r_n),
        .in_valid (r_in_valid),
        .in_data  (v_in_data),
        .in_ready (),
        .out_valid(v_out_valid),
        .out_data (v_out_data),
        .out_last (v_out_last),
        .busy     (v_busy),
        .done     (v_done)
    );

    assign busy = v_busy;
    assign done = r_done;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            r_op      <= '0;
            r_post_en <= 1'b0;
            r_shift   <= '0;
            r_scalar  <= '0;
            r_n       <= 16'd8;
            r_start   <= 1'b0;
            r_in_valid<= 1'b0;
            r_in_hold <= 5'd0;
            r_done    <= 1'b0;
            for (int k = 0; k < LANES; k++) begin
                r_in[k]  <= '0;
                r_out[k] <= '0;
            end
        end else begin
            // start is a level until the unit goes busy (survives ce gaps)
            if (v_busy) r_start <= 1'b0;

            // one-beat in_valid: hold long enough to cross two ce cycles
            if (r_in_hold != 5'd0) begin
                r_in_hold <= r_in_hold - 1'b1;
                if (r_in_hold == 5'd1) r_in_valid <= 1'b0;
            end

            if (v_done) r_done <= 1'b1;

            if (v_out_valid) begin
                for (int k = 0; k < LANES; k++)
                    r_out[k] <= v_out_data[W*k +: W];
            end

            if (wr_en) begin
                unique case (wr_addr)
                    V_OP:     begin r_op <= wr_data[3:0]; r_post_en <= wr_data[4]; end
                    V_SHIFT:  r_shift  <= wr_data[4:0];
                    V_SCALAR: r_scalar <= wr_data;
                    V_N:      r_n      <= wr_data[15:0];
                    V_CTRL: begin
                        if (wr_data[0]) begin
                            r_start    <= 1'b1;
                            r_in_valid <= 1'b1;
                            r_in_hold  <= 5'd8;   // vunit needs 1 beat + done; 8 cycles is plenty now that ce is gone
                            r_done     <= 1'b0;
                        end
                    end
                    default: begin
                        if ((wr_addr >= V_IN0) && (wr_addr <= V_IN0 + 12'h1C)) begin
                            r_in[(wr_addr - V_IN0) >> 2] <= wr_data;
                        end
                    end
                endcase
            end
        end
    end

    logic [31:0] rd_mux;
    always_comb begin
        rd_mux = 32'hDEAD_BEEF;
        unique case (rd_addr)
            V_OP:     rd_mux = {28'b0, r_op};
            V_SHIFT:  rd_mux = {27'b0, r_shift};
            V_SCALAR: rd_mux = r_scalar;
            V_N:      rd_mux = {16'b0, r_n};
            V_CTRL:   rd_mux = {31'b0, r_start};
            V_STATUS: rd_mux = {30'b0, r_done, v_busy};
            default: begin
                if ((rd_addr >= V_IN0) && (rd_addr <= V_IN0 + 12'h1C))
                    rd_mux = r_in[(rd_addr - V_IN0) >> 2];
                else if ((rd_addr >= V_OUT0) && (rd_addr <= V_OUT0 + 12'h1C))
                    rd_mux = r_out[(rd_addr - V_OUT0) >> 2];
            end
        endcase
    end

    // one register stage: the top's read FSM has R_MAP/R_RD/R_RV before it
    // samples rd_data, so the extra cycle is free and it takes the big read
    // mux out of the AXI-Lite critical path.
    always_ff @(posedge clk) rd_data <= rd_mux;

endmodule
