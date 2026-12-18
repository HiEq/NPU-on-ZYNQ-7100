# ============================================================================
# npu_build.tcl —— NPU-FPGA 的 Zynq 工程/位流脚本（M2 用）
#
# 它做什么：把 M1 fabric + M0 阵列（rtl/npu_axi_top.sv）挂成 PS 的 AXI4-Lite 外设，
#           生成 system.bd -> wrapper -> 综合 -> 实现 -> bitstream -> system.xsa。
#
# Phase 1 只挂 **AXI-Lite**（M_AXI_GP0）。AXI4-HP + DMA 是 Phase 2 的事，
# 到时候在 BD 上加 S_AXI_HP0 和 axi_dma 即可（现在故意不加：先证明正确性）。
#
# 用法（Vivado 的 .bat 包装会吃掉参数里的 '='，所以下面这些开关都不带 '='）：
#   vivado -mode batch -source npu_build.tcl                 # 全流程出 bit
#   cmd /c "set BD_ONLY=1 && vivado -mode batch -source npu_build.tcl"
#        只建 BD 并 dump 接口属性（3 分钟就能确认 AXI 被推断成什么协议）；
#   cmd /c "set ALLOW_TIMING_FAIL=1 && ..."                  # 时序没过也强行出 bit（仅供调试）
#
# 产出（默认在 vivado/npu_proj/ 下）：
#   npu_proj/system.bd、system_wrapper.v、system_wrapper.bit、system.xsa、
#   utilization.rpt、timing.rpt
#
# 板卡配置沿用 FOGCCC2 那份**已在同一块板子上验证过**的 PS7 设置
# （OS-ZYNQ7100 Lite：DDR MT41K256M16、UART0 MIO14-15、SD0 MIO40-45）。
# ============================================================================

# ============ 配置 ============
set PART      "xc7z100ffg900-2"
set PROJ_NAME "npu_z7100"
set SCRIPT_DIR [file dirname [file normalize [info script]]]
set PROJ_DIR   [file normalize [file join $SCRIPT_DIR "npu_proj"]]
set RTL_DIR    [file normalize [file join $SCRIPT_DIR ".." "rtl"]]
set MIG_PRJ    [file normalize [file join $SCRIPT_DIR "pl_ddr3_test" "mig_a_axi.prj"]]

# PL 时钟（FCLK_CLK0）。-2 器件的理论上限是 250 MHz。
# 端到端 DMA 版本默认 200 MHz：NPU/DMA 与 MIG 的 200 MHz ui_clk 同频，时序更稳。
set FCLK_MHZ 200
if {[info exists ::env(FCLK_MHZ)] && $::env(FCLK_MHZ) ne ""} {
    set FCLK_MHZ $::env(FCLK_MHZ)
}

# 线程数必须放在**最前面**才生效（FOGCCC2 踩过的坑：写在综合后面等于没设）
set_param general.maxThreads 20

puts "INFO: RTL dir  = $RTL_DIR"
puts "INFO: Part     = $PART"
puts "INFO: FCLK_CLK0 = $FCLK_MHZ MHz"

# ============ 创建工程 ============
create_project $PROJ_NAME $PROJ_DIR -part $PART -force
puts "INFO: Project created"

# ============ 添加 RTL（全是 SystemVerilog）============
set rtl_files [glob -nocomplain [file join $RTL_DIR "*.sv"]]
if {[llength $rtl_files] == 0} {
    puts "ERROR: no .sv files in $RTL_DIR"
    exit 1
}
add_files -norecurse $rtl_files
puts "INFO: Added [llength $rtl_files] RTL files"

# npu_axi_top 里这些宏只是 pe/pe_tile/m0_top 的**参数默认值**（实例化时都显式传参了），
# 这里仍然定义一遍，免得将来有人改默认值时静默走岔。
set_property verilog_define {NPU_PACK2 NPU_RT=2 NPU_CT=3} [current_fileset]

# 板级约束（DDR3 的 DCI cascade / CFGBVS / bitstream 压缩）
add_files -fileset constrs_1 -norecurse [file join $SCRIPT_DIR "npu_ddr3.xdc"]
puts "INFO: Board XDC added"

# ============ 创建 Block Design ============
create_bd_design "system"
puts "INFO: Creating Block Design..."

# ---- 1. PS7（与 FOGCCC2 同一块板子的已验证配置）----
# APU = 800 MHz 是 XC7Z100-2 的 PS 上限；FCLK0 走独立 IO PLL，800/250 组合
# 已用 tools/check_ps7_clk.tcl 在本机 Vivado 2026.1 验证可被 PS7 IP 接受。
# 注意：位流只配 PL；CPU 运行时频率由启动镜像/FSBL 写 CRL_APB 决定，
# 单换 bitstream 不会自动把现有 Linux 拉到 800 MHz（要重做 boot/FSBL 或运行时改时钟）。
create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 ps7_0
set_property -dict [list \
    CONFIG.PCW_UIPARAM_DDR_PARTNO {MT41K256M16 RE-125} \
    CONFIG.PCW_PRESET_BANK0_VOLTAGE {LVCMOS 3.3V} \
    CONFIG.PCW_PRESET_BANK1_VOLTAGE {LVCMOS 1.8V} \
    CONFIG.PCW_UART0_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_UART0_UART0_IO {MIO 14 .. 15} \
    CONFIG.PCW_UART0_BAUD_RATE {115200} \
    CONFIG.PCW_SD0_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_SD0_SD0_IO {MIO 40 .. 45} \
    CONFIG.PCW_EN_DDR {1} \
    CONFIG.PCW_CRYSTAL_PERIPHERAL_FREQMHZ {33.333333} \
    CONFIG.PCW_APU_PERIPHERAL_FREQMHZ {800.000000} \
    CONFIG.PCW_UIPARAM_DDR_FREQ_MHZ {533.333333} \
    CONFIG.PCW_USE_M_AXI_GP0 {1} \
    CONFIG.PCW_USE_S_AXI_HP0 {0} \
    CONFIG.PCW_EN_CLK0_PORT {1} \
    CONFIG.PCW_EN_RST0_PORT {1} \
    CONFIG.PCW_USE_FABRIC_INTERRUPT {0} \
] [get_bd_cells ps7_0]
set_property -dict [list CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $FCLK_MHZ] [get_bd_cells ps7_0]
puts "INFO: PS7 configured (GP0 only, no HP yet, APU = 800 MHz, FCLK0 = $FCLK_MHZ MHz)"

# ---- 2. AXI Interconnect（PS GP0 -> NPU 寄存器，AXI-Lite，1 主 1 从）----
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 axi_lite_ic
set_property -dict [list \
    CONFIG.NUM_SI {1} \
    CONFIG.NUM_MI {1} \
] [get_bd_cells axi_lite_ic]
puts "INFO: AXI-Lite interconnect created"

# ---- 3. 复位发生器（FCLK0 域）----
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_gen

# ---- 4. NPU 外设（AXI-Lite 寄存器 + AXI4 主口 DMA）----
create_bd_cell -type module -reference npu_axi_top npu_0
# M_AXI 与 S_AXI 同属 s_axi_aclk 时钟域；否则接口频率会默认成 100 MHz
set_property CONFIG.FREQ_HZ 200000000 [get_bd_intf_pins npu_0/M_AXI]
set_property CONFIG.ASSOCIATED_BUSIF {s_axi:m_axi} [get_bd_pins npu_0/s_axi_aclk]
puts "INFO: npu_axi_top instantiated (BD cell name npu_0)"

# ---- 4b. PL DDR3 控制器（MIG，AXI 模式，256bit/ID4）----
if {![file exists $MIG_PRJ]} {
    puts "ERROR: MIG prj not found: $MIG_PRJ"
    exit 1
}
create_bd_cell -type ip -vlnv xilinx.com:ip:mig_7series:4.2 ddr3_0
set_property CONFIG.XML_INPUT_FILE $MIG_PRJ [get_bd_cells ddr3_0]
puts "INFO: MIG (AXI mode) created from $MIG_PRJ"

# ---- 4c. DMA 侧：2 主（NPU DMA + JTAG-AXI）/ 1 从（MIG）----
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 axi_ic_dma
set_property -dict [list \
    CONFIG.NUM_SI {2} \
    CONFIG.NUM_MI {1} \
] [get_bd_cells axi_ic_dma]

# 64bit -> 256bit（V2：给 JTAG 预载用；NPU DMA 本身已是 256bit）
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_dwidth_converter:2.1 dw_0
set_property -dict [list \
    CONFIG.SI_DATA_WIDTH {64} \
    CONFIG.MI_DATA_WIDTH {256} \
    CONFIG.SI_ID_WIDTH {1} \
    CONFIG.ADDR_WIDTH {32} \
] [get_bd_cells dw_0]

# JTAG-AXI：用于把 A/W 预载进 PL DDR3、把 C 读回来（不计入计时区间）
create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag_axi_0
set_property -dict [list \
    CONFIG.PROTOCOL {0} \
    CONFIG.M_AXI_ADDR_WIDTH {32} \
    CONFIG.M_AXI_DATA_WIDTH {64} \
    CONFIG.M_AXI_ID_WIDTH {1} \
] [get_bd_cells jtag_axi_0]

# ui_clk 域复位（MIG 的 ui_clk_sync_rst 是高有效，proc_sys_reset 转成低有效）
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_mig

# ============================================================
# 5. 时钟连接
#   FCLK_CLK0 (200 MHz) : PS GP0 / NPU / AXI-Lite / DMA 互联 SI / JTAG / MIG sys_clk
#   MIG ui_clk (200 MHz) : DMA 互联 MI / dwidth / MIG AXI
# ============================================================
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins axi_lite_ic/ACLK]
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins npu_0/s_axi_aclk]
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins rst_gen/slowest_sync_clk]

# PS7 自己的 AXI 接口时钟必须单独连（FOGCCC2 踩过的坑）
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins ps7_0/M_AXI_GP0_ACLK]

# AXI-Lite 互联每通道时钟
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins axi_lite_ic/S00_ACLK]
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins axi_lite_ic/M00_ACLK]

# DMA 互联的 SI 侧（FCLK 域）
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins axi_ic_dma/ACLK]
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins axi_ic_dma/S00_ACLK]
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins axi_ic_dma/S01_ACLK]
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins jtag_axi_0/aclk]

# MIG：sys_clk_i = FCLK，ui_clk 输出喂 DMA 互联 MI / dwidth / 复位发生器
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins ddr3_0/sys_clk_i]
connect_bd_net [get_bd_pins ddr3_0/ui_clk] [get_bd_pins axi_ic_dma/M00_ACLK]
connect_bd_net [get_bd_pins ps7_0/FCLK_CLK0] [get_bd_pins dw_0/s_axi_aclk]
connect_bd_net [get_bd_pins ddr3_0/ui_clk] [get_bd_pins rst_mig/slowest_sync_clk]
puts "INFO: Clocks connected"

# ============================================================
# 6. 复位连接
#   FCLK 域：rst_gen（PS FCLK_RESET0_N）
#   ui_clk 域：rst_mig（MIG ui_clk_sync_rst + mmcm_locked）
# ============================================================
connect_bd_net [get_bd_pins ps7_0/FCLK_RESET0_N] [get_bd_pins rst_gen/ext_reset_in]
connect_bd_net [get_bd_pins ps7_0/FCLK_RESET0_N] [get_bd_pins ddr3_0/sys_rst]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins axi_lite_ic/ARESETN]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins axi_lite_ic/S00_ARESETN]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins axi_lite_ic/M00_ARESETN]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins npu_0/s_axi_aresetn]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins axi_ic_dma/ARESETN]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins axi_ic_dma/S00_ARESETN]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins axi_ic_dma/S01_ARESETN]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins jtag_axi_0/aresetn]

connect_bd_net [get_bd_pins ddr3_0/ui_clk_sync_rst] [get_bd_pins rst_mig/ext_reset_in]
connect_bd_net [get_bd_pins ddr3_0/mmcm_locked] [get_bd_pins rst_mig/dcm_locked]
connect_bd_net [get_bd_pins rst_mig/peripheral_aresetn] [get_bd_pins axi_ic_dma/M00_ARESETN]
connect_bd_net [get_bd_pins rst_gen/peripheral_aresetn] [get_bd_pins dw_0/s_axi_aresetn]
connect_bd_net [get_bd_pins rst_mig/peripheral_aresetn] [get_bd_pins ddr3_0/aresetn]
puts "INFO: Resets connected"

# ============================================================
# 7. AXI 数据通路
#   PS7 GP0 -> AXI-Lite 互联 -> npu_0/S_AXI
#   npu_0/M_AXI + JTAG-AXI -> DMA 互联 -> dw(64->256) -> MIG S_AXI
# ============================================================
connect_bd_intf_net [get_bd_intf_pins ps7_0/M_AXI_GP0] \
                    [get_bd_intf_pins axi_lite_ic/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_lite_ic/M00_AXI] \
                    [get_bd_intf_pins npu_0/S_AXI]
puts "INFO: AXI-Lite path connected (GP0 -> interconnect -> npu_0)"

connect_bd_intf_net [get_bd_intf_pins npu_0/M_AXI] \
                    [get_bd_intf_pins axi_ic_dma/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins jtag_axi_0/M_AXI] \
                    [get_bd_intf_pins dw_0/S_AXI]
connect_bd_intf_net [get_bd_intf_pins dw_0/M_AXI] \
                    [get_bd_intf_pins axi_ic_dma/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_ic_dma/M00_AXI] \
                    [get_bd_intf_pins ddr3_0/S_AXI]
puts "INFO: DMA path connected (npu 256bit + jtag->dw -> ic -> MIG)"

# DDR3 引脚引到顶层（MIG 自带的 ddr3.xdc 负责 PACKAGE_PIN/IOSTANDARD）
make_bd_intf_pins_external [get_bd_intf_pins ddr3_0/DDR3]
# 端口名用小写 ddr3，与 MIG 生成的约束里的 get_ports {ddr3_*} 对齐
if {[llength [get_bd_intf_ports -quiet -filter {TYPE == ddrx}]] > 0} {
    set_property name ddr3 [get_bd_intf_ports -filter {TYPE == ddrx}]
}
puts "INFO: DDR3 interface exposed"

# ============================================================
# 8. 地址映射
#   NPU 寄存器：0x43C0_0000 (4 KB)
#   PL DDR3    ：0x0000_0000 (1 GiB)
# ============================================================
assign_bd_address

set npu_seg ""
foreach s [get_bd_addr_segs -quiet] {
    set p [get_property PATH $s]
    if {[string match "*/ps7_0/Data*" $p] && [string match "*npu_0*" $p]} {
        set npu_seg $s
        break
    }
}
if {$npu_seg ne ""} {
    set_property offset 0x43C00000 $npu_seg
    set_property range  4K         $npu_seg
    puts "INFO: NPU @ 0x43C00000 (4KB) seg=[get_property PATH $npu_seg]"
} else {
    puts "ERROR: npu_0 address segment not found -- 找不到寄存器段，不能继续"
    exit 1
}

set ddr_segs 0
foreach s [get_bd_addr_segs -quiet] {
    if {[string match "*ddr3_0*" [get_property PATH $s]]} {
        set_property offset 0x00000000 $s
        set_property range  0x40000000 $s
        puts "INFO: DDR3 @ 0x00000000 (1GiB) seg=[get_property PATH $s]"
        incr ddr_segs
    }
}
if {$ddr_segs == 0} {
    puts "ERROR: ddr3_0 address segment not found"
    exit 1
}

# ============================================================
# 9. 验证并保存
# ============================================================
validate_bd_design
save_bd_design
puts "INFO: Block Design validated and saved"

# ============================================================
# BD_ONLY：只建 BD 并把接口推断结果 dump 出来（改完 RTL 属性先跑这个）
# ============================================================
if {[info exists ::env(BD_ONLY)] && $::env(BD_ONLY) ne "" && $::env(BD_ONLY) ne "0"} {
    set dump [file join $SCRIPT_DIR "bd_if_dump.txt"]
    set fh [open $dump w]
    puts $fh "=== BD interface dump (BD_ONLY=1) ==="
    foreach path {npu_0/S_AXI npu_0/M_AXI axi_lite_ic/S00_AXI axi_lite_ic/M00_AXI ps7_0/M_AXI_GP0 axi_ic_dma/S00_AXI axi_ic_dma/S01_AXI axi_ic_dma/M00_AXI dw_0/S_AXI dw_0/M_AXI ddr3_0/S_AXI jtag_axi_0/M_AXI} {
        set pin [get_bd_intf_pins -quiet $path]
        if {$pin eq ""} { puts $fh "--- $path : NOT FOUND"; continue }
        puts $fh "--- $path ---"
        foreach p [lsort [list_property $pin]] {
            if {[catch {set v [get_property $p $pin]} err]} { continue }
            puts $fh "    $p = $v"
        }
    }
    puts $fh ""
    puts $fh "--- all pins of npu_0 ---"
    foreach p [lsort [get_bd_pins -quiet -of_objects [get_bd_cells npu_0]]] {
        puts $fh "    $p"
    }
    close $fh
    puts "INFO: BD_ONLY -> interface dump written to $dump"
    exit 0
}

# 防止 OOC 综合在 Windows 上因路径冒号报错
set_property generate_synth_checkpoint false [get_files system.bd]
set_property source_mgmt_mode All [current_project]
update_compile_order -fileset sources_1

# ============================================================
# 10. Output products + HDL Wrapper
# ============================================================
generate_target all [get_files system.bd]
puts "INFO: Output products generated"

make_wrapper -files [get_files system.bd] -top

set wrapper_file ""
foreach f [get_files -quiet -filter {NAME =~ "*system_wrapper*"}] {
    set wrapper_file $f
    break
}
if {$wrapper_file eq ""} {
    set candidates [glob -nocomplain \
        [file join $PROJ_DIR ${PROJ_NAME}.srcs sources_1 bd system hdl system_wrapper.v] \
        [file join $PROJ_DIR ${PROJ_NAME}.gen sources_1 bd system hdl system_wrapper.v]]
    if {[llength $candidates] > 0} {
        set wrapper_file [lindex $candidates 0]
    }
}
if {$wrapper_file ne ""} {
    add_files -norecurse $wrapper_file
    set_property top system_wrapper [current_fileset]
    puts "INFO: Wrapper set as top: $wrapper_file"
} else {
    puts "ERROR: wrapper file not found"
    exit 1
}
update_compile_order -fileset sources_1

# ============================================================
# 11. 设计摘要
# ============================================================
puts ""
puts "============================================"
puts "  BLOCK DESIGN SUMMARY"
puts "============================================"
foreach c [get_bd_cells] {
    puts "    $c : [get_property VLNV [get_bd_cells $c]]"
}
foreach n [get_bd_intf_nets] {
    set src [get_bd_intf_pins -of_objects $n -filter {DIR == O}]
    set dst [get_bd_intf_pins -of_objects $n -filter {DIR == I}]
    puts "    [lindex $src 0] -> [lindex $dst 0]"
}
foreach s [get_bd_addr_segs] {
    puts "    [get_property PATH $s] @ [get_property OFFSET $s] ([get_property RANGE $s])"
}
puts "============================================"
puts ""

# ============================================================
# 11.5 存储/触发器门限：防止 RAM 被展成触发器
# ============================================================
# 坑（abuf.sv 注释里记过）：把 A 写成 mem[N_BANKS][2*NW] 这种二维打包数组，
# Vivado 不会推断成 BRAM，而是铺成 524288 个触发器，place 直接 FDRE 超限。
# 这里在综合/实现后硬检查；SYNTH_ONLY=1 时先用它确认存储形状，再跑全流程。
proc check_storage_util {rpt} {
    if {![file exists $rpt]} {
        puts "ERROR: utilization report not found: $rpt"
        exit 1
    }
    set fh [open $rpt r]
    set txt [read $fh]
    close $fh

    set bram -1
    set ff -1
    set latches -1
    regexp {Block RAM Tile\s*\|\s*([0-9]+)} $txt -> bram
    regexp {Slice Registers\s*\|\s*([0-9]+)} $txt -> ff
    regexp {Register as Latch\s*\|\s*([0-9]+)} $txt -> latches

    puts "INFO: storage check: Block RAM Tile=$bram  Slice Registers=$ff  Latch=$latches"
    puts "      report = $rpt"

    if {$bram < 40} {
        puts "ERROR: Block RAM Tile = $bram (< 40): A/W/C 很可能被铺成触发器/LUTRAM，不是 BRAM。"
        puts "       检查 abuf.sv / wbuf.sv / cbuf 的每 bank/lane 独立数组和 ram_style=block；"
        puts "       不要用二维打包数组（abuf.sv 的注释里有实测 641332 FF 超限的记录）。"
        exit 1
    }
    if {$ff > 250000} {
        puts "ERROR: Slice Registers = $ff (> 250000): 存储/逻辑被展成触发器，RAM 推断失败。"
        exit 1
    }
    if {$latches > 0} {
        puts "ERROR: Register as Latch = $latches (> 0): 有 latch，检查 always_comb/always_* 的完整赋值。"
        exit 1
    }
    puts "INFO: storage check PASSED"
}

# ============================================================
# 12. 综合 / 实现
# ============================================================
puts "INFO: Starting synthesis..."
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    puts "ERROR: synthesis failed"
    exit 1
}
puts "INFO: Synthesis PASSED"

# ============================================================
# SYNTH_ONLY：只跑综合并出资源报告（改完存储形状先跑这个，2 分钟确认 BRAM 推断）
# ============================================================
if {[info exists ::env(SYNTH_ONLY)] && $::env(SYNTH_ONLY) ne "" && $::env(SYNTH_ONLY) ne "0"} {
    open_run synth_1
    set synth_util [file join [file normalize $PROJ_DIR] utilization_synth.rpt]
    report_utilization -file $synth_util
    check_storage_util $synth_util
    puts "INFO: SYNTH_ONLY -> utilization_synth.rpt"
    exit 0
}

# ---- 实现策略：时序驱动（250 MHz 只差一点，用满默认流程没调的优化空间）----
# opt Explore + place ExtraTimingOpt + phys_opt AggressiveExplore +
# route AggressiveExplore + post-route phys_opt，专门压 setup/hold。
# 这些是策略，不是时序例外：约束一条没改，时钟仍是 FCLK_CLK0 的 250 MHz。
if {[llength [get_runs -quiet impl_1]] == 0} {
    puts "ERROR: impl_1 run not found"
    exit 1
}
set_property STEPS.OPT_DESIGN.ARGS.DIRECTIVE            Explore             [get_runs impl_1]
set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE          ExtraTimingOpt      [get_runs impl_1]
set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED           true                [get_runs impl_1]
set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE       AggressiveExplore   [get_runs impl_1]
# Route 用 Default：AggressiveExplore 在 76% DSP 的拥塞下会长时间 rip-up/reroute
# （2026-10-21 实测卡在 Phase 5.2，60k overlaps），Default 虽然慢但能收敛。
# 需要时用环境变量 ROUTE_DIRECTIVE 覆盖。
set route_directive "Default"
if {[info exists ::env(ROUTE_DIRECTIVE)] && $::env(ROUTE_DIRECTIVE) ne ""} {
    set route_directive $::env(ROUTE_DIRECTIVE)
}
set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE          $route_directive    [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true               [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore [get_runs impl_1]
puts "INFO: impl_1: opt=Explore place=ExtraTimingOpt phys_opt=AggressiveExplore route=$route_directive post_route_phys_opt=AggressiveExplore"

puts "INFO: Starting implementation..."
launch_runs impl_1 -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    puts "ERROR: implementation failed"
    exit 1
}
puts "INFO: Implementation PASSED"

# ============================================================
# 13. 时序 + 资源报告
# ============================================================
open_run impl_1

# 先确认 Vivado 认到的 PL 时钟就是我们要的那个（证据，不假设）
foreach c [get_clocks -quiet] {
    if {[catch {set per [get_property PERIOD $c]} err]} { continue }
    puts "INFO: clock $c period = $per ns ([expr {1000.0/$per}] MHz)"
}

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "INFO: post-route WNS = $wns ns, WHS = $whs ns"

report_utilization    -file [file join [file normalize $PROJ_DIR] utilization.rpt]
report_timing_summary -file [file join [file normalize $PROJ_DIR] timing.rpt]

# 存储形状门限：BRAM 不能被展成触发器（见 check_storage_util）
check_storage_util [file join [file normalize $PROJ_DIR] utilization.rpt]

set allow_timing_fail 0
if {[info exists ::env(ALLOW_TIMING_FAIL)] && $::env(ALLOW_TIMING_FAIL) ne "" && $::env(ALLOW_TIMING_FAIL) ne "0"} {
    set allow_timing_fail 1
}

# Hold 也必须过：WNS 过了但 WHS 负，位流在板上仍可能随机出错。
if {$whs < 0} {
    puts "ERROR: HOLD VIOLATION, WHS = $whs ns"
    if {!$allow_timing_fail} {
        puts "ERROR: hold 没过就不出位流（要强行出请设 ALLOW_TIMING_FAIL=1）。先看 timing.rpt 的最差 hold 路径。"
        exit 1
    }
    puts "WARNING: ALLOW_TIMING_FAIL=1 -> hold violation ignored (debug only)"
}

if {$wns < 0} {
    puts "WARNING: TIMING VIOLATION, WNS = $wns ns"
    if {!$allow_timing_fail} {
        puts "ERROR: 时序没过就不出位流（要强行出请设 ALLOW_TIMING_FAIL=1）。先看 timing.rpt 的最差路径。"
        exit 1
    }
    puts "WARNING: ALLOW_TIMING_FAIL=1 -> 仍然出位流（这份 bit 只能用于调试，别当结果）"
} else {
    puts "INFO: Timing MET, WNS = $wns ns"
}

# ============================================================
# 14. 位流 + 硬件导出
# ============================================================
puts "INFO: Generating bitstream..."
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    puts "ERROR: write_bitstream failed"
    exit 1
}

write_hw_platform -fixed -include_bit -force \
    [file join [file normalize $PROJ_DIR] "system.xsa"]

set bit_file [file join $PROJ_DIR ${PROJ_NAME}.runs impl_1 system_wrapper.bit]
puts ""
puts "============================================"
puts "  BUILD COMPLETE"
puts "============================================"
puts "  Block Design : [file join $PROJ_DIR ${PROJ_NAME}.srcs sources_1 bd system system.bd]"
puts "  Bitstream    : $bit_file"
puts "  Hardware     : [file join $PROJ_DIR system.xsa]"
puts "  Utilization  : [file join $PROJ_DIR utilization.rpt]"
puts "  Timing       : [file join $PROJ_DIR timing.rpt]"
puts "  Register base: 0x43C00000 (see docs/m2-plan.md for the map)"
puts "============================================"
