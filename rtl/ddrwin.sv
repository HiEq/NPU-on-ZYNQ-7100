// ============================================================================
// ddrwin.sv -- PS -> PL DDR3 register window (V4.2)
//
// AXI-Lite slave (4 KB page, PS GP1 -> axi_interconnect -> here) that turns
// single register accesses into single-beat AXI4 transactions on the PL DDR3
// (m_axi -> axi_ic_dma S02 -> MIG).  Data is 32 bit, the address auto
// increments by 4 on every WIN_DATA access, so PS software can stream:
//
//   0x00 WIN_CTRL  [0] clear error (W);  [1:0] err/busy (R)
//   0x04 WIN_ADDR  [31:0] DDR byte address (0-based PL DDR3), RW
//   0x08 WIN_DATA  write: one AXI write at WIN_ADDR, then WIN_ADDR += 4 (R)
//                  read : one AXI read  at WIN_ADDR, returns data, WIN_ADDR += 4
//
// One outstanding read and one outstanding write, no burst: simple and slow
// (~10-40 MB/s) but two orders of magnitude faster than peek/poke and zero
// risk to the MIG timing.  AXI master ID is constant 0 (2-bit port so the
// interconnect's MI ID width stays 4: max(2,2,1)+clog2(3)=4).
// ============================================================================
`timescale 1ns/1ps
module ddrwin (
    input  logic        aclk,
    input  logic        aresetn,

    input  logic [11:0] s_axi_awaddr,
    input  logic [2:0]  s_axi_awprot,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,
    output logic [1:0]  s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,
    input  logic [11:0] s_axi_araddr,
    input  logic [2:0]  s_axi_arprot,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,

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

    logic [31:0] win_addr;
    logic        win_err;

    // AXI4 constant sidebands
    assign m_axi_awid     = 2'b00;
    assign m_axi_awlen    = 8'd0;
    assign m_axi_awsize   = 3'd2;
    assign m_axi_awburst  = 2'b01;
    assign m_axi_awlock   = 1'b0;
    assign m_axi_awcache  = 4'b0;
    assign m_axi_awprot   = 3'b0;
    assign m_axi_awqos    = 4'b0;
    assign m_axi_awregion = 4'b0;
    assign m_axi_wlast    = 1'b1;

    assign m_axi_arid     = 2'b00;
    assign m_axi_arlen    = 8'd0;
    assign m_axi_arsize   = 3'd2;
    assign m_axi_arburst  = 2'b01;
    assign m_axi_arlock   = 1'b0;
    assign m_axi_arcache  = 4'b0;
    assign m_axi_arprot   = 3'b0;
    assign m_axi_arqos    = 4'b0;
    assign m_axi_arregion = 4'b0;

    // ---------------- write path ---------------------------------------
    typedef enum logic [2:0] {W_IDLE, W_GOT, W_AW, W_W, W_B, W_RESP} wst_t;
    wst_t wst;
    logic        aw_got, w_got;
    logic [11:0] waddr_q;
    logic [31:0] wdata_q;
    logic [3:0]  wstrb_q;

    assign s_axi_awready = (wst == W_IDLE) && !aw_got;
    assign s_axi_wready  = (wst == W_IDLE) && !w_got;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_bvalid  = (wst == W_RESP);
    assign m_axi_awaddr  = win_addr;
    assign m_axi_awvalid = (wst == W_AW);
    assign m_axi_wdata   = wdata_q;
    assign m_axi_wstrb   = wstrb_q;
    assign m_axi_wvalid  = (wst == W_W);
    assign m_axi_bready  = (wst == W_B);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            wst <= W_IDLE; aw_got <= 1'b0; w_got <= 1'b0;
            waddr_q <= '0; wdata_q <= '0; wstrb_q <= '0;
        end else begin
            case (wst)
                W_IDLE: begin
                    if (s_axi_awvalid && s_axi_awready) begin
                        aw_got  <= 1'b1;
                        waddr_q <= s_axi_awaddr;
                    end
                    if (s_axi_wvalid && s_axi_wready) begin
                        w_got   <= 1'b1;
                        wdata_q <= s_axi_wdata;
                        wstrb_q <= s_axi_wstrb;
                    end
                    if ((aw_got || (s_axi_awvalid && s_axi_awready)) &&
                        (w_got  || (s_axi_wvalid  && s_axi_wready))) begin
                        wst <= W_GOT;
                    end
                end
                W_GOT: begin
                    aw_got <= 1'b0;
                    w_got  <= 1'b0;
                    if (waddr_q[7:0] == 8'h08) begin
                        wst <= W_AW;            // WIN_DATA -> AXI write
                    end else begin
                        wst <= W_RESP;
                    end
                end
                W_AW: if (m_axi_awvalid && m_axi_awready) wst <= W_W;
                W_W:  if (m_axi_wvalid  && m_axi_wready)  wst <= W_B;
                W_B:  if (m_axi_bvalid  && m_axi_bready) wst <= W_RESP;
                W_RESP: if (s_axi_bready) wst <= W_IDLE;
                default: wst <= W_IDLE;
            endcase
        end
    end

    // ---------------- read path ----------------------------------------
    typedef enum logic [2:0] {R_IDLE, R_AR, R_R, R_RESP} rst_t;
    rst_t rst;
    logic [31:0] rdata_q;

    assign s_axi_arready = (rst == R_IDLE);
    assign s_axi_rvalid  = (rst == R_RESP);
    assign s_axi_rdata   = rdata_q;
    assign s_axi_rresp   = 2'b00;
    assign m_axi_araddr  = win_addr;
    assign m_axi_arvalid = (rst == R_AR);
    assign m_axi_rready  = (rst == R_R);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            rst <= R_IDLE; rdata_q <= '0;
        end else begin
            case (rst)
                R_IDLE: begin
                    if (s_axi_arvalid && s_axi_arready) begin
                        case (s_axi_araddr[7:0])
                            8'h00: begin rdata_q <= {30'b0, win_err, 1'b0}; rst <= R_RESP; end
                            8'h04: begin rdata_q <= win_addr;              rst <= R_RESP; end
                            8'h08: rst <= R_AR;                 // WIN_DATA -> AXI read
                            default: begin rdata_q <= 32'h0;               rst <= R_RESP; end
                        endcase
                    end
                end
                R_AR: if (m_axi_arvalid && m_axi_arready) rst <= R_R;
                R_R:  if (m_axi_rvalid && m_axi_rready) begin
                    rdata_q <= m_axi_rdata;
                    rst <= R_RESP;
                end
                R_RESP: if (s_axi_rready) rst <= R_IDLE;
                default: rst <= R_IDLE;
            endcase
        end
    end

    // address / error register: single writer
    wire wr_b_done = (wst == W_B) && m_axi_bvalid && m_axi_bready;
    wire rd_r_done = (rst == R_R) && m_axi_rvalid && m_axi_rready;
    wire wr_addr_wr = (wst == W_GOT) && (waddr_q[7:0] == 8'h04);
    wire wr_clr_err = (wst == W_GOT) && (waddr_q[7:0] == 8'h00) && wdata_q[0];

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            win_addr <= '0;
            win_err  <= 1'b0;
        end else begin
            if (wr_addr_wr)      win_addr <= wdata_q;
            else if (wr_b_done)  win_addr <= win_addr + 32'd4;
            else if (rd_r_done)  win_addr <= win_addr + 32'd4;

            if (wr_clr_err)                          win_err <= 1'b0;
            if (wr_b_done && m_axi_bresp != 2'b00)   win_err <= 1'b1;
            if (rd_r_done && m_axi_rresp != 2'b00)   win_err <= 1'b1;
        end
    end

    logic unused;
    assign unused = &{1'b0, s_axi_awprot, s_axi_arprot, m_axi_bid, m_axi_rid,
                      m_axi_rlast, m_axi_wstrb[3], wstrb_q};

endmodule
