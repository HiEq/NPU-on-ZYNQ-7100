// ============================================================================
// tb_axi.sv —— S2：AXI 壳 (npu_axi_top) 的自检
//
// 验证路径（这才是"上板前的最后一道仿真关"）：
//   向量文件（gen_m1_vectors.py 的双预言机产物）
//     -> AXI4-Lite 主机模型写 W（R_W_K/R_W_OFF/R_W_LO/R_W_HI 流式窗）
//     -> 写 A 的 page0/page1（R_A_BANK/R_A_WOFF/R_A_LO/R_A_HI）
//     -> R_K/R_PAGE 设置 -> R_CTRL.start -> 轮询 R_STATUS.done
//     -> 读 R_CNT_KSTEP/R_OP_LO/R_OP_HI/R_MAC_CYC/R_STATUS(err_flags) 自查
//     -> R_C_OFF=0 后连读 R_C_AUTO 3072 次，与向量里的 C 逐元素 bit-exact 比对
//
// 负向对照：向量 tag 为 NEG（C 被故意改了一个元素）-> 必须报出失配。
//
// 运行：见 tb/run_axi.ps1（可带 +MAXCASE=n 只跑前 n 个用例）
// ============================================================================
`timescale 1ns/1ps

module tb_axi;

    localparam int TILE  = 16;
    localparam int RT    = 2;
    localparam int CT    = 3;
    localparam int PB    = 2;                       // PACK=1
    localparam int NB    = RT*TILE*PB;              // 64 逻辑行
    localparam int WB    = CT*TILE;                 // 48 输出列
    localparam int KD    = 512;                     // k 深度（字节）
    localparam int AXI_TMO = 200000;                // 单笔 AXI-Lite 事务的看门狗（拍）
    localparam int MAXK  = 512;
    localparam int MACS_PER_STEP = RT*CT*TILE*TILE*PB;
    localparam int CWRD  = NB*WB;                   // 3072
    localparam int AXI_AW = 12;

    // 寄存器地址（必须与 rtl/npu_axi_top.sv 的 localparam 一致）
    localparam logic [AXI_AW-1:0] R_ID        = 12'h000;
    localparam logic [AXI_AW-1:0] R_CTRL      = 12'h004;
    localparam logic [AXI_AW-1:0] R_STATUS    = 12'h008;
    localparam logic [AXI_AW-1:0] R_K         = 12'h00C;
    localparam logic [AXI_AW-1:0] R_PAGE      = 12'h010;
    localparam logic [AXI_AW-1:0] R_CNT_KSTEP = 12'h014;
    localparam logic [AXI_AW-1:0] R_CNT_STALL = 12'h018;
    localparam logic [AXI_AW-1:0] R_OP_LO     = 12'h01C;
    localparam logic [AXI_AW-1:0] R_OP_HI     = 12'h020;
    localparam logic [AXI_AW-1:0] R_MAC_CYC   = 12'h024;
    localparam logic [AXI_AW-1:0] R_FSTALL    = 12'h02C;
    localparam logic [AXI_AW-1:0] R_DRAIN_J   = 12'h030;
    localparam logic [AXI_AW-1:0] R_RUN_CYC   = 12'h034;
    localparam logic [AXI_AW-1:0] R_A_BANK    = 12'h100;
    localparam logic [AXI_AW-1:0] R_A_WOFF    = 12'h104;
    localparam logic [AXI_AW-1:0] R_A_LO      = 12'h108;
    localparam logic [AXI_AW-1:0] R_A_HI      = 12'h10C;
    localparam logic [AXI_AW-1:0] R_A_PAGE    = 12'h110;
    localparam logic [AXI_AW-1:0] R_W_K       = 12'h114;
    localparam logic [AXI_AW-1:0] R_W_OFF     = 12'h118;
    localparam logic [AXI_AW-1:0] R_W_LO      = 12'h11C;
    localparam logic [AXI_AW-1:0] R_W_HI      = 12'h120;
    localparam logic [AXI_AW-1:0] R_C_OFF     = 12'h124;
    localparam logic [AXI_AW-1:0] R_C_AUTO    = 12'h12C;

    localparam logic [31:0] ID_VALUE = 32'h4E50_5531;

    logic clk = 1'b0;
    always #2 clk = ~clk;                       // 250 MHz

    logic aresetn = 1'b0;

    // ---- AXI4-Lite 主机模型 ----
    logic [AXI_AW-1:0] awaddr = '0;
    logic [31:0]       wdata  = '0;
    logic              awvalid = 1'b0, wvalid = 1'b0, bready = 1'b1;
    logic [AXI_AW-1:0] araddr = '0;
    logic              arvalid = 1'b0, rready = 1'b1;
    logic              awready, wready, bvalid;
    logic              arready, rvalid;
    logic [31:0]       rdata;
    logic [1:0]        bresp, rresp;

    // 响应通道的确定性背压：每 8 拍各空 1 拍，且两个通道相位不同。
    // 目的不是"压力测试"，而是让 §协议监视器 里的"BVALID/RVALID 必须保持到
    // 对方握手"这几条**不空转**（bready/rready 恒 1 时它们永远查不出问题）。
    int rdy_cnt = 0;
    always @(posedge clk) begin
        if (!aresetn) begin
            rdy_cnt <= 0; bready <= 1'b1; rready <= 1'b1;
        end else begin
            rdy_cnt <= (rdy_cnt == 7) ? 0 : rdy_cnt + 1;
            bready <= (rdy_cnt != 3);
            rready <= (rdy_cnt != 6);
        end
    end

    npu_axi_top #(
        .TILE(TILE), .ACC_W(32), .R_TILES(RT), .C_TILES(CT),
        .PACK(1'b1), .K_BYTES(KD), .AXI_AW(AXI_AW)
    ) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(aresetn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b000), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b000), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready)
    );

    // ============================================================
    // AXI4-Lite 从端协议监视器（独立于 DUT 逻辑，只检查）
    //
    // 采样发生在 posedge 的 active 区 —— 读到的都是**边沿前**的值，正是
    // AXI 握手判定需要的语义（这与主机任务里用 @(posedge clk) 采样同源）。
    // ============================================================
    int          pr_err = 0;
    logic        aw_acc = 1'b0, w_acc = 1'b0, rd_out = 1'b0;
    logic        bvalid_q = 1'b0, rvalid_q = 1'b0;
    logic        bready_q = 1'b0, rready_q = 1'b0;
    logic [31:0] rdata_q  = '0;

    always @(posedge clk) begin
        if (!aresetn) begin
            aw_acc <= 1'b0; w_acc <= 1'b0; rd_out <= 1'b0;
            bvalid_q <= 1'b0; rvalid_q <= 1'b0; rdata_q <= '0;
            bready_q <= 1'b0; rready_q <= 1'b0;
        end else begin
            // ---- 写通路 ----
            if (awvalid && awready) aw_acc <= 1'b1;
            if (wvalid  && wready ) w_acc  <= 1'b1;
            if (bvalid && bready) begin aw_acc <= 1'b0; w_acc <= 1'b0; end

            // 响应不能凭空出现：BVALID 之前 AW 与 W 都必须已被接受
            if (bvalid && !bvalid_q && !(aw_acc && w_acc)) begin
                $display("  PROTO-ERR: BVALID rose without AW+W accepted (aw_acc=%b w_acc=%b)", aw_acc, w_acc);
                pr_err++;
            end
            // BVALID 必须保持到 BREADY。
            // 注意用**上一拍**的 bready：握手判定的是"上一拍有没有成交"，
            // 拿当前拍的 bready 会把"上一拍成交了、这一拍合法撤销"误判成违规
            // （第一版就是这样报了 12 次假错）。
            if (bvalid_q && !bready_q && !bvalid) begin
                $display("  PROTO-ERR: BVALID deasserted while bready=0 (must hold)");
                pr_err++;
            end
            // 响应码必须是 OKAY（ERROR/SLVERR 会被静默吞掉）
            if (bvalid && bresp !== 2'b00) begin
                $display("  PROTO-ERR: BRESP=%b (expect OKAY)", bresp);
                pr_err++;
            end
            bvalid_q <= bvalid;

            // ---- 读通路 ----
            if (arvalid && arready) begin
                if (rd_out) begin
                    $display("  PROTO-ERR: AR accepted while a read is still outstanding (壳只支持单笔)");
                    pr_err++;
                end
                rd_out <= 1'b1;
            end
            if (rvalid && rready) rd_out <= 1'b0;

            if (rvalid && !rvalid_q && !rd_out) begin
                $display("  PROTO-ERR: RVALID rose without an outstanding AR");
                pr_err++;
            end
            if (rvalid_q && !rready_q && !rvalid) begin
                $display("  PROTO-ERR: RVALID deasserted while rready=0 (must hold)");
                pr_err++;
            end
            if (rvalid_q && !rready_q && rvalid && rdata !== rdata_q) begin
                $display("  PROTO-ERR: RDATA changed while waiting for rready (was %08h, now %08h)", rdata_q, rdata);
                pr_err++;
            end
            if (rvalid && rresp !== 2'b00) begin
                $display("  PROTO-ERR: RRESP=%b (expect OKAY)", rresp);
                pr_err++;
            end
            rvalid_q <= rvalid;
            rdata_q  <= rdata;
            bready_q <= bready;
            rready_q <= rready;
        end
    end

    // ============================================================
    // 背压注入：由 RTL 内的 LFSR 做（写 R_FSTALL[1]），测试台只写一个寄存器位。
    //
    // 早先用 force/release 每拍拉 stall_in —— xsim 里每次约 40 ms，81 s 只走了
    // 约 1000 拍，完全不可用（而且看起来像 DUT 死锁）。放进 RTL 后仿真正常，
    // 并且**板上写同一个寄存器位就能复现同样的背压**。
    // ============================================================
    int  stall_period = 0;           // 0 = 不做背压注入（见 ../vectors/axi_stall.txt）
    bit inj_on  = 1'b0;

    // 探针：feeder 有没有真的走到停顿分支（纯观察，不驱动 DUT）。
    int inj_stallwin = 0;
    always @(posedge clk) begin
        if (aresetn && dut.u_feed.busy_r && dut.u_feed.pv_q && !dut.u_feed.consume) inj_stallwin++;
    end

    // ---- 向量 / 期望 ----
    int A  [0:NB-1][0:MAXK-1];
    int W  [0:MAXK-1][0:WB-1];
    int CE [0:NB-1][0:WB-1];

    int nmis = 0;
    int ncase = 0, npass = 0;
    int max_case = 0;                            // 0 = 全跑

    // ---- 调试探针 ----------------------------------------------------------
    // 目的：分清"C 全 0"到底是 (a) A/W 没写进 buffer，还是 (b) drain/读回坏了。
    // 只在头几个 k 步打，噪音很小，证据留在日志里。
    int dbg_k = 0, dbg_wr = 0;
    always @(posedge clk) begin
        if (dut.op_valid && dbg_k < 3 && dut.op_k < MAXK) begin
            dbg_k++;
            $display("  [probe k=%0d] A-bus: %0d %0d %0d %0d | expect: %0d %0d %0d %0d",
                dut.op_k,
                $signed(dut.op_a[0 +: 8]), $signed(dut.op_a[8 +: 8]),
                $signed(dut.op_a[16 +: 8]), $signed(dut.op_a[24 +: 8]),
                A[0][dut.op_k], A[1][dut.op_k], A[2][dut.op_k], A[3][dut.op_k]);
            $display("  [probe k=%0d] W-bus: %0d %0d %0d %0d | expect: %0d %0d %0d %0d  (kf=%b kl=%b)",
                dut.op_k,
                $signed(dut.op_w[0 +: 8]), $signed(dut.op_w[8 +: 8]),
                $signed(dut.op_w[16 +: 8]), $signed(dut.op_w[24 +: 8]),
                W[dut.op_k][0], W[dut.op_k][1], W[dut.op_k][2], W[dut.op_k][3],
                dut.op_kf, dut.op_kl);
        end
        if (dut.cbuf_we && dbg_wr < 6) begin
            dbg_wr++;
            $display("  [cbuf-wr %0d] idx=%0d lane0=%0d j=%0d g=%0d",
                dbg_wr, dut.cbuf_waddr, $signed(dut.cbuf_wdata[31:0]), dut.drain_j, dut.ser_g);
        end
    end

    task automatic tick(); @(posedge clk); #1; endtask

    // ---------------------------------------------------------- AXI4-Lite 主机
    // ---- AXI4-Lite 主机 ----
    // 握手判定用 **@(posedge clk) 的边沿前采样**（active 区读到的就是边沿前的值），
    // 驱动用 NBA。这样 AW/W 各自握手完成就立刻撤 —— 第一版是"扛着 AWVALID 直到 B
    // 才撤"，那是在依赖从端 aw_en 去挡住重复接受，属于从端的保护，不是主机的正确行为
    // （真实 PS 的 M_AXI_GP0 会立刻撤）。
    // 注意：不要用带 #1 的 tick() 来判定握手 —— #1 之后读到的是**边沿后**的值。
    task automatic axil_wr(input logic [AXI_AW-1:0] a, input logic [31:0] d);
        bit aw_done = 1'b0, w_done = 1'b0, b_done = 1'b0;
        int tmo = 0;
        awaddr <= a;   awvalid <= 1'b1;
        wdata  <= d;   wvalid  <= 1'b1;
        while (!(aw_done && w_done && b_done)) begin
            @(posedge clk);
            // 看门狗：没有它，一次 DUT 死锁就变成 xsim 永久空转（实测跑 70 分钟
            // 不退出）。测试台必须自己报死，不能靠人肉等。
            if (++tmo > AXI_TMO) begin
                $display("  AXI-TIMEOUT: wr addr=0x%08h after %0d cycles (aw_done=%b w_done=%b b_done=%b awready=%b wready=%b bvalid=%b)",
                         a, tmo, aw_done, w_done, b_done, awready, wready, bvalid);
                $display("TB_RESULT FAIL  cases=%0d passes=%0d mismatches=%0d proto_errs=%0d", ncase, npass, nmis, pr_err);
                $finish;
            end
            if (!aw_done && awvalid && awready) begin awvalid <= 1'b0; aw_done = 1'b1; end
            if (!w_done  && wvalid  && wready ) begin wvalid  <= 1'b0; w_done  = 1'b1; end
            if (bvalid && bready) b_done = 1'b1;
        end
        repeat (2) tick();
    endtask

    // 分裂写：AW 先发并完成握手，隔 3 拍再发 W —— axi_interconnect（AXI-Lite 模式）
    // 的实际时序。写通道必须 AW/W 各自握手；老模板要求两者同拍，在这里永远等不到
    // BVALID（2026-10-20 板上的 A9 挂死就是这条路径）。
    task automatic axil_wr_split(input logic [AXI_AW-1:0] a, input logic [31:0] d);
        bit aw_done = 1'b0, w_done = 1'b0, b_done = 1'b0;
        int tmo = 0;
        awaddr <= a;   awvalid <= 1'b1;
        while (!(aw_done && w_done && b_done)) begin
            @(posedge clk);
            if (++tmo > AXI_TMO) begin
                $display("  AXI-TIMEOUT: split wr addr=0x%08h after %0d cycles (aw_done=%b w_done=%b b_done=%b)",
                         a, tmo, aw_done, w_done, b_done);
                $display("TB_RESULT FAIL  cases=%0d passes=%0d mismatches=%0d proto_errs=%0d", ncase, npass, nmis, pr_err);
                $finish;
            end
            if (!aw_done && awvalid && awready) begin awvalid <= 1'b0; aw_done = 1'b1; end
            if (aw_done && !w_done && tmo > 4) begin
                wdata <= d;   wvalid <= 1'b1;      // AW 握手后至少隔 3 拍才给 W
            end
            if (!w_done && wvalid && wready) begin wvalid <= 1'b0; w_done = 1'b1; end
            if (bvalid && bready) b_done = 1'b1;
        end
        repeat (2) tick();
    endtask

    task automatic axil_rd(input logic [AXI_AW-1:0] a, output logic [31:0] d);
        bit ar_done = 1'b0, r_done = 1'b0;
        int tmo = 0;
        araddr <= a;   arvalid <= 1'b1;
        while (!(ar_done && r_done)) begin
            @(posedge clk);
            if (++tmo > AXI_TMO) begin
                $display("  AXI-TIMEOUT: rd addr=0x%08h after %0d cycles (ar_done=%b r_done=%b arready=%b rvalid=%b)",
                         a, tmo, ar_done, r_done, arready, rvalid);
                $display("TB_RESULT FAIL  cases=%0d passes=%0d mismatches=%0d proto_errs=%0d", ncase, npass, nmis, pr_err);
                $finish;
            end
            if (!ar_done && arvalid && arready) begin arvalid <= 1'b0; ar_done = 1'b1; end
            if (rvalid && rready) begin d = rdata; r_done = 1'b1; end
        end
        repeat (2) tick();
    endtask

    // 64bit beat 拆成 LO/HI 两次 32bit 写
    task automatic beat_a(input logic [63:0] beat);
        axil_wr(R_A_LO, beat[31:0]);
        axil_wr(R_A_HI, beat[63:32]);
    endtask

    task automatic beat_w(input logic [63:0] beat);
        axil_wr(R_W_LO, beat[31:0]);
        axil_wr(R_W_HI, beat[63:32]);
    endtask

    // ---- W 装载：设一次 K=0/OFF=0，然后 k×6 个 beat 一路写 ----
    task automatic load_w(input int kk);
        axil_wr(R_W_K,   32'd0);
        axil_wr(R_W_OFF, 32'd0);
        for (int k = 0; k < kk; k++) begin
            for (int off = 0; off < WB/8; off++) begin
                logic [63:0] beat;
                for (int j = 0; j < 8; j++)
                    beat[8*j +: 8] = 8'(W[k][off*8 + j]);   // 字内小端：c 升序 = 低位到高位
                beat_w(beat);
            end
        end
    endtask

    // ---- A 装载：一行设一次 bank + WOFF=0，然后 K/8 个 beat ----
    task automatic load_a(input int page_i, input int kk);
        for (int m = 0; m < NB; m++) begin
            axil_wr(R_A_BANK, m[31:0]);
            axil_wr(R_A_WOFF, 32'd0);
            axil_wr(R_A_PAGE, page_i[31:0]);
            for (int w = 0; w < kk/8; w++) begin
                logic [63:0] beat;
                for (int j = 0; j < 8; j++)
                    beat[8*j +: 8] = 8'(A[m][w*8 + j]);
                beat_a(beat);
            end
        end
    endtask

    // ---- 一次运行：start -> 等 done -> 查计数器 ----
    task automatic run_once(input int kk, input int page_i, output int errs);
        logic [31:0] v;
        longint      op_exp;
        int          poll;
        errs = 0;
        inj_stallwin = 0;

        axil_wr(R_K,    kk[31:0]);
        axil_wr(R_PAGE, page_i[31:0]);
        inj_on = (stall_period > 0);
        if (stall_period > 0) axil_wr(R_FSTALL, 32'h2);   // 打开 RTL 内的 LFSR stall
        axil_wr(R_CTRL, 32'h1);                 // start（自清）

        poll = 0;
        do begin
            axil_rd(R_STATUS, v);
            poll++;
        end while (!v[1] && poll < 200000);     // 等 done
        if (stall_period > 0) axil_wr(R_FSTALL, 32'h0);   // 关掉，别影响下一页
        inj_on = 1'b0;
        if (!v[1]) begin
            $display("  TIMEOUT: STATUS.done never set (STATUS=%08h, polls=%0d)", v, poll);
            errs++;
        end
        if (v[0]) begin
            $display("  BUSY-AT-DONE: STATUS=%08h", v);
            errs++;
        end

        axil_rd(R_STATUS, v);    if (v[15:8] !== 8'h00) begin $display("  ERRF: err_flags=%02h (expect 00)", v[15:8]); errs++; end
        axil_rd(R_CNT_KSTEP, v); if (v !== kk) begin $display("  CNT-KSTEP: %0d (expect %0d)", v, kk); errs++; end
        axil_rd(R_MAC_CYC, v);   if (v !== kk) begin $display("  CNT-MACCYC: %0d (expect %0d)", v, kk); errs++; end
        op_exp = longint'(kk) * longint'(MACS_PER_STEP);
        axil_rd(R_OP_LO, v);     if (v !== op_exp[31:0]) begin $display("  CNT-OPLO: %0d (expect %0d)", v, op_exp[31:0]); errs++; end
        axil_rd(R_OP_HI, v);     if (v !== op_exp[63:32]) begin $display("  CNT-OPHI: %0d (expect %0d)", v, op_exp[63:32]); errs++; end
        axil_rd(R_RUN_CYC, v);   $display("  RUN_CYC=%0d (K=%0d)", v, kk);

        // ---- 背压注入的"有效性"检查 ------------------------------------------
        // 注入没生效（cnt_stall=0）时这一轮测试是**空转**的：它看起来 PASS，
        // 其实什么都没多测到。这种"看起来绿的空测试"必须让脚本自己判死。
        axil_rd(R_CNT_STALL, v);
        if (stall_period > 0) begin
            if (v == 0) begin
                $display("  STALL-INJ: cnt_stall=0 -- injection never reached the feeder (vacuous pass)");
                $display("  STALL-DBG: stall_period=%0d stallwin=%0d r_force_stall=%b pv=%b busy=%b",
                         stall_period, inj_stallwin, dut.r_force_stall,
                         dut.u_feed.pv_q, dut.u_feed.busy_r);
                errs++;
            end else begin
                $display("  STALL-INJ: OK, cnt_stall=%0d (period=%0d)", v, stall_period);
            end
        end else if (v != 0) begin
            $display("  STALL-INJ: cnt_stall=%0d but injection is off (nobody should be stalling)", v);
            errs++;
        end
    endtask

    // ---- C 读回并与向量逐元素比对 ----
    task automatic read_c_check(output int errs);
        logic [31:0] v, got_b, exp_b;   // 用 4 态向量比较：X 必须显形，
        int m, n;                       // 不能像 int 那样把 X 悄悄吞成 0
        errs = 0;
        axil_wr(R_C_OFF, 32'd0);
        for (int idx = 0; idx < CWRD; idx++) begin
            axil_rd(R_C_AUTO, v);
            m     = idx / WB;
            n     = idx % WB;
            got_b = v;
            exp_b = CE[m][n];
            if (got_b !== exp_b) begin
                errs++;
                if (errs <= 8)
                    $display("  MISMATCH C[%0d][%0d] got=%0d exp=%0d",
                             m, n, $signed(got_b), $signed(exp_b));
            end
        end
    endtask

    // ---------------------------------------------------------- 主流程
    initial begin
        int    fd, code;
        int    nb, wb, kk, seedv, v;
        string vecfile, vtag, arg;
        bit    expect_mismatch;
        int    errs;

        // 向量文件：+VEC=<path> 优先，否则读 ../vectors/current.txt
        vecfile = "../vectors/m1_p1.txt";
        vtag    = "";
        if ($value$plusargs("VEC=%s", vecfile)) begin end
        else begin
            fd = $fopen("../vectors/current.txt", "r");
            if (fd != 0) begin
                code = $fscanf(fd, "%s", vecfile);
                code = $fscanf(fd, "%s", vtag);
                $fclose(fd);
            end
        end
        // 用例上限：从 ../vectors/axi_limit.txt 读（0 或文件缺失 = 全跑）。
        // 注意：**不用 plusargs** —— 本机 xsim 的 .bat 包装会吃掉参数里的 '='，
        // 这与 run_all/run_m1 用 current.txt 传用例名是同一个原因。
        max_case = 0;
        fd = $fopen("../vectors/axi_limit.txt", "r");
        if (fd != 0) begin
            code = $fscanf(fd, "%d", max_case);
            $fclose(fd);
        end
        // 背压注入周期：../vectors/axi_stall.txt（0 或文件缺失 = 关闭）
        stall_period = 0;
        fd = $fopen("../vectors/axi_stall.txt", "r");
        if (fd != 0) begin
            code = $fscanf(fd, "%d", stall_period);
            $fclose(fd);
        end
        expect_mismatch = (vtag == "NEG") ? 1'b1 : 1'b0;

        $display("[tb_axi] NB=%0d WB=%0d CWRD=%0d MACS/step=%0d vec=%s NEG=%0d maxcase=%0d stall_period=%0d",
                 NB, WB, CWRD, MACS_PER_STEP, vecfile, expect_mismatch, max_case, stall_period);

        fd = $fopen(vecfile, "r");
        if (fd == 0) begin
            $display("TB_RESULT FAIL  cases=0 passes=0 mismatches=0  (cannot open vector file %s)", vecfile);
            $finish;
        end

        // 复位
        aresetn = 1'b0;
        repeat (8) tick();
        aresetn = 1'b1;
        repeat (4) tick();

        // ---- AXI 冒烟：ID 与窗口自增 ----
        axil_rd(R_ID, v);
        if (v !== ID_VALUE) begin
            $display("  ID-ERR: R_ID=%08h (expect %08h) -- AXI read path is broken", v, ID_VALUE);
            nmis++;
        end else begin
            $display("  R_ID=%08h OK (AXI read path alive)", v);
        end
        axil_wr(R_A_BANK, 32'd5);
        axil_wr(R_A_WOFF, 32'd7);
        axil_rd(R_A_BANK, v); if (v !== 5) begin $display("  WIN-ERR: R_A_BANK readback=%0d (expect 5)", v); nmis++; end
        axil_rd(R_A_WOFF, v); if (v !== 7) begin $display("  WIN-ERR: R_A_WOFF readback=%0d (expect 7)", v); nmis++; end

        // ---- AXI 分裂握手（AW 与 W 不同拍）----
        // 负控：把写通道改回"AWVALID 与 WVALID 同拍"模板，这里会 AXI-TIMEOUT 报 FAIL。
        axil_wr_split(R_A_BANK, 32'd9);
        axil_rd(R_A_BANK, v);
        if (v !== 9) begin $display("  SPLIT-ERR: R_A_BANK readback=%0d (expect 9)", v); nmis++; end
        else         $display("  SPLIT-WR OK (AW/W split, readback=9)");

        while ($fscanf(fd, "%d %d %d %d", nb, wb, kk, seedv) == 4) begin
            ncase++;
            if (max_case != 0 && ncase > max_case) break;
            if (nb != NB || wb != WB) begin
                $display("  VEC-ERR: nb=%0d wb=%0d (expect %0d/%0d)", nb, wb, NB, WB);
                nmis++;
                break;
            end
            for (int m = 0; m < NB; m++)
                for (int k = 0; k < kk; k++) begin code = $fscanf(fd, "%d", v); A[m][k] = v; end
            for (int k = 0; k < kk; k++)
                for (int c = 0; c < WB; c++) begin code = $fscanf(fd, "%d", v); W[k][c] = v; end
            for (int m = 0; m < NB; m++)
                for (int c = 0; c < WB; c++) begin code = $fscanf(fd, "%d", v); CE[m][c] = v; end

            $display("  CASE %0d: K=%0d seed=%0d", ncase, kk, seedv);

            // soft_rst 一次：清阵列（一次复位只能 drain 一轮，靠这个把状态摆正）
            axil_wr(R_CTRL, 32'h2);
            repeat (4) tick();

            load_w(kk);
            load_a(0, kk);                        // page0
            if (kk <= 64) load_a(1, kk);          // page1（K 大时省时间，K<=64 才写）

            // W 窗口自增校验：写完 kk 个 k（每个 6 beat）后指针应回到 K=kk、OFF=0。
            // 注意 R_W_K 只有 clog2(K_BYTES) 位，K=512 时会回绕成 0 —— 第一版 TB
            // 按 512 期望，误报了一次 WIN-ERR（RTL 是对的，是自检写错）。
            axil_rd(R_W_K, v);   if (v !== (kk % KD)) begin $display("  WIN-ERR: W auto-inc R_W_K=%0d (expect %0d)", v, kk % KD); nmis++; end
            axil_rd(R_W_OFF, v); if (v !== 0)  begin $display("  WIN-ERR: W auto-inc R_W_OFF=%0d (expect 0)", v); nmis++; end

            for (int p = 0; p < 2; p++) begin
                int page_errs;
                if (p == 1 && kk > 64) break;     // 只测了 page0 就不再跑 page1
                page_errs = 0;
                run_once(kk, p, errs);
                page_errs += errs;  nmis += errs;
                read_c_check(errs);
                page_errs += errs;  nmis += errs;
                if (page_errs == 0) npass++;
                $display("  PAGE page=%0d K=%0d errs=%0d mis_total=%0d", p, kk, page_errs, nmis);
            end
        end
        $fclose(fd);

        // 协议监视器是独立证据：它报错就一定 FAIL，与数据负控分开算。
        $display("PROTO-CHECK: errors=%0d  (BVALID/RVALID hold, RDATA stable, single outstanding, BRESP/RRESP=OKAY)", pr_err);
        if (expect_mismatch)
            $display("TB_RESULT %s  cases=%0d passes=%0d mismatches=%0d proto_errs=%0d  (negative control requires >0)",
                     (nmis > 0 && pr_err == 0) ? "PASS" : "FAIL", ncase, npass, nmis, pr_err);
        else
            $display("TB_RESULT %s  cases=%0d passes=%0d mismatches=%0d proto_errs=%0d",
                     (nmis == 0 && pr_err == 0) ? "PASS" : "FAIL", ncase, npass, nmis, pr_err);
        $finish;
    end

endmodule
