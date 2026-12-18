#!/usr/bin/env python3
"""Build board artifacts for the wide-channel MNIST CNN (DMA + W-cache resident).

Outputs:
  tools/out/wide_weights.bin     : W cache image, 8088 steps x 48 int8 (388224 B)
  tools/out/wide_activations.bin : PL-DDR3 A tiles for 8 images, DMA [woff][4 rows] layout
  tools/out/wide_plan.h          : descriptors / quant tables / expected logits & hashes
"""
import gzip, os, struct, sys
import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "tools", "cnn"))
from train_wide import conv_q, load_mnist  # noqa: E402

NIMG = 8
OUT = os.path.join(ROOT, "tools", "out")
QNPZ = os.path.join(ROOT, "tools", "cnn", "out_wide", "quant.npz")
SH = 22


def fnv1a32(data):
    h = 2166136261
    for b in data:
        h ^= b
        h = (h * 16777619) & 0xFFFFFFFF
    return h


def im2col_rows(x, R, S, stride, pad):
    H, W, C = x.shape
    OH = (H + 2 * pad - R) // stride + 1
    OW = (W + 2 * pad - S) // stride + 1
    xp = np.pad(x.astype(np.int32), ((pad, pad), (pad, pad), (0, 0)))
    K = R * S * C
    cols = np.empty((OH, OW, K), dtype=np.int32)
    k = 0
    for r in range(R):
        for s in range(S):
            for c in range(C):
                cols[:, :, k] = xp[r:r + (OH - 1) * stride + 1:stride,
                                   s:s + (OW - 1) * stride + 1:stride, c]
                k += 1
    return cols.reshape(OH * OW, K).astype(np.int8)


def dma_a_tile(rows, kpad):
    """rows: int array [M, Kreal]; returns DMA A stream [woff][m/4] 32B beats."""
    M = rows.shape[0]
    A = np.zeros((64, kpad), dtype=np.int8)
    kreal = rows.shape[1]
    A[:M, :kreal] = rows
    out = bytearray()
    for woff in range(kpad // 8):
        for mbase in range(0, 64, 4):
            for r in range(mbase, mbase + 4):
                out += A[r, woff * 8:woff * 8 + 8].tobytes()
    return bytes(out)


def main():
    q = np.load(QNPZ)
    w1q, w2q, w3q, whq = q["w1q"], q["w2q"], q["w3q"], q["whq"]
    mul = [int(q["mul1"]), int(q["mul2"]), int(q["mul3"])]
    x_te, y_te = load_mnist(False)
    imgs = x_te[:NIMG]
    labels = y_te[:NIMG]

    # Pad weights: layer1 Kpad 56 (after 49), layers2/3 Kpad 1296, fc K=144
    def pad_k(wq, kpad):
        out = np.zeros((kpad, wq.shape[1]), dtype=np.int8)
        out[:wq.shape[0], :] = wq
        return out

    w1p = pad_k(w1q, 56)
    w2p = pad_k(w2q, 1296)
    w3p = pad_k(w3q, 1296)
    wfp = np.zeros((144, 48), dtype=np.int8)
    wfp[:, :10] = whq

    # W cache layout: 3 groups per conv layer, then fc
    wblob = bytearray()

    def add_groups(wp, kpad):
        for g in range(3):
            wblob.extend(wp[:, g * 48:(g + 1) * 48].tobytes())

    add_groups(w1p, 56)
    b1 = 0
    wbase1 = 0
    add_groups(w2p, 1296)
    wbase2 = 3 * 56
    add_groups(w3p, 1296)
    wbase3 = wbase2 + 3 * 1296
    wblob.extend(wfp.tobytes())
    wbase_fc = wbase3 + 3 * 1296
    wsteps = len(wblob) // 48
    assert wsteps == wbase_fc + 144 == 8088, wsteps
    assert wbase1 == 0 and wbase2 == 168 and wbase3 == 4056 and wbase_fc == 7944
    open(os.path.join(OUT, "wide_weights.bin"), "wb").write(wblob)

    # Per-image quantized forward; collect A tiles and outputs
    a_layers = [[], [], []]
    fc_rows = []
    expected_c = []
    layer_hash = [[0, 0, 0], [0, 0, 0], [0, 0, 0]]
    preds = []
    for idx in range(NIMG):
        pix = imgs[idx]
        aq = np.clip(pix.astype(np.int16) - 128, -128, 127).astype(np.int8)[:, :, None]
        a1 = im2col_rows(aq, 7, 7, 4, 3)                  # 49 x 49
        y1, _ = conv_q(aq, w1q, mul[0], 0, 7, 7, 4, 3, SH)  # 7x7x144
        a2 = im2col_rows(y1, 3, 3, 1, 1)                  # 49 x 1296
        y2, _ = conv_q(y1, w2q, mul[1], 0, 3, 3, 1, 1, SH)
        a3 = im2col_rows(y2, 3, 3, 1, 1)
        y3, _ = conv_q(y2, w3q, mul[2], 0, 3, 3, 1, 1, SH)
        feat = np.clip(np.rint(y3.reshape(-1, 144).mean(axis=0)), 0, 127).astype(np.int8)
        raw = (feat.astype(np.int64) @ whq.astype(np.int64)).astype(np.int32)
        pred = int(np.argmax(raw))
        preds.append(pred)
        expected_c.append(raw.tolist())
        a_layers[0].append(dma_a_tile(a1, 56))
        a_layers[1].append(dma_a_tile(a2, 1296))
        a_layers[2].append(dma_a_tile(a3, 1296))
        fc_rows.append(feat)
        if idx == 0:
            for li, y in enumerate((y1, y2, y3)):
                yy = y.reshape(-1, 144)
                for g in range(3):
                    # group g = channels g*48..g*48+47, rows 0..48, row-major
                    buf = yy[:, g * 48:(g + 1) * 48].astype(np.int16).astype(np.uint8).tobytes()
                    layer_hash[li][g] = fnv1a32(buf)

    tile_bytes = [len(a_layers[0][0]), len(a_layers[1][0]), len(a_layers[2][0])]
    assert tile_bytes == [64 * 56, 64 * 1296, 64 * 1296], tile_bytes
    ablob = bytearray()
    layer_base = []
    for li in range(3):
        layer_base.append(len(ablob))
        for i in range(NIMG):
            ablob.extend(a_layers[li][i])
    fc_base = len(ablob)
    ablob.extend(dma_a_tile(np.stack(fc_rows, axis=0), 144))
    assert len(ablob) == NIMG * sum(tile_bytes) + 64 * 144, len(ablob)
    open(os.path.join(OUT, "wide_activations.bin"), "wb").write(ablob)

    with open(os.path.join(OUT, "wide_plan.h"), "w", encoding="ascii") as f:
        f.write("/* auto-generated by tools/cnn/prepare_wide_plan.py -- do not edit */\n")
        f.write("#define WIDE_NIMG %d\n" % NIMG)
        f.write("#define WIDE_NLAYERS 3\n")
        f.write("static const int wide_k[3] = {56, 1296, 1296};\n")
        f.write("static const int wide_wbase[3] = {%d, %d, %d};\n" % (wbase1, wbase2, wbase3))
        f.write("static const int wide_qmul[3] = {%d, %d, %d};\n" % tuple(mul))
        f.write("static const int wide_qadd[3] = {0, 0, 0};\n")
        f.write("static const int wide_mimg[3] = {49, 49, 49};\n")
        f.write("static const unsigned int wide_tile_bytes[3] = {%d, %d, %d};\n" % tuple(tile_bytes))
        f.write("static const unsigned int wide_layer_base[3] = {%d, %d, %d};\n" % tuple(layer_base))
        f.write("static const unsigned int wide_layer_hash[3][3] = {\n")
        for row in layer_hash:
            f.write("  {0x%08x, 0x%08x, 0x%08x},\n" % tuple(row))
        f.write("};\n")
        f.write("#define WIDE_FC_K 144\n")
        f.write("#define WIDE_FC_WBASE %d\n" % wbase_fc)
        f.write("#define WIDE_FC_A_BASE %du\n" % fc_base)
        f.write("#define WIDE_FC_M %d\n" % NIMG)
        f.write("#define WIDE_W_CACHE_STEPS %d\n" % wsteps)
        f.write("#define WIDE_C_SCRATCH 0x00180000u\n")
        f.write("static const int wide_expected_c[%d][10] = {\n" % NIMG)
        for row in expected_c:
            f.write("  {" + ",".join(str(v) for v in row) + "},\n")
        f.write("};\n")
        f.write("static const int wide_labels[%d] = {" % NIMG)
        f.write(",".join(str(int(x)) for x in labels) + "};\n")
        f.write("static const int wide_preds_pc[%d] = {" % NIMG)
        f.write(",".join(str(int(x)) for x in preds) + "};\n")
    print("weights", len(wblob), "steps", wsteps)
    print("activations", len(ablob), "layer_base", layer_base, "fc_base", fc_base)
    print("muls", mul, "layer_hash", [["0x%08x" % h for h in row] for row in layer_hash])
    print("labels", labels.tolist(), "preds_pc", preds,
          "correct", int(sum(int(a == b) for a, b in zip(labels, preds))), "/", NIMG)


if __name__ == "__main__":
    main()
