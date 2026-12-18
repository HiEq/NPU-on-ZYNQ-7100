# 性能实测与分析

## 1. 测试平台与条件

| 项目 | 配置 |
|---|---|
| 器件 | XC7Z100-FFG900-2 |
| 工具链 | Vivado/Vitis 2026.1 |
| PL 时钟 | FCLK0 166.67 MHz |
| PS 系统 | Arch Linux ARM 6.18.10，双核 Cortex-A9 @800 MHz |
| 控制固件 | QSPI baked MicroBlaze 通用控制/监测固件 v4 |
| 采样工具 | `sw/npu_perf.py --stream --interval 0.5` |
| 推理负载 | 宽通道 MNIST CNN，8 张测试图持续循环 |
| 采样时长 | 10 s（约 20 个样本） |

## 2. 宽通道 CNN 实测结果

| 指标 | 实测值 | 说明 |
|---|---|---|
| NPU 有效占用率 | 32.76%～32.78%，平均 32.77% | ΔPERF_MAC / ΔPERF_CYCLE |
| 有效算力 | 0.3356 TOPS | 2 × ΔPERF_OP / Δt |
| PL 时钟 | 166.67 MHz | FCLK0 实测 |
| 运行温度 | 59.6 °C | XADC 芯片温度 |
| MicroBlaze 心跳 | 9.9/s | 固件 v4 的 10 Hz 存活 tick |
| MicroBlaze 状态 | mst=0，mo=1，mack=0x00000000 | 在线监测，空闲循环 |
| A tile 回读校验 | AVERIFY words=341248 bad=0 | ddrwin 逐字校验 PL DDR3 |
| CNN 输出校验 | layer_hash=9/9，fc_logits_bad=0 | 3 层×3 组哈希与 80 个 raw logits 逐位一致 |

## 3. 性能模型

### 3.1 峰值与占用率

64×48 阵列每周期执行 3072 次 int8 MAC，对应 6144 次整数运算。166.67 MHz 下的理论峰值：

- 峰值算力 = 3072 × 2 × 166.67 MHz = 1.024 TOPS。
- 实测有效算力 0.3356 TOPS 对应峰值利用率 0.3356 / 1.024 = 32.77%，与硬件计数器给出的有效 MAC 周期占比 32.77% 一致。

### 3.2 端到端占空比来源

V4.3 数据通路中，每个卷积层每张图的执行分为串行的 A DMA 装载与 GEMM 计算：

- A tile 为 64 行 × K 字节，按 256-bit 搬运等价于约 2K 拍的 DMA 装载。
- 阵列计算活跃时间约为 K 拍（每周期处理一个 k 字节步）。
- 单组输出在装载与计算串行执行时的占空比上限约为 1/3。

宽通道模型采用两项结构化优化：

1. **A tile 复用**：同一 A tile 依次执行 3 个 48 通道输出组，一次装载对应 3 次 GEMM。
2. **W cache 常驻**：全部 8088 step 权重一次性写入片上权重缓存，后续 GEMM 通过 `skip_w=1` 复用权重，DMA 负责搬运 A 与 C。

由此，真实 CNN 端到端有效占用率达到 32.77%，贴近 1/3 的层级模型上限；单次 GEMM 内部的有效 MAC 占比仍可达到 70%～89%（随 K 与固定开销占比变化）。

### 3.3 演进对比

| 执行方式 | 有效占用率 | 有效算力 | 特征 |
|---|---|---|---|
| MB 以 AXI-Lite 逐层驱动 48 通道 MNIST CNN | 0.028% | 0.0003 TOPS | MB 逐字节搬运 im2col/A/C，GEMM 活跃周期占比有限 |
| PS 以 AXI-Lite 驱动 out48 CNN | 约 0.1% | — | PS 寄存器搬运构成主要开销 |
| PS + PL DDR3 DMA + 宽通道 CNN + A 复用 + W 常驻 | 32.77% | 0.3356 TOPS | 256-bit DMA、权重常驻、3 输出组 A 复用，接近 1/3 上限 |

对比表明，算力瓶颈来自 A 装载带宽与串行搬运比例。后续 RTL 可在 A DMA 与阵列计算之间加入双缓冲重叠，或提高 A 写端口带宽，把端到端有效占用率推向 50% 以上。

## 4. 资源、时序与功耗

V4.3 位流在 Vivado 2026.1 下完成综合、实现与写位流，post-route physopt 结果：

| 项目 | 结果 |
|---|---|
| WNS | +0.002 ns |
| TNS | 0.000 ns |
| WHS | +0.032 ns |
| THS | 0.000 ns |
| WPWS | +0.062 ns |
| 时序约束 | All user specified timing constraints are met |

| 资源 | 使用量 | 占 XC7Z100 比例 |
|---|---|---|
| Slice LUTs | 172,963 / 277,400 | 62.35% |
| Slice Registers | 159,691 / 554,800 | 28.78% |
| Block RAM Tile | 418 / 755 | 55.36% |
| DSPs | 1,620 / 2,020 | 80.20% |
| Bonded IOB | 71 / 362 | 19.61% |
| BUFGCTRL | 8 / 32 | 25.00% |
| MMCME2_ADV | 2 / 8 | 25.00% |
| PLLE2_ADV | 1 / 8 | 12.50% |

Vivado 功耗报告估算总片上功耗 14.127 W，结温 49.8 °C；持续宽通道 CNN 推理时 XADC 实测芯片温度约 59.6 °C，供电监测值处于正常范围（VCCINT 约 0.99 V，VCCAUX 约 1.82 V，VCCBRAM 约 1.00 V）。

## 5. 其他实测基准

- K=2048、W 常驻（`skip_w=1`）条件下，单次手动 GEMM 的 `RUN_CYC≈2302`，DMA 端到端 `DMA_CYC≈9258`（166.67 MHz 域），说明 DMA 端到端时间约为计算时间的 4 倍，与 1/3 层级占空比模型吻合。
- 综合 QSPI 冷启动与宽通道 CNN 一键脚本实测：`mb_hb=9.9/s`、`mo=1`、`mst=0`，MicroBlaze 在线且保持空闲，NPU 占用率 32.77%，TOPS 0.3356，温度 59.6 °C。
- MicroBlaze 描述符自检覆盖层表调度（layer 5→2）、type3 QTBL、type2 DMA GEMM（`skip_w=1`）与 type4 host GEMM（A 复用），全部输出逐位匹配并打印 MB_DESC_TEST_PASS。
