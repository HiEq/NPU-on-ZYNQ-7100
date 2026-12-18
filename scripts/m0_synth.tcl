# ============================================================================
# m0_synth.tcl —— M0 综合/实现脚本（Vivado 非工程模式）
#
# 用法（注意：本机 Vivado 的 .bat 包装会吃掉命令行里的 '='，
#       所以参数都用 '=' 分开传，宏定义在脚本内部拼装）：
#
#   vivado -mode batch -source scripts/m0_synth.tcl -tclargs <pack01> <rt> <ct> <mode> <period_ns>
#
#   例：单 tile、2 MAC/DSP、300 MHz，只综合：
#     vivado -mode batch -source scripts/m0_synth.tcl -tclargs 1 1 1 synth 3.333
#   例：整阵列 2x3 tile、2 MAC/DSP、300 MHz，综合+布局布线：
#     vivado -mode batch -source scripts/m0_synth.tcl -tclargs 1 2 3 impl 3.333
#
# 报告输出到 reports/ ：util_*.rpt / timing_*.rpt
# ============================================================================

set script_dir [file dirname [file normalize [info script]]]
set root       [file normalize [file join $script_dir ..]]
set rtl_dir    [file join $root rtl]
set out_dir    [file join $root reports]
file mkdir $out_dir

# 线程数：本机 i9-13900H = 20 逻辑处理器，满线程跑（综合/实现/仿真编译都吃这个参数）
set_param general.maxThreads 20
puts "### general.maxThreads = [get_param general.maxThreads]"

if {[llength $argv] != 5} {
    puts "ERROR: 需要 5 个参数: <pack01> <rt> <ct> <synth|impl> <period_ns>"
    exit 1
}
set pack   [lindex $argv 0]
set rt     [lindex $argv 1]
set ct     [lindex $argv 2]
set mode   [lindex $argv 3]
set period [lindex $argv 4]

set tag "p${pack}_r${rt}c${ct}"
puts "### M0 job: tag=$tag mode=$mode period=$period ns ($rt x $ct tiles)"

# ---- 源文件 -----------------------------------------------------------------
read_verilog -sv [file join $rtl_dir pe.sv] \
                 [file join $rtl_dir pe_tile.sv] \
                 [file join $rtl_dir m0_top.sv]

# ---- 宏定义（在 tcl 内部拼装，避免命令行 '=' 问题）--------------------------
set defs [list "NPU_RT=$rt" "NPU_CT=$ct"]
if {$pack == 1} { lappend defs "NPU_PACK=1" }
puts "### verilog_define = $defs"

synth_design -top m0_top -part xc7z100ffg900-2 -mode out_of_context -verilog_define $defs

# ---- 时钟（与 constr/m0_clocks.xdc 等价，周期由参数决定）--------------------
set half [expr {$period / 2.0}]
create_clock -name pl_clk -period $period -waveform "0.000 $half" [get_ports pl_clk]
set_clock_uncertainty 0.050 [get_clocks pl_clk]

report_utilization      -file [file join $out_dir "util_${tag}_${mode}.rpt"]
report_timing_summary   -file [file join $out_dir "timing_${tag}_${mode}_synth.rpt"]
report_clocks           -file [file join $out_dir "clocks_${tag}_${mode}.rpt"]

if {$mode eq "impl"} {
    opt_design
    place_design
    route_design
    report_utilization    -file [file join $out_dir "util_${tag}_impl.rpt"]
    report_timing_summary -file [file join $out_dir "timing_${tag}_impl.rpt"]
    report_route_status   -file [file join $out_dir "route_${tag}_impl.rpt"]
    write_checkpoint -force [file join $out_dir "m0_${tag}.dcp"]
}

# ---- 关键数字回显（方便脚本抓取）-------------------------------------------
set wns "n/a"
set timing_file [file join $out_dir "timing_${tag}_${mode}_synth.rpt"]
if {$mode eq "impl"} { set timing_file [file join $out_dir "timing_${tag}_impl.rpt"] }
if {[file exists $timing_file]} {
    set fh [open $timing_file r]
    set content [read $fh]
    close $fh
    # "Design Timing Summary" 的表头下面还有一行全是 '-'，必须跳过它再抓数字
    # （第一版写成 \s*-*([-0-9.]+) 会把那一行抓成 "-"，实测就打印了 WNS=-）
    if {[regexp {WNS\(ns\)[^\n]*\n[^\n]*\n\s*(-?[0-9]+\.[0-9]+)} $content -> wns]} {}
}
puts "### M0 RESULT tag=$tag mode=$mode period=$period WNS=$wns"

puts "### M0 job done: $tag"
