// ============================================================================
// im2col_gen.sv -- V4.2 generic im2col engine (host-fed, no multiplier)
//
// Input : img[h][w][c], int8, H x W x C, row major, in an 8 KB on-chip buffer
//         the host fills one byte per write.
// Output: A buffer, 8 bytes/word, word address = m*NW + woff
//           m  = output pixel (oh*OW + ow)
//           NW = ceil(K/8), K = R*S*C
//           byte b of word woff = k = 8*woff + b   (0 when k >= K)
//         = exactly the GEMM abuf layout (bank = m, word = k/8), so the host
//         can copy it into the A window word by word.
// Padding: taps outside the image read 0 (any pad/stride, pad >= 0).
//
// Byte-serial (one image byte per 2 cycles).  The datapath has no multiplier:
// the host writes the four address steps, the engine only adds.
//
// Register map (NPU offsets):
//   0x03C I_JUMP   byte step for a kernel-row wrap  (W*C - S*C + 1)
//   0x068 I_SC     byte step for pixel+1 in a row   (stride*C)
//   0x06C I_OSTEP  byte step for a row wrap         (stride*W*C - (OW-1)*stride*C)
//   0x0C8 I_STATUS RO [0] busy [1] done
//   0x0CC A_RD     RW [14:0] byte addr in A buffer, read -> data[7:0]
//   0x0D0 IMG_WR   WO [12:0] byte offset, [23:16] data
//   0x0D4 IMG_RD   RW read image byte at [12:0]
//   0x0D8 I_H      RW
//   0x0DC I_W      RW
//   0x0E0 I_C      RW
//   0x0E4 I_RS     RW [15:8] R [7:0] S
//   0x0E8 I_CFG    RW [15:8] stride [7:0] pad
//   0x0EC I_OH     RW
//   0x0F0 I_OW     RW
//   0x0F4 I_BASE   RW signed initial byte address of pixel 0, k=0
//                  = (-pad)*W*C + (-pad)*C
//   0x0FC I_CTRL   WO [0] start
//   V4.3 streaming 32-bit A readback (cuts PS A-copy time ~10x):
//   0x130 ASTRM    WO [14:0] A byte address (must be 4-byte aligned)
//   0x134 ASTRM_D  RO        reads 32-bit chunk at ASTRM, then ASTRM += 4
//                            (a_raddr pipeline is 2 cycles; rd_stb pulses once
//                             per AXI read transaction from npu_axi_top)
// ============================================================================
`timescale 1ns/1ps

module im2col_gen #(
    parameter int IMG_AW = 13,        // 8 KB image buffer
    parameter int A_AW   = 15         // 32 KB A buffer
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        we,
    input  logic [11:0] waddr,
    input  logic [31:0] wdata,
    input  logic [11:0] raddr,
    input  logic        rd_stb,
    output logic [31:0] rdata,

    output logic        busy,
    output logic        done,

    // Zero-copy A stream straight into the GEMM abuf write port:
    //   bank = m (0..63, so one run covers at most 64 output pixels),
    //   word address = woff (k/8), data = 8 bytes of k = 8*woff..8*woff+7.
    // The page comes from the A window page register in npu_axi_top.
    output logic        az_we,
    output logic [5:0]  az_bank,
    output logic [7:0]  az_woff,
    output logic [63:0] az_data
);

    localparam int IW = IMG_AW;             // image byte address bits
    localparam int AW = A_AW - 3;           // A word address bits

    localparam logic [11:0] R_JUMP  = 12'h03C;
    localparam logic [11:0] R_SC    = 12'h068;
    localparam logic [11:0] R_OSTEP = 12'h06C;
    localparam logic [11:0] R_STAT  = 12'h0C8;
    localparam logic [11:0] R_ARD   = 12'h0CC;
    localparam logic [11:0] R_IMWR  = 12'h0D0;
    localparam logic [11:0] R_IMRD  = 12'h0D4;
    localparam logic [11:0] R_H     = 12'h0D8;
    localparam logic [11:0] R_W     = 12'h0DC;
    localparam logic [11:0] R_C     = 12'h0E0;
    localparam logic [11:0] R_RS    = 12'h0E4;
    localparam logic [11:0] R_CFG   = 12'h0E8;
    localparam logic [11:0] R_OH    = 12'h0EC;
    localparam logic [11:0] R_OW    = 12'h0F0;
    localparam logic [11:0] R_BASE  = 12'h0F4;
    localparam logic [11:0] R_M     = 12'h0F8;
    localparam logic [11:0] R_CTRL  = 12'h0FC;
    localparam logic [11:0] R_ASTRM = 12'h130;
    localparam logic [11:0] R_ASTRD = 12'h134;

    // ---------------- host-written configuration ----------------------
    logic [15:0] r_h, r_w, r_c, r_ow, r_oh, r_m;
    logic [7:0]  r_rsr, r_rss, r_stride, r_pad;
    logic signed [23:0] r_base, r_sc, r_ostep, r_jump;

    // ---------------- buffers -----------------------------------------
    (* ram_style = "block" *) logic [7:0]  img  [0:(1<<IW)-1];
    (* ram_style = "block" *) logic [63:0] abuf [0:(1<<AW)-1];

    logic          img_we;
    logic [IW-1:0] img_waddr;
    logic [7:0]    img_wdata;
    logic [IW-1:0] img_raddr;          // engine read address
    logic [IW-1:0] img_haddr;          // host read address
    logic [7:0]    img_rdata;

    logic [IW-1:0] img_ra;

    logic [63:0]   a_wdata;
    logic [AW-1:0] a_waddr;
    logic          a_we;
    logic [AW-1:0] a_raddr;
    logic [63:0]   a_rdata;

    always_ff @(posedge clk) begin
        if (img_we) img[img_waddr] <= img_wdata;
        img_rdata <= img[img_ra];
    end

    always_ff @(posedge clk) begin
        if (a_we) abuf[a_waddr] <= a_wdata;
        a_rdata <= abuf[a_raddr];
    end

    // ---------------- engine state ------------------------------------
    // zero-copy outputs are the internal A-buffer write (already registered and
    // aligned with a_we/a_waddr/a_wdata); the bank is the output pixel index.
    logic [5:0]  a_buf_bank;
    assign az_we   = a_we;
    assign az_bank = a_buf_bank;
    assign az_woff = a_waddr[7:0];
    assign az_data = a_wdata;

    logic busy_r, done_r;
    logic [15:0] m_q, oh_q, ow_q;
    logic [7:0]  kr_q, ks_q, kc_q;
    logic [2:0]  bidx_q;
    logic signed [23:0] iad_q, pbase_q, ih0_q, iw0_q;
    logic [AW-1:0] aw_q;
    logic [63:0]   beat_q;
    logic          inb_q, kdone_q, mdone_q;

    typedef enum logic [2:0] {S_IDLE, S_ISS, S_WAIT, S_CAP, S_WR} st_t;
    st_t st;

    assign busy = busy_r;
    assign done = done_r;

    wire [23:0] ih  = ih0_q + $signed({16'b0, kr_q});
    wire [23:0] iw  = iw0_q + $signed({16'b0, ks_q});
    wire        inb = (ih >= 0) && (ih < $signed({8'b0, r_h})) &&
                      (iw >= 0) && (iw < $signed({8'b0, r_w}));
    wire        last_k = (kr_q == r_rsr - 8'd1) && (ks_q == r_rss - 8'd1) &&
                         (kc_q == r_c - 8'd1);
    wire        last_m = (m_q == r_m - 16'd1);

    // ---------------- host register writes ----------------------------
    logic [A_AW-1:0] host_ard;         // A byte address
    logic [AW-1:0] host_arw;
    logic [2:0]    host_arsel;
    logic [14:0]   strm_addr;
    logic          use_strm;
    logic          strm_half_q;
    logic [63:0]   a_rdata_q;
    logic [7:0]    img_rdata_h;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            r_h <= '0; r_w <= '0; r_c <= '0; r_ow <= '0; r_oh <= '0; r_m <= '0;
            r_rsr <= '0; r_rss <= '0; r_stride <= '0; r_pad <= '0;
            r_base <= '0; r_sc <= '0; r_ostep <= '0; r_jump <= '0;
            img_we <= 1'b0; img_waddr <= '0; img_wdata <= '0;
            host_ard <= '0; img_haddr <= '0;
            strm_addr <= '0; use_strm <= 1'b0; strm_half_q <= 1'b0;
        end else begin
            img_we <= 1'b0;
            if (rd_stb && (raddr == R_ASTRD)) begin
                strm_half_q <= strm_addr[2];
                strm_addr   <= strm_addr + 15'd4;
            end
            if (we) begin
                case (waddr)
                    R_IMWR: begin
                        img_we    <= 1'b1;
                        img_waddr <= wdata[IW-1:0];
                        img_wdata <= wdata[23:16];
                    end
                    R_H:     r_h      <= wdata[15:0];
                    R_W:     r_w      <= wdata[15:0];
                    R_C:     r_c      <= wdata[15:0];
                    R_RS:    begin r_rsr <= wdata[15:8]; r_rss <= wdata[7:0]; end
                    R_CFG:   begin r_stride <= wdata[15:8]; r_pad <= wdata[7:0]; end
                    R_OH:    r_oh     <= wdata[15:0];
                    R_M:     r_m      <= wdata[15:0];
                    R_OW:    r_ow     <= wdata[15:0];
                    R_BASE:  r_base   <= $signed(wdata[23:0]);
                    R_SC:    r_sc     <= $signed(wdata[23:0]);
                    R_OSTEP: r_ostep  <= $signed(wdata[23:0]);
                    R_JUMP:  r_jump   <= $signed(wdata[23:0]);
                    R_ARD:   begin host_ard <= wdata[A_AW-1:0]; use_strm <= 1'b0; end
                    R_ASTRM: begin strm_addr <= wdata[14:0]; use_strm <= 1'b1; end
                    R_IMRD:  img_haddr<= wdata[IW-1:0];
                    default: ;
                endcase
            end
        end
    end

    assign host_arw   = host_ard[A_AW-1:3];
    assign host_arsel = host_ard[2:0];
    assign a_raddr    = use_strm ? strm_addr[A_AW-1:3] : host_arw;
    // The engine and the host share the image read port; the host only reads
    // after done, so busy_r selecting the address is enough.
    assign img_ra = busy_r ? img_raddr : img_haddr;

    always_ff @(posedge clk) begin
        a_rdata_q   <= a_rdata;
        img_rdata_h <= img_rdata;
    end

    always_comb begin
        rdata = 32'hDEAD_BEEF;
        case (raddr)
            R_STAT: rdata = {30'b0, done_r, busy_r};
            R_ARD:  rdata = {24'b0, a_rdata_q[host_arsel*8 +: 8]};
            R_ASTRM: rdata = {17'b0, strm_addr};
            R_ASTRD: rdata = strm_half_q ? a_rdata_q[63:32] : a_rdata_q[31:0];
            R_IMRD: rdata = {24'b0, img_rdata_h};
            R_H:    rdata = {16'b0, r_h};
            R_W:    rdata = {16'b0, r_w};
            R_C:    rdata = {16'b0, r_c};
            R_RS:   rdata = {8'b0, r_rsr, r_rss};
            R_CFG:  rdata = {8'b0, r_stride, r_pad};
            R_OH:   rdata = {16'b0, r_oh};
            R_M:    rdata = {16'b0, r_m};
            R_OW:   rdata = {16'b0, r_ow};
            R_BASE: rdata = {{8{r_base[23]}}, r_base};
            R_SC:   rdata = {{8{r_sc[23]}}, r_sc};
            R_OSTEP:rdata = {{8{r_ostep[23]}}, r_ostep};
            R_JUMP: rdata = {{8{r_jump[23]}}, r_jump};
            R_CTRL: rdata = {31'b0, busy_r};
            default: ;
        endcase
    end

    // ---------------- engine ------------------------------------------
    // Image BRAM has a registered read port, so one byte needs three cycles:
    // S_ISS (drive the address) -> S_WAIT (BRAM latency) -> S_CAP (consume).
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            st <= S_IDLE;
            busy_r <= 1'b0; done_r <= 1'b0;
            m_q <= '0; oh_q <= '0; ow_q <= '0;
            kr_q <= '0; ks_q <= '0; kc_q <= '0; bidx_q <= '0;
            iad_q <= '0; pbase_q <= '0; ih0_q <= '0; iw0_q <= '0;
            aw_q <= '0; beat_q <= '0;
            inb_q <= 1'b0; kdone_q <= 1'b0; mdone_q <= 1'b0;
            a_we <= 1'b0; a_waddr <= '0; a_wdata <= '0;
            a_buf_bank <= '0;
            img_raddr <= '0;
        end else begin
            a_we <= 1'b0;

            case (st)
                S_IDLE: if (we && (waddr == R_CTRL) && wdata[0] && !busy_r) begin
                    busy_r  <= 1'b1;
                    done_r  <= 1'b0;
                    m_q     <= '0;
                    oh_q    <= '0;
                    ow_q    <= '0;
                    kr_q    <= '0;
                    ks_q    <= '0;
                    kc_q    <= '0;
                    bidx_q  <= '0;
                    aw_q    <= '0;
                    beat_q  <= '0;
                    pbase_q <= r_base;
                    iad_q   <= r_base;
                    ih0_q   <= -$signed({16'b0, r_pad});
                    iw0_q   <= -$signed({16'b0, r_pad});
                    st      <= S_ISS;
                end

                S_ISS: begin
                    img_raddr <= iad_q[IW-1:0];
                    inb_q     <= inb;
                    st        <= S_WAIT;
                end

                S_WAIT: st <= S_CAP;

                S_CAP: begin
                    if (inb_q) beat_q[bidx_q*8 +: 8] <= img_rdata;
                    else       beat_q[bidx_q*8 +: 8] <= 8'h00;

                    kdone_q <= last_k;
                    mdone_q <= last_m;

                    // advance k (deltas are +1 or the row jump)
                    if (kc_q == r_c - 8'd1) begin
                        kc_q <= '0;
                        if (ks_q == r_rss - 8'd1) begin
                            ks_q <= '0;
                            if (kr_q == r_rsr - 8'd1) begin
                                kr_q  <= '0;
                            end else begin
                                kr_q  <= kr_q + 8'd1;
                                iad_q <= iad_q + r_jump;
                            end
                        end else begin
                            ks_q  <= ks_q + 8'd1;
                            iad_q <= iad_q + 24'sd1;
                        end
                    end else begin
                        kc_q  <= kc_q + 8'd1;
                        iad_q <= iad_q + 24'sd1;
                    end

                    if (bidx_q == 3'd7 || last_k) begin
                        bidx_q <= '0;
                        st     <= S_WR;
                    end else begin
                        bidx_q <= bidx_q + 3'd1;
                        st     <= S_ISS;
                    end
                end

                S_WR: begin
                    a_we    <= 1'b1;
                    a_waddr <= aw_q;
                    a_wdata <= beat_q;
                    // zero-copy stream: bank = pixel index, woff = k/8
                    a_buf_bank <= m_q[5:0];
                    beat_q  <= '0;
                    aw_q    <= aw_q + 1'b1;

                    if (kdone_q) begin
                        if (mdone_q) begin
                            busy_r <= 1'b0;
                            done_r <= 1'b1;
                            st     <= S_IDLE;
                        end else begin
                            m_q <= m_q + 16'd1;
                            if (ow_q == r_ow - 16'd1) begin
                                ow_q    <= '0;
                                oh_q    <= oh_q + 16'd1;
                                pbase_q <= pbase_q + r_ostep;
                                ih0_q   <= ih0_q + $signed({16'b0, r_stride});
                                iw0_q   <= -$signed({16'b0, r_pad});
                                iad_q   <= pbase_q + r_ostep;
                            end else begin
                                ow_q    <= ow_q + 16'd1;
                                pbase_q <= pbase_q + r_sc;
                                iw0_q   <= iw0_q + $signed({16'b0, r_stride});
                                iad_q   <= pbase_q + r_sc;
                            end
                            st <= S_ISS;
                        end
                    end else begin
                        st <= S_ISS;
                    end
                end

                default: st <= S_IDLE;
            endcase
        end
    end

endmodule
