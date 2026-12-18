# M0 时钟约束（工程/GUI 模式使用）
#
# scripts/m0_synth.tcl 在 batch 模式下用
#     create_clock -name pl_clk -period <tclargs 传入> -waveform {...} [get_ports pl_clk]
# 建立同一个时钟，因此这里有意的只有这一份"默认目标"：
#     M0 目标 = 300 MHz；回落顺序 300 -> 250 -> 200 -> 175 -> 150
# 改频率时改 -period 即可：300MHz=3.333 / 250MHz=4.000 / 200MHz=5.000 / 150MHz=6.667

create_clock -name pl_clk -period 3.333 -waveform {0.000 1.667} [get_ports pl_clk]
set_clock_uncertainty 0.050 [get_clocks pl_clk]
set_input_jitter pl_clk 0.020
