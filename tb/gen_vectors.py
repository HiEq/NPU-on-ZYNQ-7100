#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
M0 独立预言机（numpy）——生成 RTL 测试向量与期望值。
本文件是"独立预言机"：RTL 的正确性以本文件的输出为准，不以 testbench 里的自建模型为准。

packing 数学（对应 rtl/pe.sv 的 PACK=1 路径）：
    A = a_lo + a_hi * 2**16            （25bit 有符号，落在 DSP48E1 的 A 口）
    B = b                              （18bit 有符号，落 B 口）
    P = A*B = p0 + p1 * 2**16          p0=a_lo*b, p1=a_hi*b，无交叉项
    采样：p0 = signed(P[15:0])
          p1 = signed(P[47:16]) + P[15]        ← 借位修正
    本文件对全部边界组合 + 随机样本验证上式严格成立。
"""
import numpy as np
import pathlib
import random

OUT = pathlib.Path(__file__).resolve().parent / "vectors"
OUT.mkdir(exist_ok=True)

BOUND = [-128, -127, -2, -1, 0, 1, 2, 126, 127]
TILE = 16


def to_int8(x):
    """按 8bit 二进制补码截断（模拟硬件行为）"""
    x = int(x) & 0xFF
    return x - 256 if x & 0x80 else x


def to_int32(x):
    x = int(x) & 0xFFFFFFFF
    return x - (1 << 32) if x & 0x80000000 else x


# ---------------------------------------------------------------- packing 模型
def pack1_model(a_lo, a_hi, b):
    """返回 (p_lo, p_hi) —— 硬件上分别进 acc2(低位) / acc(高位)"""
    A = int(a_lo) + int(a_hi) * 65536
    assert -(1 << 24) <= A < (1 << 24), "A 超出 25bit 有符号范围"
    P = A * int(b)
    p0 = P & 0xFFFF
    p0 = p0 - 65536 if p0 & 0x8000 else p0
    p1 = (P >> 16) + ((P >> 15) & 1)     # 算术右移 = floor()
    return p0, p1


def check_packing():
    """穷举边界 + 随机，验证提取结果等于真实乘积"""
    cases = [(a, h, b) for a in BOUND for h in BOUND for b in BOUND]
    rng = random.Random(0xA5A5)
    cases += [(rng.randint(-128, 127), rng.randint(-128, 127), rng.randint(-128, 127))
              for _ in range(200000)]
    bad = 0
    for a, h, b in cases:
        p0, p1 = pack1_model(a, h, b)
        if p0 != to_int8(a) * to_int8(b) or p1 != to_int8(h) * to_int8(b):
            bad += 1
            if bad < 5:
                print(f"  MISMATCH a_lo={a} a_hi={h} b={b} -> p0={p0} p1={p1}")
    print(f"[packing] {len(cases)} 组样本，失配 {bad}")
    return bad == 0


# ---------------------------------------------------------------- PE 级向量
def gen_pe_vectors():
    rng = random.Random(0x1234)
    # PACK=0：a * b
    lines = ["# a b exp_acc"]
    cases = [(a, b) for a in BOUND for b in BOUND]
    cases += [(rng.randint(-128, 127), rng.randint(-128, 127)) for _ in range(4000)]
    for a, b in cases:
        lines.append(f"{a} {b} {to_int32(to_int8(a) * to_int8(b))}")
    (OUT / "pe_pack0.txt").write_text("\n".join(lines) + "\n", encoding="ascii")

    # PACK=1：{a_hi,a_lo} x b
    lines = ["# a_lo a_hi b exp_acc2 exp_acc"]
    cases = [(a, h, b) for a in BOUND for h in BOUND for b in BOUND]
    cases += [(rng.randint(-128, 127), rng.randint(-128, 127), rng.randint(-128, 127))
              for _ in range(4000)]
    for a, h, b in cases:
        p0, p1 = pack1_model(a, h, b)
        lines.append(f"{a} {h} {b} {to_int32(p0)} {to_int32(p1)}")
    (OUT / "pe_pack1.txt").write_text("\n".join(lines) + "\n", encoding="ascii")
    print(f"[pe] pack0={len(cases)} pack1={len(cases)} 条用例")


# ---------------------------------------------------------------- tile 级向量
def gen_tile_case(name, rows_total, k, rows_active, pack, rng, perturb=None):
    """
    rows_total : tile 覆盖的逻辑行数（PACK=0 -> 16 ; PACK=1 -> 32）
    rows_active: 有数据的行数（其余喂 0，模拟 M_VALID 掩码）
    perturb    : (r,c,delta) 故意污染期望值 -> 负向对照
    """
    A = np.zeros((rows_total, k), dtype=np.int64)
    A[:rows_active, :] = np.array(
        [[rng.randint(-128, 127) for _ in range(k)] for _ in range(rows_active)], dtype=np.int64)
    W = np.array([[rng.randint(-128, 127) for _ in range(TILE)] for _ in range(k)], dtype=np.int64)
    C = A @ W                                    # K<=64 且 |a*w|<=16384 -> int64 精确
    C = np.vectorize(to_int32)(C)

    Cexp = C.copy()
    if perturb:
        r, c, d = perturb
        Cexp[r, c] = to_int32(Cexp[r, c] + d)

    txt = [f"{rows_total} {TILE} {k} {pack}"]
    txt += [" ".join(str(int(v)) for v in A[r]) for r in range(rows_total)]
    txt += [" ".join(str(int(v)) for v in W[r]) for r in range(k)]
    txt += [" ".join(str(int(v)) for v in Cexp[r]) for r in range(rows_total)]
    (OUT / f"{name}.txt").write_text("\n".join(txt) + "\n", encoding="ascii")
    return C


def gen_tile_vectors():
    rng = random.Random(0xBEEF)
    for pack, rows in ((0, TILE), (1, 2 * TILE)):
        gen_tile_case(f"tile_p{pack}_K01", rows, 1, rows, pack, rng)
        gen_tile_case(f"tile_p{pack}_K16", rows, 16, rows, pack, rng)
        gen_tile_case(f"tile_p{pack}_K48", rows, 48, rows, pack, rng)
        gen_tile_case(f"tile_p{pack}_K49", rows, 49, rows, pack, rng)
        gen_tile_case(f"tile_p{pack}_MASK", rows, 24, rows // 2, pack, rng)   # 半行有效
        gen_tile_case(f"tile_p{pack}_NEG", rows, 16, rows, pack, rng,
                      perturb=(rows - 1, TILE - 1, 1))                        # 负向对照
    print(f"[tile] 生成了 {2*6} 个用例（每个 PACK 模式 6 个）")


if __name__ == "__main__":
    ok = check_packing()
    gen_pe_vectors()
    gen_tile_vectors()
    print("packing 数学自检:", "PASS" if ok else "FAIL")
    raise SystemExit(0 if ok else 1)
