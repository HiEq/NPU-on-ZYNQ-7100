`timescale 1ns/1ps
module clk_probe (
    input  logic        s_axi_aclk,
    input  logic        s_axi_aresetn,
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
    input  logic        test_clk
);
    logic [31:0] cnt_bin, cnt_gray;
    logic [31:0] sync1, sync2;
    logic [31:0] cnt_sync;
    logic        aw_got, w_got, bvalid_q, rvalid_q;
    logic [31:0] rdata_q;

    always_ff @(posedge test_clk) begin
        cnt_bin  <= cnt_bin + 32'd1;
        cnt_gray <= (cnt_bin + 32'd1) ^ ((cnt_bin + 32'd1) >> 1);
    end
    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            sync1 <= '0; sync2 <= '0;
        end else begin
            sync1 <= cnt_gray; sync2 <= sync1;
        end
    end
    always_comb begin
        cnt_sync[31] = sync2[31];
        for (int i = 30; i >= 0; i--) cnt_sync[i] = cnt_sync[i+1] ^ sync2[i];
    end

    assign s_axi_awready = !aw_got && !bvalid_q;
    assign s_axi_wready  = !w_got  && !bvalid_q;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_bvalid  = bvalid_q;
    assign s_axi_arready = !rvalid_q;
    assign s_axi_rresp   = 2'b00;
    assign s_axi_rvalid  = rvalid_q;
    assign s_axi_rdata   = rdata_q;

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            aw_got <= 1'b0; w_got <= 1'b0; bvalid_q <= 1'b0;
            rvalid_q <= 1'b0; rdata_q <= '0;
        end else begin
            if (s_axi_awvalid && s_axi_awready) aw_got <= 1'b1;
            if (s_axi_wvalid && s_axi_wready)   w_got  <= 1'b1;
            if (aw_got && w_got) begin
                aw_got <= 1'b0; w_got <= 1'b0; bvalid_q <= 1'b1;
            end else if (bvalid_q && s_axi_bready) begin
                bvalid_q <= 1'b0;
            end
            if (s_axi_arvalid && s_axi_arready) begin
                case (s_axi_araddr[11:2])
                    10'h000: rdata_q <= 32'h50524F42;
                    10'h001: rdata_q <= cnt_sync;
                    10'h002: rdata_q <= {31'b0, sync2[0]};
                    default: rdata_q <= 32'h0;
                endcase
                rvalid_q <= 1'b1;
            end else if (rvalid_q && s_axi_rready) begin
                rvalid_q <= 1'b0;
            end
        end
    end
endmodule
