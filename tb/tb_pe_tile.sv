// ============================================================================
// tb_pe_tile.sv —— tile 级自检（预言机 = tb/gen_vectors.py）
//
// 向量文件格式（每行都是十进制整数）：
//   第 1 行 : ROWS COLS K PACK
//   之后 ROWS 行 : 每行 K 个（A 矩阵，按逻辑行）
//   之后 K   行 : 每行 COLS 个（W 矩阵，按 k）
//   之后 ROWS 行 : 每行 COLS 个（期望 C，int32）
//
// 用例覆盖（interface-draft §14.1）：
//   K=1 / K=16 / K=48 / K=49 / MASK(半数行有效，其余喂 0)
//   协议：tile_cycles 必须等于 K；drain 16 拍后 o_rd_done 必须拉高
//   错误：acc_clr 与 op_valid 同拍 -> err_clr_collision 必须置位
// 负向对照：+EXPECT_MISMATCH 时，必须"至少发现一处失配"才算通过
// ============================================================================
`timescale 1ns/1ps

`ifdef NPU_PACK2
 `define NPU_PACK 1
`endif
`ifndef NPU_PACK
 `define NPU_PACK 0
`endif

module tb_pe_tile;

    localparam int TILE  = 16;
    parameter  bit PACK  = `NPU_PACK;      // 由 xelab --generic_top "PACK=1" 覆盖
    localparam int PB    = PACK ? 2 : 1;
    localparam int NR    = PB * TILE;      // 逻辑行数
    localparam int MAXK  = 128;

    logic clk = 1'b0;
    always #2 clk = ~clk;                  // 250 MHz

    logic rst_n = 1'b0;
    logic [PB*TILE*8-1:0] a_data = '0;
    logic [TILE*8-1:0]    w_data = '0;
    logic op_valid = 1'b0, k_first = 1'b0, k_last = 1'b0, acc_clr = 1'b0, o_rd_en = 1'b0;
    logic op_ready;
    logic [PB*TILE*32-1:0] o_psum;
    logic o_rd_done, mac_active, err_cc;
    logic [15:0] tile_cycles;

    pe_tile #(.TILE(TILE), .ACC_W(32), .PACK(PACK)) dut (
        .clk(clk), .rst_n(rst_n),
        .a_data(a_data), .w_data(w_data),
        .op_valid(op_valid), .k_first(k_first), .k_last(k_last), .acc_clr(acc_clr),
        .op_ready(op_ready),
        .o_rd_en(o_rd_en), .o_psum(o_psum), .o_rd_done(o_rd_done),
        .mac_active(mac_active), .err_clr_collision(err_cc), .tile_cycles(tile_cycles)
    );

    int A [0:NR-1][0:MAXK-1];
    int W [0:MAXK-1][0:TILE-1];
    int CE[0:NR-1][0:TILE-1];

    int    fd, code, k, r, c, v;
    int    rows, cols, kk, packf;
    int    nmis = 0, ncase = 0, nerr = 0;
    string vecfile;
    string vtag = "";
    bit    expect_mismatch = 1'b0;

    task automatic tick(); @(posedge clk); #1; endtask

    // 组装一拍的操作数
    task automatic drive_op(input int kk_idx);
        for (int rr = 0; rr < NR; rr++) a_data[8*rr +: 8] = A[rr][kk_idx][7:0];
        for (int cc = 0; cc < TILE; cc++) w_data[8*cc +: 8] = W[kk_idx][cc][7:0];
    endtask

    initial begin
        vecfile = "../vectors/tile_p0_K16.txt";
        if ($value$plusargs("VEC=%s", vecfile)) begin end
        else begin
            // 本机 xsim 的 .bat 包装会把命令行里的 '=' 吃掉，所以用例名走文件：
            // current.txt = "<向量路径> [NEG]"
            fd = $fopen("../vectors/current.txt", "r");
            if (fd != 0) begin
                code = $fscanf(fd, "%s", vecfile);
                code = $fscanf(fd, "%s", vtag);
                $fclose(fd);
            end
        end
        if (vtag == "NEG" || $test$plusargs("EXPECT_MISMATCH")) expect_mismatch = 1'b1;
        $display("[tb_pe_tile] PACK=%0d NR=%0d vec=%s expect_mismatch=%0d",
                 PACK, NR, vecfile, expect_mismatch);

        fd = $fopen(vecfile, "r");
        if (fd == 0) begin
            $display("TB_RESULT FAIL  (打不开向量文件 %s)", vecfile);
            $finish;
        end

        while ($fscanf(fd, "%d %d %d %d", rows, cols, kk, packf) == 4) begin
            ncase++;
            if (rows != NR || cols != TILE) begin
                $display("  向量维度不匹配: rows=%0d(exp %0d) cols=%0d(exp %0d)", rows, NR, cols, TILE);
                nmis++;
                break;
            end
            if (kk > MAXK) begin
                $display("  K=%0d 超过 MAXK=%0d", kk, MAXK);
                nmis++;
                break;
            end
            for (r = 0; r < rows; r++)
                for (k = 0; k < kk; k++) begin code = $fscanf(fd, "%d", v); A[r][k] = v; end
            for (k = 0; k < kk; k++)
                for (c = 0; c < cols; c++) begin code = $fscanf(fd, "%d", v); W[k][c] = v; end
            for (r = 0; r < rows; r++)
                for (c = 0; c < cols; c++) begin code = $fscanf(fd, "%d", v); CE[r][c] = v; end

            // ---- 复位 ----
            rst_n = 1'b0; op_valid = 1'b0; acc_clr = 1'b0; o_rd_en = 1'b0;
            repeat (4) tick();
            rst_n = 1'b1;
            tick();

            // ---- 清零一拍（ops 从下一拍开始，满足 clr 与 op 不同拍）----
            acc_clr = 1'b1; tick();
            acc_clr = 1'b0;

            // ---- 喂 K 拍 ----
            for (k = 0; k < kk; k++) begin
                drive_op(k);
                op_valid = 1'b1;
                k_first  = (k == 0);
                k_last   = (k == kk-1);
                tick();
            end
            op_valid = 1'b0; k_first = 1'b0; k_last = 1'b0;
            repeat (5) tick();                      // 等流水

            // ---- 协议检查：tile_cycles == K ----
            if (tile_cycles !== kk[15:0]) begin
                $display("  [%s] 协议违规: tile_cycles=%0d 应为 K=%0d", vecfile, tile_cycles, kk);
                nmis++;
            end
            if (op_ready !== 1'b1) begin
                $display("  [%s] op_ready 应恒 1", vecfile);
                nmis++;
            end

            // ---- drain 16 拍 ----
            for (c = 0; c < TILE; c++) begin
                o_rd_en = 1'b1;
                tick();
                // 本拍 o_psum 即第 c 列的 PB*TILE 个累加值
                for (r = 0; r < NR; r++) begin
                    if ($signed(o_psum[r*32 +: 32]) !== CE[r][c]) begin
                        nmis++;
                        if (nmis <= 8)
                            $display("  MISMATCH %s: C[%0d][%0d] got %0d exp %0d",
                                     vecfile, r, c, $signed(o_psum[r*32 +: 32]), CE[r][c]);
                    end
                end
            end
            if (o_rd_done !== 1'b1) begin
                $display("  [%s] drain 最后一拍 o_rd_done 未拉高", vecfile);
                nmis++;
            end
            o_rd_en = 1'b0;
            tick();

            // ---- 错误检查：clr 与 op 同拍 ----
            if (err_cc !== 1'b0) begin
                $display("  [%s] err_clr_collision 不该先置位", vecfile);
                nmis++;
            end
            acc_clr = 1'b1; op_valid = 1'b1; tick();
            acc_clr = 1'b0; op_valid = 1'b0;
            tick();
            if (err_cc !== 1'b1) begin
                $display("  [%s] clr/op 同拍未报 err_clr_collision", vecfile);
                nmis++;
            end
        end
        $fclose(fd);

        nerr = nmis;
        if (expect_mismatch)
            $display("TB_RESULT %s  (%0d 用例, 发现 %0d 处失配 —— 负向对照要求 >0)",
                     (nmis > 0) ? "PASS" : "FAIL", ncase, nmis);
        else
            $display("TB_RESULT %s  (%0d 用例, %0d 处失配)",
                     (nmis == 0) ? "PASS" : "FAIL", ncase, nmis);
        $finish;
    end

endmodule
