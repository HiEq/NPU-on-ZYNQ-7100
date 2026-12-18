# 复现指南

## 1. 环境要求

| 组件 | 版本/路径 |
|---|---|
| Vivado / Vitis | 2026.1（含 `vivado`、`xvlog`、`xelab`、`xsim`、`updatemem`、MicroBlaze GNU 工具链） |
| Python（PC） | 3.10+，依赖 `numpy`、`torch`、`pyserial` |
| 开发板 | XC7Z100-FFG900-2，Arch Linux ARM，串口 921600 8N1（脚本默认 COM3，root/root） |

Vivado 路径可通过 `tb/run_*.ps1 -VivadoBin <dir>`、`scripts/vivado.local.ps1`（参考 `scripts/vivado.local.example.ps1`）或环境变量 `VIVADO_BIN` 指定。

## 2. 构建位流与 MicroBlaze 固件

在仓库根目录执行：

```powershell
$env:FCLK_MHZ = "166.67"
vivado -mode batch -source vivado/npu_build.tcl
powershell -File mb/build_fw.ps1
powershell -File mb/bake_fw.ps1
```

- `vivado/npu_build.tcl` 读取 `rtl/*.sv`、`vivado/npu_ddr3.xdc` 与 `vivado/pl_ddr3_test/mig_a_axi.prj`，构建 PS7 + AXI-Lite + NPU + MIG + 256-bit DMA + JTAG-AXI 的 Block Design，完成综合、实现、时序/资源报告与写位流。默认输出位于 `vivado/npu_proj/npu_z7100.runs/impl_1/system_wrapper.bit`。
- `mb/build_fw.ps1` 编译 `mb/start.S` 与 `mb/mb_fw.c`，生成 `mb/mb_fw.elf` 与 `mb/mb_fw.bin`；默认使用 `D:\AMDDesignTools\2026.1\gnu\microblaze\nt\bin`，可通过 `-Gnu` 指定其他工具链路径。
- `mb/bake_fw.ps1` 调用 `updatemem` 将 `mb/mb_fw.elf` 写入实现后的位流，输出 `vivado/npu_proj/npu_z7100.runs/impl_1/system_wrapper_mb.bit`；可通过 `-VivadoBin`、`-BitIn`、`-BitOut` 覆盖路径。

### 2.1 打包 QSPI BOOT.BIN

QSPI 启动镜像由 FSBL、U-Boot、Linux DTB 与固化后的位流组成。V4.3 baked 位流为 13,102,339 B，对应 BOOT.BIN 内 DTB 偏移为 0xD9AFC0；U-Boot `bootcmd` 中的 `sf read` 偏移需与该布局一致：

```text
sf read 0x01f00000 0xD9AFC0 0x4944
```

将 FLASH 的 0x01F00000 作为 DTB 加载地址，生成 BOOT.BIN 后可通过 U-Boot `loadx`/`sf update` 或 JTAG `program_flash` 写入 QSPI。V4.3 镜像冷启动后，PS 运行 Linux，MicroBlaze 固件心跳约 10 Hz，NPU ID 为 0x4E505531，mailbox magic 为 0x4D420003。

## 3. 板端部署与宽通道 CNN 一键运行

### 3.1 PC 端一键脚本

板卡启动并进入 Linux 登录界面后，在 PC 端执行：

```powershell
python -m pip install pyserial numpy
python tools/out/run_wide_cnn_oneclick.py --seconds 20
python tools/out/run_wide_cnn_oneclick.py --stop
```

脚本流程：

1. 检查 `tools/cnn/out_wide/quant.npz`、`tools/out/wide_weights.bin`、`tools/out/wide_activations.bin` 与 `tools/out/wide_plan.h`，产物齐全时直接使用，需要时自动重建；
2. 串口自动登录 COM3（921600，root/root），关闭回显并 gzip+base64 上传权重、激活、描述符头文件与 `tools/out/npu_wide_run.c`；
3. 板端执行 `gcc -O2 -Wall -o /tmp/npu_wide_run /tmp/npu_wide_run.c`，后台启动推理并等待日志；
4. 校验 AVERIFY words=341248 bad=0 与 WIDE_VERIFY layer_hash=9/9 fc_logits_bad=0；
5. 通过 `/usr/local/bin/npu_perf.py --stream --interval 0.5` 采样指定时长，输出占用率、TOPS、MicroBlaze 心跳与温度；
6. 释放 COM3，后续可通过网页 PerfMon 或其他串口工具观察实时数据。

`--stop` 停止 PS 侧 `/tmp/npu_wide_run`，MicroBlaze 通用控制/监测固件保持在线。

### 3.2 板端手动运行与监测

将产物上传到板端 `/tmp` 后手动执行：

```bash
cd /tmp && gcc -O2 -Wall -o npu_wide_run npu_wide_run.c
./npu_wide_run
```

监测命令：

```bash
python3 /usr/local/bin/npu_perf.py --stream --interval 0.5
/usr/local/bin/perfmon --dump 2
/usr/local/bin/perfmon --dump 3
/usr/local/bin/perfmon --dump 4
```

`sw/npu_perf.py` 与 `sw/perfmon.py` 通过 `/dev/mem` 读取 NPU 性能计数器、MicroBlaze mailbox、PS-XADC 与 SLCR；XADC 采样采用“清空 DFIFO → 写命令 → 等待转换 → 清空旧值 → 重写命令 → 读取结果”的双转换序列，确保通道与数值对应。

### 3.3 MicroBlaze 描述符自检

`tools/out/mb_desc_test.c` 用于验证通用固件 v4 的层表调度、QTBL 配置、DMA GEMM 与 host GEMM A 复用。板端编译并运行后，成功输出包含 MB_DESC_TEST_PASS，mailbox ACK 为 0x600D0002/0x600D0007 等序列，细节可参考 `docs/architecture.md` 的 mailbox 布局。

## 4. 模型重训与板端产物生成

宽通道 CNN 训练与量化：

```powershell
python tools/cnn/train_wide.py --epochs 5 --train-n 24000 --threads 8 --outdir tools/cnn/out_wide
python tools/cnn/prepare_wide_plan.py
```

- `train_wide.py` 读取 MNIST 原始文件，期望路径为 `tools/out/mnist_data/MNIST/raw/train-images-idx3-ubyte.gz` 等四个文件；可自行下载 MNIST 并放置到该目录。
- 训练输出 `quant.npz` 与 `model.pt`，脚本同时打印 float 精度与 PTQ int8 前 200 张测试图精度。
- `prepare_wide_plan.py` 生成 `tools/out/wide_weights.bin`（8088 step 权重）、`tools/out/wide_activations.bin`（8 图 A tile，含 FC）与 `tools/out/wide_plan.h`（描述符、QTBL、期望 logits 与层哈希）。

仓库已包含 `tools/cnn/out_wide/quant.npz` 及预生成的 `tools/out/wide_weights.bin`、`tools/out/wide_activations.bin`、`tools/out/wide_plan.h`，可直接运行一键脚本。

## 5. 仿真回归

```powershell
powershell -ExecutionPolicy Bypass -File tb/run_all.ps1
powershell -ExecutionPolicy Bypass -File tb/run_m1.ps1
powershell -ExecutionPolicy Bypass -File tb/run_axi.ps1
powershell -ExecutionPolicy Bypass -File tb/run_im2col_gen.ps1
powershell -ExecutionPolicy Bypass -File tb/run_v40.ps1
powershell -ExecutionPolicy Bypass -File tb/run_vunit.ps1
powershell -ExecutionPolicy Bypass -File tb/run_v43.ps1
```

各脚本使用 Vivado xsim 编译并运行对应自校验 testbench，通过 `TB_RESULT`、`PASS` 或脚本退出码判断结果。`tb/run_v43.ps1` 覆盖 V4.3 流式 A 读（ASTRM/ASTRD）、原始 C 输出与 drain 路径硬件 requant。

## 6. 排查参考

| 现象 | 检查项 |
|---|---|
| 一键脚本串口等待超时 | 确认 COM3 处于空闲状态，波特率 921600，板卡已进入 shell |
| mailbox 心跳为 0 | 确认使用 V4.3 baked 位流启动；`npu_perf.py` 中 magic 期望 0x4D420003 |
| AVERIFY bad>0 | 确认 `npu_wide_preload` 已先完成 PL DDR3 写入，并检查 `ddrwin` 基址设置 |
| WIDE_VERIFY 哈希失配 | 确认 `wide_weights.bin`、`wide_activations.bin` 与 `wide_plan.h` 来自同一份 `quant.npz` |
| 仿真脚本的 Vivado 路径定位 | 使用 `scripts/vivado.local.ps1` 或环境变量 `VIVADO_BIN` 指定 Vivado 安装目录 |
