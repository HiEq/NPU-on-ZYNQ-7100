# 架构说明

## 1. 系统边界

| 模块 | 职责 |
|---|---|
| PS（双核 Cortex-A9，Arch Linux） | 模型与图像预加载、推理编排、结果校验、寄存器访问与性能采样 |
| PL 数据面 | 64×48 int8 GEMM、A/W 缓冲、im2col、硬件 requant/ReLU、PL DDR3 DMA 与 `ddrwin` |
| MicroBlaze | 通用控制/监测协处理器：mailbox 命令接收、描述符队列执行、层表调度、NPU 状态监测与 watchdog |
| PL DDR3（MIG，AXI 模式） | 存放 A tile、W 源数据与 C 写回缓冲区 |

PS 与 PL 之间通过 AXI4-Lite 控制通路连接：NPU 寄存器窗口位于 0x43C00000，MicroBlaze mailbox 位于 0x43C10000。DMA 使用 256-bit AXI4 主口访问 MIG 管理的 PL DDR3，PS 可通过 `ddrwin` 窗口预置与回读 PL DDR3 内容。MicroBlaze 固件固化在 V4.3 位流中，QSPI 冷启动后即处于在线监测状态。

## 2. NPU 数据面

### 2.1 阵列与缓冲

- 计算阵列由 6 个 `pe_tile`（16×16）组成：2 个行 tile × 3 个列 tile，共 64×48 个 int8 MAC，单周期完成 3072 次 MAC。
- `pe` 采用 2 MAC/DSP48E1 的打包结构；INT8 乘法配合 32 位定点累加，支持 K 维循环内累加与 drain 写回。
- `abuf` 为 A 操作数双口缓冲，按 bank 组织并以 ping-pong 页支持 DMA 装载与阵列读取；V4.3 的 `K_BYTES=2048` 覆盖最大 K 深度。
- `wbuf` 为 W 权重缓存，4 页 × 2048 step 共 8192 step，每 step 48 字节，总容量 393,216 B；支持 `R_W_BASE` 基址与 `skip_w` 常驻模式。
- `im2col_gen` 内置 8 KB 图像缓冲与 32 KB A 缓冲，支持任意 H/W/C、R/S、stride 与 padding；V4.3 增加 `ASTRM/ASTRD` 32-bit 流式 A 读回寄存器，PS 可高速搬移 im2col 输出。

### 2.2 计算与后处理流水线

1. A 流以 `[woff][m]` 布局按 256-bit beat 写入 `abuf`，每个 beat 覆盖同一 woff 的 4 个连续输出行。
2. W 流按行主序 k×48 布局写入 `wbuf`；`R_W_BASE` 选择当前输出组的权重起始 step。
3. `operand_feeder` 按 k 顺序向阵列广播 A 与 W，阵列输出 64×48 的 int32 累加结果。
4. V4.3 在 drain 路径集成 16 lane 并行 requant 流水线：按输出通道读取 `Q_TBL` 中的 `mul` 与 `add`，完成乘加、饱和与可选 ReLU，再把 int8 结果写回 C 缓冲。`QCTRL[0]` 使能重量化，`QCTRL[1]` 使能 ReLU；移位固定为 22 位。
5. C 缓冲同时支持 AXI4-Lite 主机读取与 DMA 写回 DDR3，DMA 以 drain 顺序写回并在主机侧按行主序映射。

### 2.3 DMA 与 ddrwin

`npu_dma.sv` 集成 AXI4 256-bit 主控 DMA，一次 GO 依次执行 LOAD_A → LOAD_W → RUN → STORE_C。控制寄存器支持：

- `DMA_CTRL[0]` 启动传输；
- `DMA_CTRL[1]` 即 `skip_w`，跳过 W 装载以复用常驻 W cache；
- `DMA_A/DMA_W/DMA_C` 设置三块数据在 PL DDR3 中的字节基址；
- `DMA_STATUS` 提供 busy、done、error 与内部状态；`DMA_CYC` 与 `DMA_CALC` 分别记录端到端周期与计算周期。

`ddrwin.sv` 提供 PS 访问 PL DDR3 的寄存器窗口：写入基址后，通过 `WIN_DATA` 自增读写 32 位字，适合一次性预置权重、激活与回读校验结果。宽通道 CNN 预置阶段通过该窗口完成 1,364,992 B A tile 写入，回读校验结果为 AVERIFY words=341248 bad=0。

## 3. 寄存器摘要（基址 0x43C00000）

| 偏移 | 名称 | 功能 |
|---|---|---|
| 0x000 | R_ID | 器件 ID（RO），V4.3 为 0x4E505531 |
| 0x004 | R_CTRL | [0] 启动一次手动 GEMM |
| 0x008 | R_STATUS | [0] busy，[1] done，异常位位于高位 |
| 0x00C | R_K | GEMM 的 K 值（字节，8 的倍数，最大 2048） |
| 0x038 | R_QCTRL | [0] requant 使能，[1] ReLU 使能 |
| 0x03C–0x0FC | im2col 窗口 | 形状、步长、padding、基址、图像缓冲与 A 缓冲访问 |
| 0x040–0x058 | DMA 窗口 | 控制、状态、A/W/C 基址、DMA_CYC、DMA_CALC |
| 0x05C | R_W_BASE | W cache 基址 step |
| 0x060 | R_CPOST | 旧版后处理控制，[0] ReLU，[5:1] 移位 |
| 0x064 | R_W_CACHE | W cache 总 step 数（RO，8192） |
| 0x100–0x12C | A/W/C 主机窗口 | 页、行、偏移、数据与自动递增读 |
| 0x130/0x134 | ASTRM/ASTRD | 流式 A 读地址与自动递增数据寄存器 |
| 0x140–0x14C | PERF 计数器 | 自由运行周期、有效 MAC 周期、64 位累计 MAC 操作数 |
| 0x200–0x37F | Q_TBL | 48 通道 × 8 B：每通道依次为 18-bit 有符号 mul 与 32-bit add |

## 4. MicroBlaze 通用控制/监测固件 v4

固件源码位于 `mb/mb_fw.c`，采用裸机编译（`mb/start.S` 提供入口，`mb/build_fw.ps1` 生成 ELF/BIN），`mb/bake_fw.ps1` 通过 Vivado `updatemem` 写入实现后的位流。

### 4.1 Mailbox 布局（基址 0x43C10000）

| word | 方向 | 含义 |
|---|---|---|
| 0 | PS → MB | doorbell：0x00010001 执行队列，0x00010002 软复位 |
| 1 | MB → PS | ACK：0x600D0000 与最后执行的层/描述符及异常计数 |
| 2 | MB → PS | 心跳：基于 PERF_CYCLE 的 10 Hz 软件存活 tick |
| 3 | MB → PS | telemetry：ID 低 16 位与 watchdog 异常计数 |
| 4 | MB → PS | 当前层 ID（层模式）或描述符进度（扁平模式） |
| 5 | MB → PS | 最近一次 DMA_CYC |
| 6 | MB → PS | magic 0x4D420003 |
| 7 | MB → PS | NPU ID |
| 8/9 | MB → PS | 队列 head 与 tail |
| 10 | MB → PS | 状态位：run/error/done |
| 11/12 | MB → PS | MB busy 周期与总周期（FCLK0 域） |
| 13 | MB → PS | 完成作业数 |
| 14 | PS → MB | 层表条目数；为 0 时使用扁平描述符队列 |
| 15 | MB → PS | NPU 监测字：STATUS、STALL 低 8 位与异常标志 |
| 16–911 | 双方 | 最多 112 条描述符，每条 8 word |
| 912–927 | 双方 | 最多 16 项层表：start_desc[7:0] \| count[15:8] \| layer_id[31:16] |
| 928–1023 | 双方 | 96 word QTBL 暂存区，48 通道 mul/add 对 |

### 4.2 描述符类型

| 类型 | 功能 | 关键字段 |
|---|---|---|
| 1 | im2col（零拷贝到 abuf） | H、W、C、R、S、stride/pad |
| 2 | DMA GEMM | A/W DDR 地址、K、abuf page、W_BASE、skip_w/host_gemm 标志、C DDR 地址 |
| 3 | SET_QTBL | QCTRL、CPOST、表模式（mailbox 48 通道复制或标量）、mul/add |
| 4 | HOST_GEMM | 复用常驻 abuf 中的 A，直接触发阵列并回写 C |

固件按层表顺序执行各层描述符块，并在 word4 报告真实层 ID；空闲循环持续刷新心跳、NPU 监测字与 watchdog 计时。

## 5. 宽通道 CNN 映射

- conv1：7×7 s4 p3，1→144，输出 7×7×144，M=49，K 由 49 补零到 56。
- conv2/conv3：3×3 s1 p1，144→144，M=49，K=1296，分 3 个 48 通道输出组。
- GAP 后 FC 144→10：K=144，8 张图合并为 M=8 的 GEMM，QCTRL=0 输出 int32 raw logits。
- 权重按 3 个输出组依次排列，共 8088 step：conv1 3×56、conv2 3×1296、conv3 3×1296、FC 144。
- 8 张图的 A tile 按层预置到 PL DDR3；每层每图用 DMA 装载一次 A 并计算 group0，再以 type4/手动触发复用 A 计算 group1 与 group2。
- 首轮校验对 3 层×3 组计算 FNV1a32 哈希，并核对 8×10 个 FC raw logits；板端结果为 layer_hash=9/9、fc_logits_bad=0。
