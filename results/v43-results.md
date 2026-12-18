# V4.3 验证与实测记录

## 1. 位流与构建

| 项目 | 结果 |
|---|---|
| 目标器件 | XC7Z100-FFG900-2 |
| 工具链 | Vivado 2026.1 |
| PL 时钟 | FCLK0 166.67 MHz |
| WNS / TNS | +0.002 ns / 0.000 ns |
| WHS / THS | +0.032 ns / 0.000 ns |
| WPWS | +0.062 ns |
| 时序结论 | All user specified timing constraints are met |
| 总片上功耗（估算） | 14.127 W |
| 结温（估算） | 49.8 °C |

资源占用：

| 资源 | 使用量 | 比例 |
|---|---|---|
| Slice LUTs | 172,963 / 277,400 | 62.35% |
| Slice Registers | 159,691 / 554,800 | 28.78% |
| Block RAM Tile | 418 / 755 | 55.36% |
| DSPs | 1,620 / 2,020 | 80.20% |
| Bonded IOB | 71 / 362 | 19.61% |
| BUFGCTRL | 8 / 32 | 25.00% |
| MMCME2_ADV | 2 / 8 | 25.00% |
| PLLE2_ADV | 1 / 8 | 12.50% |

## 2. 发布位流

| 项目 | 值 |
|---|---|
| 文件 | system_wrapper_v43.bit |
| 大小 | 13,102,339 B |
| MD5 | 71d72397f1d9543d5471028200ecde50 |
| SHA256 | e0120eb1495aa8141b016d4ba717cb45d23fb4157d6f30ad59d86497f20dff89 |
| 固件 | MicroBlaze 通用控制/监测固件 v4（baked） |
| QSPI BOOT.BIN DTB 偏移 | 0xD9AFC0 |
| QSPI BOOT.BIN SHA256 | c98a7b3427f5703200b52a0ec6b5a309a212588784c2451e2bb81d050f4af7da |

## 3. QSPI 冷启动验证

- 上电冷启动进入 Linux，串口 921600 登录成功。
- MicroBlaze mailbox：magic 0x4D420003，NPU ID 0x4E505531，心跳约 10 Hz。
- MicroBlaze 描述符测试：type3 QTBL 下发后 ACK 0x600D0001、status 0x5、progress 0、head 1、jobs 1、monitor 0x0。

## 4. 宽通道 CNN 实测与逐位校验

测试配置：QSPI baked 固件 v4，8 张 MNIST 测试图持续循环，`npu_perf.py --stream --interval 0.5` 采样 10 s。

| 指标 | 结果 |
|---|---|
| NPU 有效占用率 | 32.76%～32.78%，平均 32.77% |
| 有效算力 | 0.3356 TOPS |
| PL 时钟 | 166.67 MHz |
| 运行温度 | 59.6 °C |
| MicroBlaze 状态 | 在线，心跳 9.9/s，mst=0，mack=0x00000000，占用率 0.00% |
| 权重加载 | WLOAD groups=10 steps=8088 ok |
| PL DDR3 校验 | AVERIFY words=341248 bad=0 |
| CNN 层哈希 | layer_hash=9/9 |
| FC raw logits | fc_logits_bad=0（8 张图 × 10 类） |
| 预置数据 | 权重 388,224 B，A tile 1,364,992 B |

## 5. MicroBlaze 描述符自检

`tools/out/mb_desc_test.c` 在板上验证通用固件 v4：

- 层表调度：layer 5 → layer 2，ACK 0x600D0002，status 0x5，progress 2。
- type3 QTBL 配置后执行 type2 DMA GEMM（`skip_w=1`）与 type4 host GEMM（A 复用，`W_BASE=56`）。
- 两组输出逐位匹配，第二段 ACK 0x600D0007，progress 7，mailbox 心跳约 10/s，jobs 正常递增，word15 monitor=0x2。
- 最终输出 MB_DESC_TEST_PASS。

## 6. 仿真回归摘要

| 测试脚本 | 覆盖范围 | 结果 |
|---|---|---|
| `tb/run_all.ps1` | PE 与 pe_tile 打包模式、K=1/16/48/49、mask 与负向对照 | 全部 PASS |
| `tb/run_m1.ps1` | 操作数供给 fabric、背压、双缓冲 | 全部 PASS |
| `tb/run_axi.ps1` | AXI4-Lite 外壳、A/W 写入、GEMM 输出与反压 | 全部 PASS |
| `tb/run_im2col_gen.ps1` | 通用 im2col 引擎，多形状/步长/padding | PASS |
| `tb/run_v40.ps1` | 权重缓存分页、cpost、vunit 寄存器 | PASS |
| `tb/run_vunit.ps1` | 向量后处理单元 | PASS |
| `tb/run_v43.ps1` | 流式 A 读、原始 C、drain 路径 requant/ReLU | PASS |

## 7. 图像证据

| 图像 | 内容 |
|---|---|
| `docs/images/board.jpg` | XC7Z100 开发板实物 |
| `docs/images/web-perfmon.jpg` | 网页 PerfMon 实时监测界面 |
| `docs/images/floorplan.png` | Vivado FPGA 布局布线视图 |
| `docs/images/utilization-power.png` | Vivado 资源利用率与功耗报告 |
