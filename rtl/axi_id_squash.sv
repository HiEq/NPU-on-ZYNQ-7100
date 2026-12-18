// ============================================================================
// axi_id_squash.sv -- AXI4 ID narrowing bridge (12-bit ID -> 2-bit ID)
//
// Sits between the PS7 GP1 path (AXI3 32-bit, 12-bit ID after the protocol
// converter) and the 32->256 dwidth converter that feeds axi_ic_dma S02.
// The AXI Interconnect widens its MI ID width to max(SI IDs)+clog2(NUM_SI);
// with 3 masters the MIG (fixed 4-bit ID) only fits if every SI uses <= 2 ID
// bits.  The PS uses only a handful of IDs, so this bridge allows ONE
// outstanding read and ONE outstanding write, maps both onto ID 0, and
// restores the original 12-bit ID on the response.
// ============================================================================
`timescale 1ns/1ps
module axi_id_squash (
    input  logic        aclk,
    input  logic        aresetn,

    // slave side: AXI4, 32-bit data, 12-bit ID (from axi_protocol_converter)
    input  logic [11:0] s_axi_awid,
    input  logic [31:0] s_axi_awaddr,
    input  logic [7:0]  s_axi_awlen,
    input  logic [2:0]  s_axi_awsize,
    input  logic [1:0]  s_axi_awburst,
    input  logic        s_axi_awlock,
    input  logic [3:0]  s_axi_awcache,
    input  logic [2:0]  s_axi_awprot,
    input  logic [3:0]  s_axi_awqos,
    input  logic [3:0]  s_axi_awregion,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    input  logic        s_axi_wlast,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,
    output logic [11:0] s_axi_bid,
    output logic [1:0]  s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,
    input  logic [11:0] s_axi_arid,
    input  logic [31:0] s_axi_araddr,
    input  logic [7:0]  s_axi_arlen,
    input  logic [2:0]  s_axi_arsize,
    input  logic [1:0]  s_axi_arburst,
    input  logic        s_axi_arlock,
    input  logic [3:0]  s_axi_arcache,
    input  logic [2:0]  s_axi_arprot,
    input  logic [3:0]  s_axi_arqos,
    input  logic [3:0]  s_axi_arregion,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,
    output logic [11:0] s_axi_rid,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    output logic        s_axi_rlast,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,

    // master side: AXI4, 32-bit data, 2-bit ID (to dwidth converter)
    output logic [1:0]  m_axi_awid,
    output logic [31:0] m_axi_awaddr,
    output logic [7:0]  m_axi_awlen,
    output logic [2:0]  m_axi_awsize,
    output logic [1:0]  m_axi_awburst,
    output logic        m_axi_awlock,
    output logic [3:0]  m_axi_awcache,
    output logic [2:0]  m_axi_awprot,
    output logic [3:0]  m_axi_awqos,
    output logic [3:0]  m_axi_awregion,
    output logic        m_axi_awvalid,
    input  logic        m_axi_awready,
    output logic [31:0] m_axi_wdata,
    output logic [3:0]  m_axi_wstrb,
    output logic        m_axi_wlast,
    output logic        m_axi_wvalid,
    input  logic        m_axi_wready,
    input  logic [1:0]  m_axi_bid,
    input  logic [1:0]  m_axi_bresp,
    input  logic        m_axi_bvalid,
    output logic        m_axi_bready,
    output logic [1:0]  m_axi_arid,
    output logic [31:0] m_axi_araddr,
    output logic [7:0]  m_axi_arlen,
    output logic [2:0]  m_axi_arsize,
    output logic [1:0]  m_axi_arburst,
    output logic        m_axi_arlock,
    output logic [3:0]  m_axi_arcache,
    output logic [2:0]  m_axi_arprot,
    output logic [3:0]  m_axi_arqos,
    output logic [3:0]  m_axi_arregion,
    output logic        m_axi_arvalid,
    input  logic        m_axi_arready,
    input  logic [1:0]  m_axi_rid,
    input  logic [31:0] m_axi_rdata,
    input  logic [1:0]  m_axi_rresp,
    input  logic        m_axi_rlast,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready
);

    logic        wr_busy, wr_got_aw;
    logic [11:0] wr_id_q;
    logic        rd_busy;
    logic [11:0] rd_id_q;

    // ---------------- write --------------------------------------------
    assign m_axi_awid    = 2'b00;
    assign m_axi_awaddr  = s_axi_awaddr;
    assign m_axi_awlen   = s_axi_awlen;
    assign m_axi_awsize  = s_axi_awsize;
    assign m_axi_awburst = s_axi_awburst;
    assign m_axi_awlock  = s_axi_awlock;
    assign m_axi_awcache = s_axi_awcache;
    assign m_axi_awprot  = s_axi_awprot;
    assign m_axi_awqos   = s_axi_awqos;
    assign m_axi_awregion= s_axi_awregion;
    assign m_axi_awvalid = s_axi_awvalid && !wr_busy && !wr_got_aw;
    assign s_axi_awready = m_axi_awready && !wr_busy && !wr_got_aw;

    assign m_axi_wdata   = s_axi_wdata;
    assign m_axi_wstrb   = s_axi_wstrb;
    assign m_axi_wlast   = s_axi_wlast;
    assign m_axi_wvalid  = s_axi_wvalid && (wr_got_aw || wr_busy);
    assign s_axi_wready  = m_axi_wready && (wr_got_aw || wr_busy);

    assign s_axi_bid     = wr_id_q;
    assign s_axi_bresp   = m_axi_bresp;
    assign s_axi_bvalid  = m_axi_bvalid && wr_busy;
    assign m_axi_bready  = s_axi_bready && wr_busy;

    // ---------------- read ---------------------------------------------
    assign m_axi_arid    = 2'b00;
    assign m_axi_araddr  = s_axi_araddr;
    assign m_axi_arlen   = s_axi_arlen;
    assign m_axi_arsize  = s_axi_arsize;
    assign m_axi_arburst = s_axi_arburst;
    assign m_axi_arlock  = s_axi_arlock;
    assign m_axi_arcache = s_axi_arcache;
    assign m_axi_arprot  = s_axi_arprot;
    assign m_axi_arqos   = s_axi_arqos;
    assign m_axi_arregion= s_axi_arregion;
    assign m_axi_arvalid = s_axi_arvalid && !rd_busy;
    assign s_axi_arready = m_axi_arready && !rd_busy;

    assign s_axi_rid     = rd_id_q;
    assign s_axi_rdata   = m_axi_rdata;
    assign s_axi_rresp   = m_axi_rresp;
    assign s_axi_rlast   = m_axi_rlast;
    assign s_axi_rvalid  = m_axi_rvalid && rd_busy;
    assign m_axi_rready  = s_axi_rready && rd_busy;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            wr_busy   <= 1'b0;
            wr_got_aw <= 1'b0;
            wr_id_q   <= '0;
            rd_busy   <= 1'b0;
            rd_id_q   <= '0;
        end else begin
            if (m_axi_awvalid && m_axi_awready) begin
                wr_id_q   <= s_axi_awid;
                wr_busy   <= 1'b1;
                wr_got_aw <= 1'b1;
            end
            if (s_axi_bvalid && s_axi_bready) begin
                wr_busy   <= 1'b0;
                wr_got_aw <= 1'b0;
            end
            if (m_axi_arvalid && m_axi_arready) begin
                rd_id_q <= s_axi_arid;
                rd_busy <= 1'b1;
            end
            if (m_axi_rvalid && m_axi_rready && m_axi_rlast)
                rd_busy <= 1'b0;
            // unused sideband inputs
        end
    end

    logic unused;
    assign unused = &{1'b0, m_axi_bid, m_axi_rid};

endmodule
