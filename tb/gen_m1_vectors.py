# -*- coding: utf-8 -*-
"""
tb/gen_m1_vectors.py -- M1 operand fabric（abuf + wbuf + operand_feeder）的
向量 + 预言机。预言机 = numpy 的 INT8 矩阵乘。

输出：
  tb/vectors/m1_p1.txt      正常用例（多个用例连续排列）
  tb/vectors/m1_p1_NEG.txt  负向对照：故意改坏一个 C，TB 必须报失配

向量格式（十进制文本，与 M0 的 tb 风格一致；用例可连续排列，TB 循环读）：
  第 1 行            : N_BANKS W_BYTES K SEED
  之后 N_BANKS 行    : 每行 K 个    （A，按逻辑行 m）
  之后 K 行          : 每行 W_BYTES 个（W，按 k）
  之后 N_BANKS 行    : 每行 W_BYTES 个（期望 C，int32）

自检（不依赖 TB 就能发现生成器自己的错）：
  1) abuf 布局往返：按 (bank=m, waddr=k//8, byte=k%8) 打包再解包 == A
  2) wbuf 布局往返：按 (word=k, off, byte) 打包再解包 == W
  3) 期望 C 必须落在 int32 内
  4) C 用两种独立算法对拍（matmul 与 einsum + int64 累加）
"""

import os
import numpy as np

NB   = 64      # N_BANKS = R_TILES*TILE*PB（PACK=1）
WB   = 48      # W_BYTES = C_TILES*TILE
HERE = os.path.dirname(os.path.abspath(__file__))
OUT  = os.path.join(HERE, "vectors")

# (名字, K, 种子, 取值模式)
CASES = [
    ("K08_random",    8, 3, "rand"),
    ("K64_random",   64, 1, "rand"),
    ("K64_extreme",  64, 2, "extreme"),     # 全是 -128 / 127，压满动态范围
    ("K136_random", 136, 4, "rand"),        # 不是 16 的倍数，也不是 TILE 的倍数
    ("K512_full",   512, 5, "rand"),        # 满深度（字地址走满 0..63）
]


def make_case(rng, kk, mode):
    if mode == "extreme":
        A = rng.choice(np.array([-128, 127], dtype=np.int64), size=(NB, kk))
        W = rng.choice(np.array([-128, 127], dtype=np.int64), size=(kk, WB))
    else:
        A = rng.integers(-128, 128, size=(NB, kk), dtype=np.int64)
        W = rng.integers(-128, 128, size=(kk, WB), dtype=np.int64)
    return A, W


def abuf_layout_roundtrip(A):
    """按 RTL 的 abuf 布局打包再解包，必须和原矩阵逐字节相同。"""
    kk = A.shape[1]
    nw = kk // 8
    # 打包：mem[bank][word][byte]
    packed = np.zeros((NB, nw, 8), dtype=np.int64)
    for k in range(kk):
        packed[:, k // 8, k % 8] = A[:, k] & 0xFF
    # 解包
    back = np.zeros((NB, kk), dtype=np.int64)
    for k in range(kk):
        back[:, k] = packed[:, k // 8, k % 8]
    # 符号还原（8bit 二补数）
    want = A & 0xFF
    return np.array_equal(back, want)


def wbuf_layout_roundtrip(W):
    """按 RTL 的 wbuf 布局（字内 8 字节使能写）打包再解包。"""
    kk = W.shape[0]
    packed = np.zeros((kk, WB // 8, 8), dtype=np.int64)
    for off in range(WB // 8):
        packed[:, off, :] = W[:, off * 8:off * 8 + 8] & 0xFF
    back = np.zeros((kk, WB), dtype=np.int64)
    for off in range(WB // 8):
        back[:, off * 8:off * 8 + 8] = packed[:, off, :]
    return np.array_equal(back, W & 0xFF)


def dump_case(fh, kk, seed, A, W, C):
    fh.write("%d %d %d %d\n" % (NB, WB, kk, seed))
    for m in range(NB):
        fh.write(" ".join(str(int(v)) for v in A[m]) + "\n")
    for k in range(kk):
        fh.write(" ".join(str(int(v)) for v in W[k]) + "\n")
    for m in range(NB):
        fh.write(" ".join(str(int(v)) for v in C[m]) + "\n")


def main():
    os.makedirs(OUT, exist_ok=True)
    nerr = 0
    ncase = 0
    first = None

    cases = []
    for name, kk, seed, mode in CASES:
        rng = np.random.default_rng(seed)
        A, W = make_case(rng, kk, mode)

        # ---- 自检 1/2：布局往返 ----
        if not abuf_layout_roundtrip(A):
            print("SELF-CHECK FAIL: abuf 布局往返 %s" % name)
            nerr += 1
        if not wbuf_layout_roundtrip(W):
            print("SELF-CHECK FAIL: wbuf 布局往返 %s" % name)
            nerr += 1

        # ---- 预言机：两种独立算法对拍 ----
        C64 = A.astype(np.int64) @ W.astype(np.int64)
        C64b = np.einsum("mk,kc->mc", A.astype(np.int64), W.astype(np.int64))
        if not np.array_equal(C64, C64b):
            print("SELF-CHECK FAIL: 预言机两种算法结果不同 %s" % name)
            nerr += 1
        # ---- 自检 3：int32 范围 ----
        if C64.min() < -(2**31) or C64.max() > 2**31 - 1:
            print("SELF-CHECK FAIL: C 超出 int32 范围 %s" % name)
            nerr += 1

        C = C64.astype(np.int32)
        cases.append((name, kk, seed, A, W, C))
        ncase += 1
        if first is None:
            first = (kk, seed, A, W, C)

    with open(os.path.join(OUT, "m1_p1.txt"), "w") as fh:
        for name, kk, seed, A, W, C in cases:
            dump_case(fh, kk, seed, A, W, C)

    # ---- 负向对照：把第一个用例的一个 C 改坏 ----
    kk, seed, A, W, C = first
    Cbad = C.copy()
    Cbad[7][5] = Cbad[7][5] + 1
    with open(os.path.join(OUT, "m1_p1_NEG.txt"), "w") as fh:
        dump_case(fh, kk, seed, A, W, Cbad)

    print("gen_m1_vectors: %d 用例 -> %s (N_BANKS=%d W_BYTES=%d)" % (ncase, OUT, NB, WB))
    print("  cases: " + ", ".join("%s(K=%d,seed=%d)" % (n, k, s) for n, k, s, _, _, _ in cases))
    if nerr == 0:
        print("SELF-CHECK PASS (布局往返 + 预言机对拍 + int32 值域)")
    else:
        print("SELF-CHECK FAIL: %d 处" % nerr)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
