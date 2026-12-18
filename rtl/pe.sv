// ============================================================================
// pe.sv —— 1 个 PE（INT8 MAC）
//
// PACK=0 : 每个 DSP48E1 做 1 次 INT8 MAC，累加用 DSP 自带的累加器（MACC 推断）
// PACK=1 : 每个 DSP48E1 做 2 次 INT8 MAC，做法是"打包两个激活、共享同一个权重"
//
//   PACK=1 的数学（以 tb/gen_vectors.py 的预言机为准，已用 20 万组样本验穿）：
//       A25 = a_lo + a_hi * 2**16          （25bit 有符号，落 DSP 的 A 口）
//       B18 = b                            （18bit 有符号，落 B 口）
//       P48 = A25 * B18 = p0 + p1 * 2**16  （无交叉项：B 只有单个字段）
//       p0 = a_lo * b ,  p1 = a_hi * b
//       采样：p_lo = signed(P[15:0])
//             p_hi = signed(P[47:16]) + P[15]        ← 借位修正
//   两个乘积必须进"两个不同的累加器"（它们属于两个不同的输出行）：
//       acc2 : 低分量（逻辑行 r，     r = 0..TILE-1）
//       acc  : 高分量（逻辑行 r+TILE）
//   一个 DSP 只能自带一个累加器，另一个落在 fabric 上 —— 这是 PACK=1 的资源代价。
//
// 延迟约定：en 在第 T 拍 -> acc/acc2 在第 T+3 拍更新（3 级流水：输入/打包 -> 乘积 -> 累加）
// 清零约定：clr 优先于 en（同拍时该次 MAC 被丢弃，由上层报 ERR_CODE=6）
//
// 250 MHz 复位策略（2026-10-21）：
//   * a_pack_r / b_r / prod 是纯数据通路，不接复位。它们只会在 en_1/en_2
//     有效时被下游消费；复位期间控制寄存器把整条 MAC 流水线挡住，数据值
//     不会影响累加器。这样 Vivado 不会把复位的 14k 负载合并成一个 LUT
//     去驱动所有 DSP 的 RSTA/RSTB/RSTM（实测那条路径 route 3.3ns）。
//   * 控制寄存器（en_1/clr_1/en_2/clr_2）和累加器仍复位。clr_1/clr_2 的
//     复位值是 1（不是 0），所以复位释放后累加器会先被清两拍，功能等价于
//     原来的同步复位，但复位的扇出只在 PE 内部。
//   * rst_n_pe 是本地复位寄存级，配合 pe_tile 的 tile/row 两级，把全局
//     复位树拆成 tile -> row -> PE -> 本地寄存器 的短网络。
// ============================================================================
`timescale 1ns/1ps

// 配置宏：`NPU_PACK2` 存在 -> 2 MAC/DSP；否则 1 MAC/DSP
// （每个文件都重复这一段，用 ifndef 保护，避免依赖编译顺序）
`ifdef NPU_PACK2
 `define NPU_PACK 1
`endif
`ifndef NPU_PACK
 `define NPU_PACK 0
`endif

module pe #(
    parameter int ACC_W = 32,
    parameter bit PACK  = `NPU_PACK
) (
    input  logic                    clk,
    input  logic                    rst_n,      // 同步复位，低有效
    input  logic [(PACK?2:1)*8-1:0] a_data,     // PACK=0: {a}；PACK=1: {a_hi, a_lo}
    input  logic [7:0]              w_data,
    input  logic                    en,         // 本周期做一次 MAC
    input  logic                    clr,        // 清零累加器
    output logic [ACC_W-1:0]        acc,        // PACK=1 时 = 高分量（逻辑行 r+TILE）
    output logic [ACC_W-1:0]        acc2        // PACK=0 时恒 0；PACK=1 时 = 低分量（逻辑行 r）
);

    // ---- 本地复位寄存级 ---------------------------------------------------
    // keep/dont_touch：防止综合把 1536 个 PE 的复位寄存器合并成一个大扇出
    // 驱动器。INIT=0 保证配置后先处于复位态；外部 rst_n 释放后 1 拍才放行。
    (* keep = "true", dont_touch = "true" *)
    logic rst_n_pe = 1'b0;

    always_ff @(posedge clk)
        rst_n_pe <= rst_n;

    // ---- 第 1 级：输入寄存器 + 打包 ----------------------------------------
    // 纯数据寄存器：不复位（见文件头 250 MHz 复位策略）。
    logic signed [24:0] a_pack_r;
    logic signed [17:0] b_r;
    logic               en_1, clr_1;

    always_ff @(posedge clk) begin
        b_r   <= $signed({{10{w_data[7]}}, w_data});
        if (PACK)
            a_pack_r <= $signed({{17{a_data[7]}},   a_data[7:0]})
                      + ($signed({{9{a_data[15]}},  a_data[15:8]}) <<< 16);
        else
            a_pack_r <= $signed({{17{a_data[7]}},   a_data[7:0]});
    end

    always_ff @(posedge clk) begin
        if (!rst_n_pe) begin
            en_1  <= 1'b0;
            clr_1 <= 1'b1;              // 复位期间/释放后先清累加器
        end else begin
            en_1  <= en;
            clr_1 <= clr;
        end
    end

    // ---- 第 2 级：乘法（DSP48E1 的 25x18）----------------------------------
    // prod 也是纯数据寄存器，不复位：M 寄存器不接 RSTM。
    logic signed [47:0] prod;
    logic               en_2, clr_2;

    always_ff @(posedge clk)
        prod <= a_pack_r * b_r;

    always_ff @(posedge clk) begin
        if (!rst_n_pe) begin
            en_2  <= 1'b0;
            clr_2 <= 1'b1;              // 复位释放后清两拍，替代累加器复位
        end else begin
            en_2  <= en_1;
            clr_2 <= clr_1;
        end
    end

    // ---- 第 3 级：累加 -----------------------------------------------------
    wire signed [15:0] p_lo = prod[15:0];
    wire signed [31:0] p_hi = $signed(prod[47:16]) + {{31{1'b0}}, prod[15]};

    generate
        if (PACK) begin : g_two_mac
            // 两个乘积分属两个不同累加器：高位走 DSP 累加器、低位走 fabric 累加器
            // （两个都写成 fabric 形式，综合器可把 acc 那条链映射回 DSP 的 P 寄存器）
            always_ff @(posedge clk) begin
                if (clr_2) begin
                    acc  <= '0;
                    acc2 <= '0;
                end else if (en_2) begin
                    acc  <= acc  + p_hi;
                    acc2 <= acc2 + {{16{p_lo[15]}}, p_lo};
                end
            end
        end else begin : g_one_mac
            // 单 MAC：直接让综合器推断 DSP48E1 的 MACC（AREG/BREG + MREG + PREG）
            always_ff @(posedge clk) begin
                if (clr_2)       acc <= '0;
                else if (en_2)   acc <= acc + prod[ACC_W-1:0];
            end
            always_ff @(posedge clk) begin
                acc2 <= '0;      // PACK=0 不用第二累加器
            end
        end
    endgenerate

endmodule
