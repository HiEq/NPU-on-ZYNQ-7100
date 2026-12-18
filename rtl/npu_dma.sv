// ============================================================================
// npu_dma.sv 鈥斺€?AXI4 256-bit 涓绘帶 DMA锛圴3锛欳 鎸?drain 椤哄簭 512bit 璇诲嚭锛?//
// 涓€娆?GO锛歀OAD_A -> LOAD_W -> RUN -> STORE_C(drain 椤哄簭) -> DONE
//
// A 娴侊紙PL DDR3 閲屾寜 [woff][m] 瀛橈級锛?56bit beat = 鍚屼竴 woff 鐨?4 涓繛缁
// W 娴侊紙琛屼富搴?k脳48锛夛細256bit beat = 4 涓繛缁?64bit 瀛楋紝4 涓?off 浜掍笉鐩稿悓
// C 鍥炲啓锛氶《灞傛妸 cbuf 鐨?16 涓?bank 鍦ㄥ悓涓€ idx 骞舵帓缁欏嚭锛?12bit锛?//         DMA 姣忎釜 idx 鎷嗘垚 2 涓?256bit beat 鍐欏洖锛汣 鍦ㄥ唴瀛橀噷鏄?drain 椤哄簭
//         (idx*16 + bank)锛屼富鏈轰晶鐢?c_map 閫嗙疆鎹㈠洖琛屼富搴忋€?//
// AXI锛?56-bit銆?2-bit 瀛楄妭閫夈€両D 3銆乥urst <=128 beat锛? KB 涓嶈法鐣岋級銆?// ============================================================================
`timescale 1ns/1ps

module npu_dma #(
    parameter int K_MAX   = 2048,
    parameter int NB      = 64,
    parameter int WB      = 48,
    parameter int C_WORDS = 3072
) (
    input  logic         clk,
    input  logic         rst_n,

    input  logic         start,
    input  logic [31:0]  a_addr,
    input  logic [31:0]  w_addr,
    input  logic [31:0]  c_addr,
    input  logic [15:0]  k,
    input  logic         page,
    input  logic         skip_w,      // 1 = 跳过 W 载入（wbuf 里已有权重）
    output logic         busy,
    output logic         done,
    output logic         error,
    output logic         load_active,
    output logic         c_sel,
    output logic [31:0]  dma_cyc,
    output logic [31:0]  calc_cyc,
    output logic [3:0]   state_dbg,

    // abuf 4-bank 鍐欏彛
    output logic         a_we4,
    output logic         a_page,
    output logic [5:0]   a_bank0,
    output logic [7:0]   a_woff,
    output logic [255:0] a_data,

    // wbuf 4-lane 鍐欏彛
    output logic [3:0]   w_we4,
    output logic [43:0]  w_k4,
    output logic [11:0]  w_off4,
    output logic [255:0] w_data4,

    // cbuf drain 椤哄簭璇诲彛锛?12bit/idx锛? 鎷嶅欢杩燂級
    output logic [7:0]   c_idx,
    input  logic [511:0] c_drain_data,

    output logic         run_start,
    input  logic         run_done,

    // AXI4 256-bit 涓诲彛锛圛D 3锛?
    output logic [31:0]  m_axi_awaddr,
    output logic [1:0]   m_axi_awid,
    output logic [7:0]   m_axi_awlen,
    output logic [2:0]   m_axi_awsize,
    output logic [1:0]   m_axi_awburst,
    output logic         m_axi_awlock,
    output logic [3:0]   m_axi_awcache,
    output logic [2:0]   m_axi_awprot,
    output logic [3:0]   m_axi_awqos,
    output logic [3:0]   m_axi_awregion,
    output logic         m_axi_awvalid,
    input  logic         m_axi_awready,

    output logic [255:0] m_axi_wdata,
    output logic [31:0]  m_axi_wstrb,
    output logic         m_axi_wlast,
    output logic         m_axi_wvalid,
    input  logic         m_axi_wready,

    input  logic [1:0]   m_axi_bid,
    input  logic [1:0]   m_axi_bresp,
    input  logic         m_axi_bvalid,
    output logic         m_axi_bready,

    output logic [31:0]  m_axi_araddr,
    output logic [1:0]   m_axi_arid,
    output logic [7:0]   m_axi_arlen,
    output logic [2:0]   m_axi_arsize,
    output logic [1:0]   m_axi_arburst,
    output logic         m_axi_arlock,
    output logic [3:0]   m_axi_arcache,
    output logic [2:0]   m_axi_arprot,
    output logic [3:0]   m_axi_arqos,
    output logic [3:0]   m_axi_arregion,
    output logic         m_axi_arvalid,
    input  logic         m_axi_arready,

    input  logic [1:0]   m_axi_rid,
    input  logic [255:0] m_axi_rdata,
    input  logic [1:0]   m_axi_rresp,
    input  logic         m_axi_rlast,
    input  logic         m_axi_rvalid,
    output logic         m_axi_rready
);

    localparam int C_IDX   = C_WORDS / 16;    // 192 涓?drain idx
    localparam int C_BEATS = C_WORDS / 8;     // 384 涓?256bit beat
    localparam int MAXB    = 256;   // AXI4 max burst beats (AWLEN/ARLEN=255)

    typedef enum logic [2:0] {
        D_IDLE, D_LOAD_A, D_LOAD_W, D_RUN, D_STORE_C, D_DONE
    } d_state_e;
    typedef enum logic [2:0] { C_AW, C_SEND, C_B } c_state_e;

    d_state_e state;
    c_state_e c_state;

    logic [31:0] a_base_q, w_base_q, c_base_q;
    logic [15:0] k_q;
    logic        page_q;
    logic        skip_w_q;

    // 璇讳晶
    logic [31:0] rd_base_q;
    logic [31:0] rd_sent_q, rd_left_q;
    logic [31:0] rd_word_q;
    logic [10:0] w_k_q;
    logic [2:0]  w_off_q;
    logic [8:0]  rd_burst_left;
    logic        rd_pending;
    logic [31:0] ar_addr_q;
    logic [7:0]  ar_len_q;
    logic        ar_valid_q;

    // C 渚э紙V3锛歞rain 椤哄簭锛?
    logic [7:0]   c_idx_q;
    logic         c_issue, c_rd_v, c_busy;
    logic [255:0] c_b0_q, c_b1_q;
    logic [1:0]   c_bcnt;
    logic [31:0]  c_beat_q;
    logic [8:0]   c_burst_left;
    logic [31:0]  c_burst_base_q;
    logic [31:0]  aw_addr_q;
    logic [7:0]   aw_len_q;
    logic         aw_valid_q;
    logic [255:0] w_data_q;
    logic         w_valid_q, w_last_q;
    logic         c_sel_q;

    logic        run_start_q, seen_busy;
    logic        done_q, error_q;
    logic [31:0] dma_cyc_q, calc_cyc_q;

    // W beat 鐨?4 涓?(k,off)
    logic [3:0]  o_tmp;
    logic [10:0] wk0, wk1, wk2, wk3;
    logic [2:0]  wo0, wo1, wo2, wo3;
    logic [9:0]  wadv;

    always_comb begin
        o_tmp = {1'b0, w_off_q} + 4'd0; wo0 = (o_tmp >= 4'd6) ? o_tmp[2:0]-3'd6 : o_tmp[2:0]; wk0 = w_k_q + (o_tmp >= 4'd6);
        o_tmp = {1'b0, w_off_q} + 4'd1; wo1 = (o_tmp >= 4'd6) ? o_tmp[2:0]-3'd6 : o_tmp[2:0]; wk1 = w_k_q + (o_tmp >= 4'd6);
        o_tmp = {1'b0, w_off_q} + 4'd2; wo2 = (o_tmp >= 4'd6) ? o_tmp[2:0]-3'd6 : o_tmp[2:0]; wk2 = w_k_q + (o_tmp >= 4'd6);
        o_tmp = {1'b0, w_off_q} + 4'd3; wo3 = (o_tmp >= 4'd6) ? o_tmp[2:0]-3'd6 : o_tmp[2:0]; wk3 = w_k_q + (o_tmp >= 4'd6);
        wadv = {1'b0, w_off_q} + 10'd4;
    end

    wire rd_handshake = m_axi_rvalid && m_axi_rready;
    wire rd_done = (state == D_LOAD_A || state == D_LOAD_W) &&
                   (rd_left_q == 0) && !rd_pending && (rd_burst_left == 0);
    wire wr_handshake = m_axi_wvalid && m_axi_wready;

    // C 璇伙細idx T 鍙戝嚭 -> T+1 鏁版嵁鏈夋晥锛涙瘡涓?idx 2 涓?beat锛屽彂瀹屽啀鍙栦笅涓€涓?
    assign c_idx   = c_idx_q;
    assign c_issue = (state == D_STORE_C) && (c_idx_q != C_IDX[7:0]) &&
                     (c_bcnt == 2'd0) && !c_busy;
    wire c_load = c_rd_v;   // 涓婁竴鎷嶅彂鍑?idx 鐨勬暟鎹繖涓€鎷嶅埌

    assign busy        = (state != D_IDLE) && (state != D_DONE);
    assign done        = done_q;
    assign error       = error_q;
    assign load_active = (state == D_LOAD_A) || (state == D_LOAD_W);
    assign c_sel       = c_sel_q;
    assign dma_cyc     = dma_cyc_q;
    assign calc_cyc    = calc_cyc_q;
    assign state_dbg   = state;
    assign run_start   = run_start_q;

    assign a_we4   = (state == D_LOAD_A) && rd_handshake;
    assign a_page  = page_q;
    assign a_bank0 = rd_word_q[5:0];
    assign a_woff  = rd_word_q[13:6];
    assign a_data  = m_axi_rdata;

    assign w_we4   = ((state == D_LOAD_W) && rd_handshake) ? 4'hF : 4'h0;
    assign w_k4    = {wk3, wk2, wk1, wk0};
    assign w_off4  = {wo3, wo2, wo1, wo0};
    assign w_data4 = m_axi_rdata;

    assign m_axi_araddr  = ar_addr_q;
    assign m_axi_arid    = 2'd0;
    assign m_axi_arlen   = ar_len_q;
    assign m_axi_arsize  = 3'b101;
    assign m_axi_arburst = 2'b01;
    assign m_axi_arlock  = 1'b0;
    assign m_axi_arcache = 4'b0011;
    assign m_axi_arprot  = 3'b000;
    assign m_axi_arqos   = 4'b0000;
    assign m_axi_arregion= 4'b0000;
    assign m_axi_arvalid = ar_valid_q;
    assign m_axi_rready  = (state == D_LOAD_A) || (state == D_LOAD_W);

    assign m_axi_awaddr  = aw_addr_q;
    assign m_axi_awid    = 2'd0;
    assign m_axi_awlen   = aw_len_q;
    assign m_axi_awsize  = 3'b101;
    assign m_axi_awburst = 2'b01;
    assign m_axi_awlock  = 1'b0;
    assign m_axi_awcache = 4'b0011;
    assign m_axi_awprot  = 3'b000;
    assign m_axi_awqos   = 4'b0000;
    assign m_axi_awregion= 4'b0000;
    assign m_axi_awvalid = aw_valid_q;
    assign m_axi_wdata   = w_data_q;
    assign m_axi_wstrb   = 32'hFFFF_FFFF;
    assign m_axi_wlast   = w_last_q;
    assign m_axi_wvalid  = w_valid_q;
    assign m_axi_bready  = (state == D_STORE_C) && (c_state == C_B);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= D_IDLE; c_state <= C_AW;
            a_base_q <= '0; w_base_q <= '0; c_base_q <= '0;
            k_q <= '0; page_q <= 1'b0; skip_w_q <= 1'b0;
            rd_base_q <= '0; rd_sent_q <= '0; rd_left_q <= '0;
            rd_word_q <= '0; w_k_q <= '0; w_off_q <= '0;
            rd_burst_left <= '0; rd_pending <= 1'b0;
            ar_addr_q <= '0; ar_len_q <= '0; ar_valid_q <= 1'b0;
            c_idx_q <= '0; c_rd_v <= 1'b0; c_busy <= 1'b0;
            c_b0_q <= '0; c_b1_q <= '0; c_bcnt <= '0;
            c_beat_q <= '0; c_burst_left <= '0; c_burst_base_q <= '0;
            aw_addr_q <= '0; aw_len_q <= '0; aw_valid_q <= 1'b0;
            w_data_q <= '0; w_valid_q <= 1'b0; w_last_q <= 1'b0; c_sel_q <= 1'b0;
            run_start_q <= 1'b0; seen_busy <= 1'b0;
            done_q <= 1'b0; error_q <= 1'b0; dma_cyc_q <= '0; calc_cyc_q <= '0;
        end else begin
            run_start_q <= 1'b0;
            if (state != D_IDLE && state != D_DONE) dma_cyc_q <= dma_cyc_q + 1'b1;

            // ---------------- C 璇绘祦姘达紙drain 椤哄簭锛?---------------
            c_rd_v <= c_issue;
            if (state == D_STORE_C) begin
                if (c_issue) begin
                    c_idx_q <= c_idx_q + 1'b1;
                    c_busy  <= 1'b1;
                end
                if (c_load) begin
                    c_b0_q  <= c_drain_data[255:0];
                    c_b1_q  <= c_drain_data[511:256];
                    c_bcnt  <= 2'd2;
                    c_busy  <= 1'b0;
                end
                if ((c_state == C_SEND) && !w_valid_q && (c_bcnt != 0)) begin
                    w_data_q  <= (c_bcnt == 2'd2) ? c_b0_q : c_b1_q;
                    w_last_q  <= (c_burst_left == 9'd1);
                    w_valid_q <= 1'b1;
                    c_bcnt    <= c_bcnt - 1'b1;
                end
                if (wr_handshake) begin
                    w_valid_q    <= 1'b0;
                    c_beat_q     <= c_beat_q + 1'b1;
                    c_burst_left <= c_burst_left - 1'b1;
                end
            end else begin
                c_bcnt <= '0; c_busy <= 1'b0;
            end

            unique case (state)
                D_IDLE, D_DONE: begin
                    c_sel_q <= 1'b0;
                    if (start) begin
                        a_base_q <= a_addr; w_base_q <= w_addr; c_base_q <= c_addr;
                        k_q <= k; page_q <= page; skip_w_q <= skip_w;
                        done_q <= 1'b0; error_q <= 1'b0;
                        dma_cyc_q <= '0; calc_cyc_q <= '0;
                        c_idx_q <= '0; c_rd_v <= 1'b0; c_busy <= 1'b0;
                        c_bcnt <= '0; c_beat_q <= '0;
                        c_burst_base_q <= '0; c_burst_left <= '0;
                        c_state <= C_AW; aw_valid_q <= 1'b0; w_valid_q <= 1'b0;
                        c_sel_q <= 1'b0;
                        if ((k < 16'd8) || (k[2:0] != 3'b000) || (k > K_MAX) ||
                            (a_addr[4:0] != 5'b0) || (w_addr[4:0] != 5'b0) ||
                            (c_addr[4:0] != 5'b0)) begin
                            error_q <= 1'b1; done_q <= 1'b1; state <= D_DONE;
                        end else begin
                            state <= D_LOAD_A;
                            rd_base_q <= a_addr; rd_sent_q <= '0;
                            rd_left_q <= {k[14:0], 1'b0};
                            rd_word_q <= '0;
                            rd_pending <= 1'b0; rd_burst_left <= '0;
                            ar_valid_q <= 1'b0;
                        end
                    end
                end

                D_LOAD_A: begin
                    if (rd_done) begin
                        if (skip_w_q) begin
                            state <= D_RUN; run_start_q <= 1'b1;
                            seen_busy <= 1'b0; calc_cyc_q <= '0;
                        end else begin
                            state <= D_LOAD_W;
                            rd_base_q <= w_base_q; rd_sent_q <= '0;
                            rd_left_q <= {1'b0, k_q} + {2'b0, k_q[15:1]};
                            rd_pending <= 1'b0; rd_burst_left <= '0;
                            ar_valid_q <= 1'b0;
                            w_k_q <= '0; w_off_q <= '0;
                        end
                    end
                end

                D_LOAD_W: begin
                    if (rd_done) begin
                        state <= D_RUN; run_start_q <= 1'b1;
                        seen_busy <= 1'b0; calc_cyc_q <= '0;
                    end
                end

                D_RUN: begin
                    if (!run_done) seen_busy <= 1'b1;
                    if (seen_busy && run_done) begin
                        state <= D_STORE_C;
                        c_beat_q <= '0; c_idx_q <= '0;
                        c_bcnt <= '0; c_busy <= 1'b0; c_rd_v <= 1'b0;
                        c_burst_base_q <= '0; c_burst_left <= '0;
                        c_state <= C_AW; aw_valid_q <= 1'b0; w_valid_q <= 1'b0;
                        c_sel_q <= 1'b1;
                    end else begin
                        calc_cyc_q <= calc_cyc_q + 1'b1;
                    end
                end

                D_STORE_C: begin
                    c_sel_q <= 1'b1;
                    unique case (c_state)
                        C_AW: begin
                            aw_valid_q <= 1'b1;
                            aw_addr_q  <= c_base_q + (c_burst_base_q << 5);
                            aw_len_q   <= ((C_BEATS - c_burst_base_q) >= MAXB)
                                          ? 8'd255
                                          : (C_BEATS - c_burst_base_q - 1);
                            c_burst_left <= ((C_BEATS - c_burst_base_q) >= MAXB)
                                          ? 9'd256
                                          : (C_BEATS - c_burst_base_q);
                            if (aw_valid_q && m_axi_awready) begin
                                aw_valid_q <= 1'b0;
                                c_state    <= C_SEND;
                            end
                        end
                        C_SEND: begin
                            if (wr_handshake && (c_burst_left == 9'd1))
                                c_state <= C_B;
                        end
                        C_B: begin
                            if (m_axi_bvalid && m_axi_bready) begin
                                if (m_axi_bresp != 2'b00) error_q <= 1'b1;
                                c_burst_base_q <= c_beat_q;
                                if (c_beat_q == C_BEATS[31:0]) begin
                                    done_q <= 1'b1; state <= D_DONE; c_sel_q <= 1'b0;
                                end else begin
                                    c_state <= C_AW;
                                end
                            end
                        end
                        default: c_state <= C_AW;
                    endcase
                end

                default: state <= D_IDLE;
            endcase

            // ---------------- 璇?burst ----------------
            if (state == D_LOAD_A || state == D_LOAD_W) begin
                if (rd_handshake) begin
                    if (m_axi_rresp != 2'b00) error_q <= 1'b1;
                    if (rd_burst_left != 0) rd_burst_left <= rd_burst_left - 1'b1;
                    if (m_axi_rlast) rd_pending <= 1'b0;
                    if (state == D_LOAD_A)
                        rd_word_q <= rd_word_q + 4;
                    else begin
                        if (wadv >= 10'd6) begin
                            w_off_q <= wadv[2:0] - 3'd6;
                            w_k_q   <= w_k_q + 1'b1;
                        end else begin
                            w_off_q <= wadv[2:0];
                        end
                    end
                end

                if (!rd_pending && (rd_left_q != 0)) begin
                    if (!ar_valid_q) begin
                        ar_addr_q  <= rd_base_q + (rd_sent_q << 5);
                        ar_len_q   <= (rd_left_q >= MAXB) ? 8'd255
                                                          : (rd_left_q[7:0] - 1'b1);
                        ar_valid_q <= 1'b1;
                    end else if (m_axi_arready) begin
                        ar_valid_q    <= 1'b0;
                        rd_pending    <= 1'b1;
                        rd_burst_left <= (rd_left_q >= MAXB) ? 9'd256 : rd_left_q[8:0];
                        if (rd_left_q >= MAXB) begin
                            rd_left_q <= rd_left_q - MAXB;
                            rd_sent_q <= rd_sent_q + MAXB;
                        end else begin
                            rd_left_q <= '0;
                            rd_sent_q <= rd_sent_q + rd_left_q;
                        end
                    end
                end
            end
        end
    end

    logic unused;
    assign unused = &{1'b0, m_axi_bid, m_axi_rid};

endmodule

