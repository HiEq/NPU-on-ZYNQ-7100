# NPU on ZYNQ 7100

面向 Xilinx Zynq-7000 XC7Z100-FFG900-2 的 INT8 GEMM/CNN 加速器，集成 64×48 脉动阵列、PL DDR3 DMA、48 通道硬件重量化/ReLU 与 MicroBlaze 通用控制/监测协处理器。宽通道 MNIST CNN 在 166.67 MHz 板上实测有效占用率 32.77%，有效算力 0.3356 TOPS。

<div align="center">
<img src="docs/images/board.jpg" alt="XC7Z100 开发板" width="860">
</div>

## 关键指标

| 项目 | 配置与实测 |
|---|---|
| 目标器件 | XC7Z100-FFG900-2 |
| 计算阵列 | 64×48 int8 GEMM，3072 MAC/周期 |
| PL 时钟 | FCLK0 166.67 MHz |
| 峰值算力 | 1.024 TOPS（3072 × 2 × 166.67 MHz） |
| 宽通道 CNN 有效占用率 | 32.77%（32.76%～32.78%，10 s 采样） |
| 宽通道 CNN 有效算力 | 0.3356 TOPS |
| 时序 | WNS +0.002 ns，WHS +0.032 ns，约束全部满足 |
| 资源占用 | LUT 62.35%，FF 28.78%，BRAM 55.36%，DSP 80.20% |
| 功耗与结温 | 14.127 W，结温 49.8 °C（Vivado 估算） |
| 持续推理温度 | 约 59.6 °C |

## 架构总览

系统由 PS、PL 与 MicroBlaze 三部分协作：

- **PL 数据面**：64×48 int8 脉动阵列（6 个 16×16 `pe_tile`）、A/W 双缓冲、深度 2048 的 K 维缓冲、8192 step 权重缓存、通用 im2col 引擎、48 通道硬件 requant/ReLU 流水线、256-bit AXI4 DMA 与 `ddrwin` 地址窗口。
- **PS 控制与推理编排**：Arch Linux 通过 AXI4-Lite 访问 NPU 寄存器（基址 0x43C00000）与 MicroBlaze mailbox（基址 0x43C10000）；负责模型/图像预加载、宽通道 CNN 调度、结果校验与性能采样。
- **MicroBlaze 协处理器**：运行通用控制/监测固件 v4（magic 0x4D420003），通过描述符队列与层表完成 NPU 命令接收、层选调度、状态监测与 watchdog；固件已固化进 V4.3 位流并随 QSPI 冷启动上线。

数据流采用 A tile 复用与 W 常驻权重缓存：PS 将全部 8088 step 权重写入片上 W cache，将 8 张图像的 im2col A tile 预置到 PL DDR3；每层每图由 DMA 执行一次 A 装载（`skip_w=1`）与 group0 GEMM/C 写回，随后 PS 直接在常驻 A tile 上触发 group1 与 group2 GEMM，完成 144 通道卷积输出。FC 层由 DMA 以 QCTRL=0 输出 int32 raw logits。

详细数据通路、寄存器与 mailbox 协议见 [docs/architecture.md](docs/architecture.md)。

## 宽通道 CNN 负载

| 层 | 操作与形状 | K | M | 输出组 |
|---|---|---|---|---|
| conv1 | 7×7 s4 p3，1→144，输出 7×7×144 | 56（有效 49 补零到 56） | 49 | 3 × 48 通道 |
| conv2 | 3×3 s1 p1，144→144，输出 7×7×144 | 1296 | 49 | 3 × 48 通道 |
| conv3 | 3×3 s1 p1，144→144，输出 7×7×144 | 1296 | 49 | 3 × 48 通道 |
| GAP + FC | 144→10，int32 raw logits | 144 | 8 张图 | 1 |

模型权重共 8088 step、388,224 B；8 张测试图的 A tile 共 1,364,992 B。量化采用 per-tensor int8 权重与标量 requant 参数，硬件重量化结果与 PC 参考逐位一致。

## 实测性能

测试条件：QSPI 冷启动、baked MicroBlaze v4 在线监测、8 张 MNIST 测试图持续推理循环、`npu_perf.py --stream --interval 0.5` 采样 10 s。

| 指标 | 实测结果 |
|---|---|
| NPU 有效占用率 | 32.76%～32.78%，平均 32.77% |
| 有效算力 | 0.3356 TOPS |
| PL 时钟 | 166.67 MHz |
| 运行温度 | 59.6 °C |
| MicroBlaze 状态 | 在线，心跳 9.9/s，mst=0，mack=0x00000000，占用率 0.00% |
| PL DDR3 A 校验 | AVERIFY words=341248 bad=0 |
| CNN 逐位校验 | layer_hash=9/9，fc_logits_bad=0 |

宽通道模型通过一次 A DMA 后复用同一 A tile 执行 3 个 48 通道输出组，并将权重常驻 W cache，使真实 CNN 端到端占用率接近当前串行装载模型的 1/3 理论占空比上限。峰值 1.024 TOPS 与实测 0.3356 TOPS 的比值同为 32.77%。后续 RTL 在 A DMA 与计算之间引入双缓冲重叠，或提高 A 写带宽，可进一步靠近峰值算力。

### Web PerfMon 实时监测

![Web PerfMon 实时监测界面](docs/images/web-perfmon.jpg)

PS 端 `sw/npu_perf.py --stream` 输出 NPU 占用率、TOPS、MicroBlaze 心跳与队列、CPU/内存以及 XADC 温度/电压；网页端通过 Web Serial 以 921600 波特率连接开发板并绘制 60 s 曲线。详细指标定义与测量方法见 [docs/performance.md](docs/performance.md)。

### 布局布线与资源报告

| FPGA 布局布线 | 资源与功耗报告 |
|---|---|
| ![FPGA 布局布线](docs/images/floorplan.png) | ![资源与功耗报告](docs/images/utilization-power.png) |

## 仓库结构

| 路径 | 内容 |
|---|---|
| `rtl/` | V4.3 NPU RTL：阵列、缓冲、DMA、im2col、requant、ddrwin 与顶层 |
| `mb/` | MicroBlaze 通用控制/监测固件 v4 源码、构建与位流固化脚本 |
| `sw/` | Linux 端 `npu_perf.py` 与 `perfmon.py` 监测工具 |
| `tools/cnn/` | 宽通道 CNN 训练、量化与板端产物生成脚本 |
| `tools/out/` | PS 宽通道 CNN runner、PC 一键脚本、预生成权重/激活与 MB 描述符测试 |
| `tb/` | 自校验 testbench、向量生成脚本与 xsim 运行脚本 |
| `vivado/` | V4.3 工程构建 Tcl、板级 XDC 与 MIG 配置 |
| `scripts/` | Vivado 环境解析与 M0 综合辅助脚本 |
| `constr/` | M0 时钟约束 |
| `docs/` | 架构、性能、复现指南与展示图片 |
| `results/` | V4.3 实测结果与验证记录 |

## 快速开始

### 1. 运行宽通道 CNN 一键脚本

开发板冷启动进入 Linux 后，在 PC 端执行：

```powershell
python -m pip install pyserial numpy
python tools/out/run_wide_cnn_oneclick.py --seconds 20
python tools/out/run_wide_cnn_oneclick.py --stop
```

脚本默认使用 COM3、921600 波特率与 root/root 登录，自动上传权重、激活、描述符与 runner，板端 `gcc` 编译并启动推理，校验 AVERIFY 与 WIDE_VERIFY，随后采样 PerfMon 并释放串口。`--stop` 停止 PS runner，MicroBlaze 通用控制/监测固件保持在线。

### 2. 复现位流与固件

```powershell
$env:FCLK_MHZ = "166.67"
vivado -mode batch -source vivado/npu_build.tcl
powershell -File mb/build_fw.ps1
powershell -File mb/bake_fw.ps1
```

位流构建脚本支持 `FCLK_MHZ`、`ROUTE_DIRECTIVE` 等环境变量；`bake_fw.ps1` 通过 Vivado `updatemem` 将 `mb_fw.elf` 写入实现后的位流，生成的 `system_wrapper_mb.bit` 用于 QSPI BOOT.BIN 打包。

### 3. 运行仿真

```powershell
powershell -ExecutionPolicy Bypass -File tb/run_all.ps1
powershell -ExecutionPolicy Bypass -File tb/run_m1.ps1
powershell -ExecutionPolicy Bypass -File tb/run_axi.ps1
powershell -ExecutionPolicy Bypass -File tb/run_im2col_gen.ps1
powershell -ExecutionPolicy Bypass -File tb/run_v40.ps1
powershell -ExecutionPolicy Bypass -File tb/run_vunit.ps1
powershell -ExecutionPolicy Bypass -File tb/run_v43.ps1
```

完整 QSPI 启动、板端编译、模型重训与寄存器说明见 [docs/reproduce.md](docs/reproduce.md)。

## 验证摘要

- QSPI 冷启动：baked 固件 magic 0x4D420003，NPU ID 0x4E505531，心跳约 10 Hz。
- MicroBlaze 描述符测试：层表调度、type3 QTBL、type2 DMA GEMM 与 type4 host GEMM 全部逐位匹配，输出 MB_DESC_TEST_PASS。
- 宽通道 CNN：AVERIFY words=341248 bad=0，WIDE_VERIFY layer_hash=9/9 fc_logits_bad=0，8 张图 80 个 raw logits 全部逐位一致。
- 仿真回归：M0 阵列、M1 操作数供给、AXI 外壳、im2col、vunit 与 V4.3 流式 A 读/requant 自校验通过。

## 发布版本

V4.3 位流作为 GitHub Release 独立资产发布：`system_wrapper_v43.bit`（13,102,339 B，SHA256 `e0120eb1495aa8141b016d4ba717cb45d23fb4157d6f30ad59d86497f20dff89`）。

[下载 V4.3 Release](https://github.com/HiEq/NPU-on-ZYNQ-7100/releases/tag/v4.3)

## 许可

本项目采用 [MIT License](LICENSE)。
