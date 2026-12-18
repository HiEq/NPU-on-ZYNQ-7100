// ============================================================================
// tb_feeder.sv —— M1 operand fabric 自检：abuf + wbuf + operand_feeder + 真阵列
//
// 预言机 = tb/gen_m1_vectors.py（numpy INT8 matmul）：
//   A(NB x K) @ W(K x WB) = C(NB x WB) int32，NB=64 逻辑行、WB=48 输出列
//
// 覆盖：
//   * 操作数逐拍比对：每个 op_valid 拍，A 的 NB 个字节、W 的 WB 个字节都必须
//     等于向量文件里的 A[m][k] / W[k][c]（布线和 lane 映射错一拍就现形）
//   * k 序列：单调、不跳号、每个 k 至少一次；cnt_kstep 必须 == K
//   * 随机背压：stall_in 由 LFSR 驱动（1..7 拍停顿），背压期间操作数必须保持，
//     而且这段"停顿拍"要计入 cnt_stall
//   * 乒乓：每个用例跑 page0 / page1 两遍，两遍结果必须一致且都对
//   * 阵列侧：err_flags==0、op_count==K*3072、mac_active_cycles==K（背压不能
//     让阵列多算/少算），drain 出来的 C 与 numpy 逐元素 bit-exact
//   * 负向对照（vtag=NEG）：必须至少发现一处失配
// ============================================================================
`timescale 1ns/1ps

module tb_feeder;

    localparam int TILE = 16;
    localparam int RT   = 2;
    localparam int CT   = 3;
`ifdef NPU_PACK2
    localparam int PB   = 2;
`else
    localparam int PB   = 1;
`endif
    localparam int NB   = RT*TILE*PB;       // 逻辑行数（PACK=1 -> 64）
    localparam int WB   = CT*TILE;          // 输出列数（48）
    localparam int KD   = 512;              // k 方向深度（字节）
    localparam int MAXK = 512;
    localparam int PW   = PB*TILE*32;       // 每个 tile 的 drain 位宽
    localparam int ARW  = $clog2(NB);
    localparam int AWW  = $clog2(KD/8);
    localparam int AT   = PB*TILE*8;        // 每个 tile 的 A 位宽
    localparam int WT   = TILE*8;           // 每个 tile 的 W 位宽
    localparam int MACS_PER_STEP = RT*CT*TILE*TILE*PB;

    logic clk = 1'b0;
    always #2 clk = ~clk;                   // 250 MHz

    logic rst_n = 1'b0;

    // ---- feeder 控制 / 操作数 ----
    logic             cfg_start = 1'b0;
    logic [15:0]      cfg_k_len = 16'd0;
    logic             cfg_page  = 1'b0;
    logic             feed_busy, feed_done, acc_clr;
    logic             stall_in  = 1'b0;
    logic             op_ready  = 1'b1;     // 阵列侧恒 1（M0 的 tile 就是恒 1）
    logic [RT*CT*TILE*8*PB-1:0] op_a;   // 每个 tile 一份本地总线
    logic [RT*CT*TILE*8-1:0]    op_w;
    logic             op_valid, op_kf, op_kl;
    logic [15:0]      op_k;
    logic [31:0]      cnt_kstep, cnt_stall;

    // ---- abuf / wbuf 写口 ----
    logic             a_wr_en = 1'b0, a_wr_page = 1'b0;
    logic [ARW-1:0]   a_wr_bank  = '0;
    logic [AWW-1:0]   a_wr_waddr = '0;
    logic [63:0]      a_wr_data  = '0;
    logic             w_wr_en = 1'b0;
    logic [15:0]      w_wr_k = '0;
    logic [2:0]       w_wr_off = '0;
    logic [63:0]      w_wr_data = '0;

    // ---- 阵列 drain ----
    logic              o_rd_en = 1'b0;
    logic [RT*CT*PW-1:0] o_psum;
    logic [7:0]        err_flags;
    logic [63:0]       op_count;
    logic [31:0]       mac_active_cycles, cycle_count;

    operand_feeder #(
        .N_BANKS(NB), .W_BYTES(WB), .K_BYTES(KD),
        .TILE(TILE), .PACK(PB == 2), .R_TILES(RT), .C_TILES(CT)
    ) dut_feed (
        .clk          (clk),
        .rst_n        (rst_n),
        .cfg_start    (cfg_start),
        .cfg_k_len    (cfg_k_len),
        .cfg_page     (cfg_page),
        .feed_busy    (feed_busy),
        .feed_done    (feed_done),
        .feed_acc_clr (acc_clr),
        .stall_in     (stall_in),
        .a_wr_en      (a_wr_en),
        .a_wr_page    (a_wr_page),
        .a_wr_bank    (a_wr_bank),
        .a_wr_waddr   (a_wr_waddr),
        .a_wr_data    (a_wr_data),
        .w_wr_en      (w_wr_en),
        .w_wr_k       (w_wr_k),
        .w_wr_off     (w_wr_off),
        .w_wr_data    (w_wr_data),
        .w_base       ('0),
        .a_wr4_en     (1'b0),
        .a_wr4_page   (1'b0),
        .a_wr4_bank0  ('0),
        .a_wr4_waddr  ('0),
        .a_wr4_data   ('0),
        .w_wr4_en     (4'h0),
        .w_wr4_k      ('0),
        .w_wr4_off    ('0),
        .w_wr4_data   ('0),
        .op_a_data    (op_a),
        .op_w_data    (op_w),
        .op_valid     (op_valid),
        .op_k_first   (op_kf),
        .op_k_last    (op_kl),
        .op_k         (op_k),
        .op_ready     (op_ready),
        .cnt_kstep    (cnt_kstep),
        .cnt_stall    (cnt_stall)
    );

    m0_top #(.TILE(TILE), .ACC_W(32), .R_TILES(RT), .C_TILES(CT), .PACK(PB == 2)) dut_arr (
        .pl_clk           (clk),
        .pl_rst_n         (rst_n),
        .a_bus            (op_a),
        .w_bus            (op_w),
        .op_valid         (op_valid),
        .k_first          (op_kf),
        .k_last           (op_kl),
        .acc_clr          (acc_clr),
        .o_rd_en          (o_rd_en),
        .o_psum_flat      (o_psum),
        .err_flags        (err_flags),
        .op_count         (op_count),
        .mac_active_cycles(mac_active_cycles),
        .cycle_count      (cycle_count)
    );

    // ---- 向量 / 期望值 ----
    int A  [0:NB-1][0:MAXK-1];
    int W  [0:MAXK-1][0:WB-1];
    int CE [0:NB-1][0:WB-1];

    // ---- 监视状态 ----
    int  occ  [0:MAXK-1];
    int  seen [0:MAXK-1];
    int  n_cons = 0;
    int  n_a_mis = 0, n_w_mis = 0, n_seq = 0, nmis = 0;
    int  prev_k = -1;
    bit  mon_on = 1'b0;

    // ---- 确定性伪随机背压（16bit 最大长度 LFSR，种子来自向量文件）----
    logic [15:0] lfsr = 16'hACE1;
    int          stall_left = 0;

    always @(posedge clk) begin
        lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
        if (!rst_n) begin
            stall_in   <= 1'b0;
            stall_left <= 0;
        end else if (stall_left > 0) begin
            stall_left <= stall_left - 1;
            stall_in   <= 1'b1;
        end else if (lfsr[3:0] == 4'h0) begin          // ~6% 触发
            stall_left <= int'(lfsr[7:5]);             // 0..7 拍
            stall_in   <= 1'b1;
        end else begin
            stall_in   <= 1'b0;
        end
    end

    // ---- 操作数监视：每个 op_valid 拍都要和向量文件对上 ----
    always @(posedge clk) begin
        int ck, m, c;
        if (rst_n && mon_on && op_valid) begin
            ck = int'(op_k);
            // 分发网络按 (row-tile, col-tile) 打包：每个 tile 一份本地 A/W。
            // A 的同一份数据出现在同一 row-tile 的所有 col-tile 副本里；
            // W 的同一份数据出现在同一 col-tile 的所有 row-tile 副本里。
            for (int gr = 0; gr < RT; gr++)
                for (int gc = 0; gc < CT; gc++)
                    for (int i = 0; i < TILE*PB; i++) begin
                        m = gr*(TILE*PB) + i;
                        if (8'(op_a[(gr*CT+gc)*AT + i*8 +: 8]) !== 8'(A[m][ck])) begin
                            n_a_mis++;
                            if (n_a_mis <= 6)
                                $display("   A 失配 k=%0d tile(%0d,%0d) lane %0d got %02h exp %02h",
                                         ck, gr, gc, i,
                                         op_a[(gr*CT+gc)*AT + i*8 +: 8], 8'(A[m][ck]));
                        end
                    end
            for (int gr = 0; gr < RT; gr++)
                for (int gc = 0; gc < CT; gc++)
                    for (int j = 0; j < TILE; j++) begin
                        c = gc*TILE + j;
                        if (8'(op_w[(gr*CT+gc)*WT + j*8 +: 8]) !== 8'(W[ck][c])) begin
                            n_w_mis++;
                            if (n_w_mis <= 6)
                                $display("   W 失配 k=%0d tile(%0d,%0d) lane %0d got %02h exp %02h",
                                         ck, gr, gc, j,
                                         op_w[(gr*CT+gc)*WT + j*8 +: 8], 8'(W[ck][c]));
                        end
                    end
            if (ck < prev_k) begin
                n_seq++;
                if (n_seq <= 4) $display("   k 回退: %0d -> %0d", prev_k, ck);
            end
            if (ck > prev_k + 1) begin
                n_seq++;
                if (n_seq <= 4) $display("   k 跳号: %0d -> %0d", prev_k, ck);
            end
            occ[ck]++;
            seen[ck] = 1;
            prev_k = ck;
            n_cons++;
        end
    end

    task automatic tick(); @(posedge clk); #1; endtask

    task automatic reset_dut();
        rst_n     = 1'b0;
        cfg_start = 1'b0;
        o_rd_en   = 1'b0;
        a_wr_en   = 1'b0;
        w_wr_en   = 1'b0;
        repeat (5) tick();
        rst_n = 1'b1;
        tick();
    endtask

    // W 写进 wbuf：字地址 = k，beat 写的是字内偏移
    task automatic write_w(input int kk);
        for (int k = 0; k < kk; k++) begin
            for (int off = 0; off < WB/8; off++) begin
                w_wr_en  = 1'b1;
                w_wr_k   = k[15:0];
                w_wr_off = off[2:0];
                for (int j = 0; j < 8; j++) w_wr_data[8*j +: 8] = 8'(W[k][off*8+j]);
                tick();
            end
        end
        w_wr_en = 1'b0;
        tick();
    endtask

    // A 写进 abuf 的某一页：bank = 逻辑行 m，字地址 = k/8
    task automatic write_a(input int page_i, input int kk);
        for (int m = 0; m < NB; m++) begin
            for (int w = 0; w < kk/8; w++) begin
                a_wr_en    = 1'b1;
                a_wr_page  = page_i[0];
                a_wr_bank  = m[ARW-1:0];
                a_wr_waddr = w[AWW-1:0];
                for (int j = 0; j < 8; j++) a_wr_data[8*j +: 8] = 8'(A[m][w*8+j]);
                tick();
            end
        end
        a_wr_en = 1'b0;
        tick();
    endtask

    // drain 16 拍，逐元素比对 C
    task automatic drain_check();
        int got, exp, m, n;
        for (int j = 0; j < TILE; j++) begin
            o_rd_en = 1'b1;
            tick();                                  // 本拍 o_psum = 第 j 列
            for (int gr = 0; gr < RT; gr++)
                for (int gc = 0; gc < CT; gc++)
                    for (int i = 0; i < TILE*PB; i++) begin
                        m = gr*(TILE*PB) + i;
                        n = gc*TILE + j;
                        got = $signed(o_psum[(gr*CT+gc)*PW + i*32 +: 32]);
                        exp = CE[m][n];
                        if (got !== exp) begin
                            nmis++;
                            if (nmis <= 8)
                                $display("   C 失配 C[%0d][%0d] got %0d exp %0d", m, n, got, exp);
                        end
                    end
        end
        o_rd_en = 1'b0;
        tick();
        if (err_flags !== 8'h00) begin
            $display("   err_flags=%02h（不该有）", err_flags);
            nmis++;
        end
    endtask

    // 一个 pass：复位 -> 写 A 页 -> 喂 K 步（随机背压）-> 检查 -> drain
    task automatic run_pass(input int kk, input int page_i, input int seedv);
        int elapsed, done_seen, timeout_err;
        longint mac_exp;

        reset_dut();

        // 监视复位
        mon_on  = 1'b0;
        n_cons  = 0;
        prev_k  = -1;
        for (int k = 0; k < MAXK; k++) begin occ[k] = 0; seen[k] = 0; end
        n_a_mis = 0; n_w_mis = 0; n_seq = 0;
        lfsr    = 16'hACE1 ^ (seedv[15:0] + page_i[15:0]);

        write_a(page_i, kk);

        // ---- 起喂入 ----
        cfg_k_len = kk[15:0];
        cfg_page  = page_i[0];
        mon_on    = 1'b1;
        cfg_start = 1'b1;
        tick();
        cfg_start = 1'b0;

        // ---- 等 feed_done，统计拍数 ----
        elapsed = 1; done_seen = 0; timeout_err = 0;
        while (!done_seen) begin
            tick();
            elapsed++;
            if (feed_done) done_seen = 1;
            if (elapsed > 4*KD + 8192) begin
                $display("   超时：feed_done 一直没来");
                done_seen   = 1;
                timeout_err = 1;
            end
        end
        mon_on = 1'b0;
        if (timeout_err) nmis++;

        // ---- 协议检查 ----
        if (cnt_kstep !== kk) begin
            $display("   cnt_kstep=%0d 应为 K=%0d", cnt_kstep, kk);
            nmis++;
        end
        if (n_cons !== kk) begin
            $display("   监视到的 k 步数=%0d 应为 K=%0d", n_cons, kk);
            nmis++;
        end
        for (int k = 0; k < kk; k++) begin
            if (seen[k] !== 1) begin $display("   k=%0d 从未被喂过", k); nmis++; end
        end
        for (int k = kk; k < MAXK; k++) begin
            if (occ[k] != 0) begin
                $display("   k=%0d 超出 K 却被喂过 %0d 次", k, occ[k]);
                nmis++;
            end
        end
        if (n_a_mis > 0) begin $display("   A 失配 %0d 处", n_a_mis); nmis += n_a_mis; end
        if (n_w_mis > 0) begin $display("   W 失配 %0d 处", n_w_mis); nmis += n_w_mis; end
        if (n_seq   > 0) begin $display("   k 顺序错误 %0d 处", n_seq); nmis += n_seq; end

        // 背压自洽：elapsed = 1 拍启动 + K 拍消费 + cnt_stall 拍停顿 + cnt_stall 拍重放 + 1 拍 done
        if (elapsed !== (kk + 2*int'(cnt_stall) + 2)) begin
            $display("   拍数不自洽: elapsed=%0d K=%0d stall=%0d (期望 %0d)",
                     elapsed, kk, cnt_stall, kk + 2*int'(cnt_stall) + 2);
            nmis++;
        end

        // 阵列侧：MAC 数必须正好 K*3072，激活拍数必须正好 K
        mac_exp = longint'(kk) * longint'(MACS_PER_STEP);
        if (op_count !== mac_exp) begin
            $display("   op_count=%0d 应为 K*%0d=%0d", op_count, MACS_PER_STEP, mac_exp);
            nmis++;
        end
        if (mac_active_cycles !== kk) begin
            $display("   mac_active_cycles=%0d 应为 K=%0d", mac_active_cycles, kk);
            nmis++;
        end

        $display("   [pass page=%0d K=%0d seed=%0d] elapsed=%0d kstep=%0d stall=%0d",
                 page_i, kk, seedv, elapsed, cnt_kstep, cnt_stall);

        // 等流水：pe 是 3 级流水（en 在第 T 拍 -> acc/acc2 在第 T+3 拍更新），
        // feed_done 只比最后一个 op_valid 晚 1 拍，直接 drain 会把最后 2 个 k 的
        // 乘积漏在流水线里（实测 C 恰好等于 sum(k in [0,K-2))）。
        // M0 的 tb_pe_tile.sv 同样有这一段（注释"等流水"），这里照抄它的拍数。
        repeat (5) tick();

        drain_check();
    endtask

    initial begin
        int    fd, code;
        int    nb, wb, kk, seedv, v;
        int    ncase = 0, npass = 0;
        string vecfile, vtag;
        bit    expect_mismatch;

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
        expect_mismatch = (vtag == "NEG") ? 1'b1 : 1'b0;
        if ($test$plusargs("EXPECT_MISMATCH")) expect_mismatch = 1'b1;
        $display("[tb_feeder] PACK=%0d PB=%0d NB=%0d WB=%0d MACS/step=%0d vec=%s NEG=%0d",
                 (PB == 2), PB, NB, WB, MACS_PER_STEP, vecfile, expect_mismatch);

        fd = $fopen(vecfile, "r");
        if (fd == 0) begin
            $display("TB_RESULT FAIL  (打不开向量文件 %s)", vecfile);
            $finish;
        end

        while ($fscanf(fd, "%d %d %d %d", nb, wb, kk, seedv) == 4) begin
            ncase++;
            if (nb != NB || wb != WB) begin
                $display("   向量维度不匹配: nb=%0d(期望 %0d) wb=%0d(期望 %0d)", nb, NB, wb, WB);
                nmis++;
                break;
            end
            if (kk > MAXK || kk < 1 || (kk % 8) != 0) begin
                $display("   K=%0d 非法（要求 1<=K<=%0d 且是 8 的倍数）", kk, MAXK);
                nmis++;
                break;
            end
            for (int m = 0; m < NB; m++)
                for (int k = 0; k < kk; k++) begin code = $fscanf(fd, "%d", v); A[m][k] = v; end
            for (int k = 0; k < kk; k++)
                for (int c = 0; c < WB; c++) begin code = $fscanf(fd, "%d", v); W[k][c] = v; end
            for (int m = 0; m < NB; m++)
                for (int c = 0; c < WB; c++) begin code = $fscanf(fd, "%d", v); CE[m][c] = v; end

            // W 常驻：每个用例写一次
            reset_dut();
            write_w(kk);

            // 乒乓：page0 / page1 各跑一遍
            for (int p = 0; p < 2; p++) begin
                $display(" [用例 %0d K=%0d] page=%0d", ncase, kk, p);
                run_pass(kk, p, seedv);
                npass++;
            end
        end
        $fclose(fd);

        if (expect_mismatch)
            $display("TB_RESULT %s  (%0d 用例 / %0d pass，发现 %0d 处失配 —— 负向对照要求 >0)",
                     (nmis > 0) ? "PASS" : "FAIL", ncase, npass, nmis);
        else
            $display("TB_RESULT %s  (%0d 用例 / %0d pass，%0d 处失配)",
                     (nmis == 0) ? "PASS" : "FAIL", ncase, npass, nmis);
        $finish;
    end

endmodule
