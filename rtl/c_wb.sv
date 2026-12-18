// ============================================================================
// c_wb.sv -- V4.2 C writeback: 256-bit stream -> AXI4 write master (to MIG)
//
// Self-contained and NOT wired into npu_axi_top yet (kept out so the working
// DMA array cannot break).  Feed it 8 int32 per beat (256 bit) from the C
// stream and it writes cfg_base + beats*32 bytes to PL DDR3 in INCR bursts.
//
//   cfg_start pulse (with cfg_base / cfg_beats latched)
//   s_data/s_valid/s_ready/s_last : one 256-bit beat per C beat
//   m_axi_* : AXI4 write master (same 256-bit DWidth as npu_dma's master port)
//   done / err : one-cycle after the last B response / on bresp != OKAY
//
// Burst = up to 16 beats (512 B), AWLEN = beats-1, WSTRB = all ones.
// The top-level hookup is: cbuf read (host C order) -> s_* of this module,
// and its master shares the MIG through axi_ic_dma (S02) or a smartconnect.
// ============================================================================
`timescale 1ns/1ps
module c_wb (
    input  logic         clk,
    input  logic         rst_n,

    input  logic         cfg_start,
    input  logic [31:0]  cfg_base,
    input  logic [31:0]  cfg_beats,
    output logic         busy,
    output logic         done,
    output logic         err,

    input  logic         s_valid,
    output logic         s_ready,
    input  logic [255:0] s_data,
    input  logic         s_last,

    output logic [31:0]  m_axi_awaddr,
    output logic [7:0]   m_axi_awlen,
    output logic [2:0]   m_axi_awsize,
    output logic [1:0]   m_axi_awburst,
    output logic         m_axi_awvalid,
    input  logic         m_axi_awready,

    output logic [255:0] m_axi_wdata,
    output logic [31:0]  m_axi_wstrb,
    output logic         m_axi_wlast,
    output logic         m_axi_wvalid,
    input  logic         m_axi_wready,

    input  logic [1:0]   m_axi_bresp,
    input  logic         m_axi_bvalid,
    output logic         m_axi_bready
);

    typedef enum logic [1:0] {S_IDLE, S_AW, S_W, S_B} st_t;
    st_t st;

    logic [31:0] base_q, beats_left, addr_q;
    logic [4:0]  burst_q, sent_q;
    logic        busy_r, done_r, err_r;

    assign busy = busy_r;
    assign done = done_r;
    assign err  = err_r;

    assign m_axi_awsize  = 3'd5;          // 32 bytes / beat
    assign m_axi_awburst = 2'd1;          // INCR
    assign m_axi_wstrb   = 32'hFFFF_FFFF;

    assign m_axi_awvalid = (st == S_AW);
    assign m_axi_awaddr  = addr_q;
    assign m_axi_awlen   = {3'b0, burst_q} - 8'd1;

    assign s_ready       = (st == S_W);
    assign m_axi_wvalid  = (st == S_W) && s_valid;
    assign m_axi_wdata   = s_data;
    assign m_axi_wlast   = (st == S_W) && (sent_q == burst_q - 5'd1);
    assign m_axi_bready  = (st == S_B);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            st <= S_IDLE;
            base_q <= '0; beats_left <= '0; addr_q <= '0;
            burst_q <= '0; sent_q <= '0;
            busy_r <= 1'b0; done_r <= 1'b0; err_r <= 1'b0;
        end else begin
            done_r <= 1'b0;
            case (st)
                S_IDLE: begin
                    err_r <= 1'b0;
                    if (cfg_start && cfg_beats != 0) begin
                        base_q     <= cfg_base;
                        addr_q     <= cfg_base;
                        beats_left <= cfg_beats;
                        busy_r     <= 1'b1;
                        st         <= S_AW;
                    end
                end
                S_AW: begin
                    // burst = min(16, beats_left)
                    if (m_axi_awvalid && m_axi_awready) begin
                        burst_q <= (beats_left > 32'd16) ? 5'd16 : beats_left[4:0];
                        sent_q  <= '0;
                        st      <= S_W;
                    end
                end
                S_W: begin
                    if (m_axi_wvalid && m_axi_wready) begin
                        if (m_axi_wlast) begin
                            addr_q     <= addr_q + {burst_q, 5'b0};
                            beats_left <= beats_left - {27'b0, burst_q};
                            st         <= S_B;
                        end else begin
                            sent_q <= sent_q + 1'b1;
                        end
                    end
                    if (s_last && !(m_axi_wvalid && m_axi_wready)) begin
                        // stream ended early: stop cleanly with error
                        err_r <= 1'b1;
                    end
                end
                S_B: begin
                    if (m_axi_bvalid && m_axi_bready) begin
                        if (m_axi_bresp != 2'b00) err_r <= 1'b1;
                        if (beats_left == 0) begin
                            busy_r <= 1'b0;
                            done_r <= 1'b1;
                            st     <= S_IDLE;
                        end else begin
                            st <= S_AW;
                        end
                    end
                end
                default: st <= S_IDLE;
            endcase
        end
    end

endmodule
