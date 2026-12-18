// ============================================================================
// tb_pe.sv —— PE 级逐位自检（预言机 = tb/gen_vectors.py，不依赖 TB 内自建模型）
//
// 用法（见 tb/run_sim.ps1）：
//   向量文件 pe_pack0.txt : "a b exp_acc"
//   向量文件 pe_pack1.txt : "a_lo a_hi b exp_acc2 exp_acc"
//
// 每个用例：clr 一拍 -> en 一拍 -> 等 3 拍 -> 读 acc/acc2 与期望值比对
// 负向对照：+EXPECT_MISMATCH 时，必须"至少发现一处失配"才算通过
// ============================================================================
`timescale 1ns/1ps

`ifdef NPU_PACK2
 `define NPU_PACK 1
`endif
`ifndef NPU_PACK
 `define NPU_PACK 0
`endif

module tb_pe;

    localparam int ACC_W = 32;
    parameter  bit PACK  = `NPU_PACK;      // 由 xelab --generic_top "PACK=1" 覆盖
    localparam int PB    = PACK ? 2 : 1;

    logic clk = 1'b0;
    always #2 clk = ~clk;                       // 250 MHz（4 ns）

    logic rst_n = 1'b0;
    logic [PB*8-1:0] a_data = '0;
    logic [7:0]      w_data = '0;
    logic en = 1'b0, clr = 1'b0;
    logic [ACC_W-1:0] acc, acc2;

    pe #(.ACC_W(ACC_W), .PACK(PACK)) dut (
        .clk(clk), .rst_n(rst_n), .a_data(a_data), .w_data(w_data),
        .en(en), .clr(clr), .acc(acc), .acc2(acc2)
    );

    int   fd, code;
    int   ncase = 0, nerr = 0, nmis = 0;
    int   va, vb, vh, ea, e2, got_a, got_2;
    string vecfile;
    bit   expect_mismatch = 1'b0;

    task automatic tick(); @(posedge clk); #1; endtask

    initial begin
        vecfile = PACK ? "../vectors/pe_pack1.txt" : "../vectors/pe_pack0.txt";
        if ($value$plusargs("VEC=%s", vecfile)) begin end
        else begin
            // 本机 xsim 的 .bat 包装会把命令行里的 '=' 吃掉，所以用例名走文件：
            fd = $fopen("../vectors/current.txt", "r");
            if (fd != 0) begin code = $fscanf(fd, "%s", vecfile); $fclose(fd); end
        end
        if ($test$plusargs("EXPECT_MISMATCH")) expect_mismatch = 1'b1;

        $display("[tb_pe] PACK=%0d vec=%s expect_mismatch=%0d", PACK, vecfile, expect_mismatch);

        fd = $fopen(vecfile, "r");
        if (fd == 0) begin
            $display("TB_RESULT FAIL  (打不开向量文件 %s)", vecfile);
            $finish;
        end
        // 丢掉首行注释
        begin string hdr; code = $fgets(hdr, fd); end

        rst_n = 1'b0;
        repeat (4) tick();
        rst_n = 1'b1;
        tick();

        forever begin
            if (PACK) code = $fscanf(fd, "%d %d %d %d %d", va, vh, vb, e2, ea);
            else      begin code = $fscanf(fd, "%d %d %d", va, vb, ea); vh = 0; e2 = 0; end
            if (code != (PACK ? 5 : 3)) break;      // EOF

            ncase++;
            // ---- 清零 ----
            clr = 1'b1; en = 1'b0;
            tick();
            // ---- 一次 MAC ----
            clr = 1'b0; en = 1'b1;
            if (PACK) a_data = {vh[7:0], va[7:0]};
            else      a_data = va[7:0];
            w_data = vb[7:0];
            tick();
            en = 1'b0;
            repeat (8) tick();                       // 等流水线（3 拍）+ 余量

            got_a = $signed(acc);
            got_2 = $signed(acc2);

            if (got_a !== ea || (PACK && got_2 !== e2)) begin
                nmis++;
                if (nmis <= 5)
                    $display("  MISMATCH #%0d: a_lo=%0d a_hi=%0d b=%0d  acc=%0d(exp %0d) acc2=%0d(exp %0d)",
                             ncase, va, vh, vb, got_a, ea, got_2, e2);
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
