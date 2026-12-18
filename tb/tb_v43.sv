`timescale 1ns/1ps
// tb_v43.sv -- unit tests for V4.3 stream A read + drain-path requant
module tb_v43;
    localparam int AXI_AW = 12;
    localparam int NB = 64, WB = 48, CWRD = 3072;
    localparam logic [AXI_AW-1:0] R_ID=12'h000, R_CTRL=12'h004, R_STATUS=12'h008,
        R_K=12'h00C, R_PAGE=12'h010, R_RUN_CYC=12'h034, R_QCTRL=12'h038,
        R_A_BANK=12'h100, R_A_WOFF=12'h104, R_A_LO=12'h108, R_A_HI=12'h10C,
        R_A_PAGE=12'h110, R_W_K=12'h114, R_W_OFF=12'h118, R_W_LO=12'h11C,
        R_W_HI=12'h120, R_C_OFF=12'h124, R_C_DATA=12'h128, R_C_AUTO=12'h12C;
    localparam logic [AXI_AW-1:0] I_JUMP=12'h03C, I_SC=12'h068, I_OSTEP=12'h06C,
        I_STAT=12'h0C8, I_IMWR=12'h0D0, I_H=12'h0D8, I_W=12'h0DC, I_C=12'h0E0,
        I_RS=12'h0E4, I_CFG=12'h0E8, I_OH=12'h0EC, I_OW=12'h0F0, I_BASE=12'h0F4,
        I_M=12'h0F8, I_CTRL=12'h0FC, I_ASTRM=12'h130, I_ASTRD=12'h134;

    logic clk=0; always #3 clk=~clk; // 166.7 MHz
    logic rst_n=0;
    logic [AXI_AW-1:0] awaddr=0, araddr=0;
    logic [31:0] wdata=0;
    logic awvalid=0, wvalid=0, arvalid=0;
    logic awready, wready, bvalid, arready, rvalid;
    logic [31:0] rdata;
    logic [1:0] bresp, rresp;

    npu_axi_top #(.TILE(16), .ACC_W(32), .R_TILES(2), .C_TILES(3),
                  .PACK(1'b1), .K_BYTES(2048), .AXI_AW(AXI_AW)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rst_n),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b0), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b0), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(1'b1),
        .m_axi_awaddr(), .m_axi_awid(), .m_axi_awlen(), .m_axi_awsize(), .m_axi_awburst(),
        .m_axi_awlock(), .m_axi_awcache(), .m_axi_awprot(), .m_axi_awqos(), .m_axi_awregion(),
        .m_axi_awvalid(), .m_axi_awready(1'b0),
        .m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast(), .m_axi_wvalid(), .m_axi_wready(1'b0),
        .m_axi_bid(2'b0), .m_axi_bresp(2'b0), .m_axi_bvalid(1'b0), .m_axi_bready(),
        .m_axi_araddr(), .m_axi_arid(), .m_axi_arlen(), .m_axi_arsize(), .m_axi_arburst(),
        .m_axi_arlock(), .m_axi_arcache(), .m_axi_arprot(), .m_axi_arqos(), .m_axi_arregion(),
        .m_axi_arvalid(), .m_axi_arready(1'b0),
        .m_axi_rid(2'b0), .m_axi_rdata(256'b0), .m_axi_rresp(2'b0), .m_axi_rlast(1'b0),
        .m_axi_rvalid(1'b0), .m_axi_rready()
    );

    int errors=0;
    int wr_dbg=0;
    always @(posedge clk) begin
        if (dut.g_im2col.u_im2col.a_we && wr_dbg < 4) begin
            $display("DBG AWE addr=%0d data=%016h", dut.g_im2col.u_im2col.a_waddr, dut.g_im2col.u_im2col.a_wdata);
            wr_dbg <= wr_dbg + 1;
        end
    end
    task automatic tick(); @(posedge clk); #1; endtask

    task automatic axil_wr(input logic [11:0] a, input logic [31:0] d);
        bit awd=0, wd=0, bd=0; int tmo=0;
        awaddr<=a; awvalid<=1'b1; wdata<=d; wvalid<=1'b1;
        while (!(awd && wd && bd)) begin
            @(posedge clk);
            if (++tmo > 20000) begin $display("TB_V43 FAIL wr timeout %03x",a); $finish; end
            if (!awd && awvalid && awready) begin awvalid<=1'b0; awd=1; end
            if (!wd && wvalid && wready) begin wvalid<=1'b0; wd=1; end
            if (bvalid) bd=1;
        end
        repeat (2) tick();
    endtask

    task automatic axil_rd(input logic [11:0] a, output logic [31:0] d);
        bit ard=0, rd=0; int tmo=0;
        araddr<=a; arvalid<=1'b1;
        while (!(ard && rd)) begin
            @(posedge clk);
            if (++tmo > 20000) begin $display("TB_V43 FAIL rd timeout %03x",a); $finish; end
            if (!ard && arvalid && arready) begin arvalid<=1'b0; ard=1; end
            if (rvalid) begin d=rdata; rd=1; end
        end
        repeat (2) tick();
    endtask

    int A[0:NB-1][0:15], W[0:15][0:WB-1];
    int CE[0:NB-1][0:WB-1];
    int qmul[0:47], qadd[0:47];

    initial begin
        logic [31:0] v, lo, hi;
        int bad;
        for (int i=0;i<32;i++) tick();
        rst_n=1; for (int i=0;i<8;i++) tick();

        // ---------------- 1. im2col stream readback ----------------
        for (int i=0;i<64;i++) begin
            int b = (i*37+11) & 255;
            axil_wr(I_IMWR, (b<<16) | i);
        end
        axil_wr(I_H,8); axil_wr(I_W,8); axil_wr(I_C,1);
        axil_wr(I_RS, (3<<8)|3); axil_wr(I_CFG, (1<<8)|1);
        axil_wr(I_OH,8); axil_wr(I_OW,8); axil_wr(I_M,64);
        axil_wr(I_BASE, (-9) & 24'hFFFFFF);
        axil_wr(I_SC, 1); axil_wr(I_OSTEP, 1); axil_wr(I_JUMP, 6);
        $display("DBG cfg H=%0d W=%0d C=%0d R=%0d S=%0d str=%0d pad=%0d base=%0d sc=%0d ostep=%0d jump=%0d M=%0d",
                 dut.g_im2col.u_im2col.r_h, dut.g_im2col.u_im2col.r_w,
                 dut.g_im2col.u_im2col.r_c, dut.g_im2col.u_im2col.r_rsr,
                 dut.g_im2col.u_im2col.r_rss, dut.g_im2col.u_im2col.r_stride,
                 dut.g_im2col.u_im2col.r_pad, dut.g_im2col.u_im2col.r_base,
                 dut.g_im2col.u_im2col.r_sc, dut.g_im2col.u_im2col.r_ostep,
                 dut.g_im2col.u_im2col.r_jump, dut.g_im2col.u_im2col.r_m);
        axil_wr(I_CTRL, 1);
        begin
            int tmo=0;
            do begin axil_rd(I_STAT, v); tmo++; end
            while (!v[1] && tmo<200000);
            if (!v[1]) begin $display("TB_V43 FAIL im2col timeout"); errors++; end
        end
        $display("DBG after i2c done=%0d busy=%0d aw_q=%0d strm_addr=%0d use_strm=%b a_rdata_q=%016h",
                 dut.g_im2col.u_im2col.done, dut.g_im2col.u_im2col.busy,
                 dut.g_im2col.u_im2col.aw_q, dut.g_im2col.u_im2col.strm_addr,
                 dut.g_im2col.u_im2col.use_strm, dut.g_im2col.u_im2col.a_rdata_q);
        axil_wr(I_ASTRM, 0);
        $display("DBG after ASTRM strm_addr=%0d use_strm=%b a_rdata_q=%016h a_raddr=%0d",
                 dut.g_im2col.u_im2col.strm_addr, dut.g_im2col.u_im2col.use_strm,
                 dut.g_im2col.u_im2col.a_rdata_q, dut.g_im2col.u_im2col.a_raddr);
        $display("DBG img0..9=%02h %02h %02h %02h %02h %02h %02h %02h %02h %02h abuf0=%016h a_rdata=%016h host_ard=%0d",
                 dut.g_im2col.u_im2col.img[0],dut.g_im2col.u_im2col.img[1],dut.g_im2col.u_im2col.img[2],
                 dut.g_im2col.u_im2col.img[3],dut.g_im2col.u_im2col.img[4],dut.g_im2col.u_im2col.img[5],
                 dut.g_im2col.u_im2col.img[6],dut.g_im2col.u_im2col.img[7],dut.g_im2col.u_im2col.img[8],
                 dut.g_im2col.u_im2col.img[9],
                 dut.g_im2col.u_im2col.abuf[0], dut.g_im2col.u_im2col.a_rdata, dut.g_im2col.u_im2col.host_ard);
        bad=0;
        for (int w=0; w<128; w++) begin
            int m = w/2, woff = w%2;
            logic [63:0] got, exp;
            axil_rd(I_ASTRD, lo);
            if (w<2) $display("DBG w=%0d lo=%08h strm_addr=%0d half=%b a_rdata_q=%016h rd_stb=%b",w,lo,dut.g_im2col.u_im2col.strm_addr,dut.g_im2col.u_im2col.strm_half_q,dut.g_im2col.u_im2col.a_rdata_q,dut.im_ast_stb);
            axil_rd(I_ASTRD, hi);
            if (w<2) $display("DBG w=%0d hi=%08h strm_addr=%0d half=%b a_rdata_q=%016h",w,hi,dut.g_im2col.u_im2col.strm_addr,dut.g_im2col.u_im2col.strm_half_q,dut.g_im2col.u_im2col.a_rdata_q);
            got = {hi,lo};
            exp = 0;
            for (int b=0;b<8;b++) begin
                int k = woff*8+b;
                int ev = 0;
                if (k < 9) begin
                    int oh=m/8, ow=m%8;
                    int r=k/3, s=k%3;
                    int ih=oh+r-1, iw=ow+s-1;
                    if (ih>=0 && ih<8 && iw>=0 && iw<8)
                        ev = ((ih*8+iw)*37+11) & 255;
                end
                exp[8*b +: 8] = ev[7:0];
            end
            if (got !== exp) begin
                bad++;
                if (bad<=4) $display("  STREAM MISMATCH w=%0d m=%0d got=%016h exp=%016h",w,m,got,exp);
            end
        end
        if (bad==0) $display("V43 STREAM_READ PASS (128 words, 1024 bytes)");
        else begin $display("V43 STREAM_READ FAIL bad=%0d",bad); errors++; end

        // ---------------- 2. GEMM + raw C + hardware requant ----------------
        for (int m=0;m<NB;m++) for (int k=0;k<16;k++)
            A[m][k] = ((m*3 + k*5) % 17) - 8;
        for (int k=0;k<16;k++) for (int c=0;c<WB;c++)
            W[k][c] = ((k*7 + c*3) % 19) - 9;
        for (int m=0;m<NB;m++) for (int c=0;c<WB;c++) begin
            int s=0;
            for (int k=0;k<16;k++) s += A[m][k]*W[k][c];
            CE[m][c]=s;
        end
        for (int n=0;n<48;n++) begin
            qmul[n] = 1000 + n*37;
            qadd[n] = -5000 + n*123;
        end

        axil_wr(R_A_PAGE,0); axil_wr(R_W_K,0); axil_wr(R_W_OFF,0);
        for (int k=0;k<16;k++) for (int off=0;off<6;off++) begin
            logic [63:0] beat=0;
            for (int j=0;j<8;j++) beat[8*j +: 8] = W[k][off*8+j];
            axil_wr(R_W_LO, beat[31:0]); axil_wr(R_W_HI, beat[63:32]);
        end
        for (int m=0;m<64;m++) begin
            axil_wr(R_A_BANK,m); axil_wr(R_A_WOFF,0); axil_wr(R_A_PAGE,0);
            for (int w=0;w<2;w++) begin
                logic [63:0] beat=0;
                for (int j=0;j<8;j++) beat[8*j +: 8] = A[m][w*8+j];
                axil_wr(R_A_LO, beat[31:0]); axil_wr(R_A_HI, beat[63:32]);
            end
        end
        axil_wr(R_K,16); axil_wr(R_PAGE,0); axil_wr(R_QCTRL,0);
        axil_wr(R_CTRL,1);
        begin
            int tmo=0;
            do begin axil_rd(R_STATUS,v); tmo++; end while (!v[1] && tmo<200000);
            if (!v[1]) begin $display("TB_V43 FAIL gemm timeout"); $finish; end
        end
        axil_wr(R_C_OFF,0);
        bad=0;
        for (int i=0;i<CWRD;i++) begin
            axil_rd(R_C_AUTO,v);
            if ($signed(v) !== CE[i/48][i%48]) begin
                bad++; if (bad<=3) $display("  RAW MISMATCH %0d got=%0d exp=%0d", i, $signed(v), CE[i/48][i%48]);
            end
        end
        if (bad==0) $display("V43 RAW_C PASS");
        else begin $display("V43 RAW_C FAIL bad=%0d",bad); errors++; end

        for (int n=0;n<48;n++) begin
            axil_wr(12'h200 + n*8, qmul[n]);
            axil_wr(12'h204 + n*8, qadd[n]);
        end
        axil_wr(R_QCTRL, 3); // en + relu
        axil_wr(R_CTRL,1);
        begin
            int tmo=0;
            do begin axil_rd(R_STATUS,v); tmo++; end while (!v[1] && tmo<200000);
            if (!v[1]) begin $display("TB_V43 FAIL quant gemm timeout"); $finish; end
        end
        axil_wr(R_C_OFF,0);
        bad=0;
        for (int i=0;i<CWRD;i++) begin
            longint s; longint q; int expq;
            int m=i/48, n=i%48;
            axil_rd(R_C_AUTO,v);
            s = longint'(CE[m][n]) * longint'(qmul[n]) + longint'(qadd[n]) + (64'sd1<<21);
            q = s >>> 22;
            if (q > 127) q=127; if (q < -128) q=-128;
            if (q < 0) q=0;
            expq = int'(q);
            if ($signed(v) !== expq) begin
                bad++; if (bad<=4) $display("  Q MISMATCH m=%0d n=%0d C=%0d got=%0d exp=%0d",
                                            m,n,CE[m][n],$signed(v),expq);
            end
        end
        if (bad==0) $display("V43 QUANT_C PASS");
        else begin $display("V43 QUANT_C FAIL bad=%0d",bad); errors++; end

        if (errors==0) $display("TB_V43 PASS");
        else $display("TB_V43 FAIL errors=%0d", errors);
        $finish;
    end
endmodule
