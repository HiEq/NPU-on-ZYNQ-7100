#!/usr/bin/env python3
"""Wide-channel MNIST CNN for high GEMM-array utilization on V4.3 NPU.

Architecture (all K aligned to 8, 3 output groups of 48 channels):
  conv1 7x7 s4 p3  1 -> 144 : 7x7x144, Kreal 49 -> Kpad 56
  conv2 3x3 s1 p1 144 -> 144 : 7x7x144, K=1296
  conv3 3x3 s1 p1 144 -> 144 : 7x7x144, K=1296
  GAP -> FC 144 -> 10

No BN / no bias and per-tensor int8 weights so one 48-entry requant table
(scalar mul, add=0) per layer is shared by all three 48-column GEMM groups.
"""
import argparse, gzip, os, struct, time
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

MEAN_PIX = 128.0
SCALE_PIX = 1.0 / 128.0


class Net(nn.Module):
    def __init__(self):
        super().__init__()
        self.c1 = nn.Conv2d(1, 144, 7, stride=4, padding=3, bias=False)
        self.c2 = nn.Conv2d(144, 144, 3, stride=1, padding=1, bias=False)
        self.c3 = nn.Conv2d(144, 144, 3, stride=1, padding=1, bias=False)
        self.head = nn.Linear(144, 10, bias=False)

    def features(self, x):
        x = F.relu(self.c1(x))
        x = F.relu(self.c2(x))
        x = F.relu(self.c3(x))
        return x

    def forward(self, x):
        x = self.features(x)
        return self.head(x.mean(dim=(2, 3)))


def load_mnist(train):
    raw = "tools/out/mnist_data/MNIST/raw"
    pfx = "train" if train else "t10k"
    with gzip.open(os.path.join(raw, pfx + "-images-idx3-ubyte.gz"), "rb") as f:
        d = f.read()
    n = int.from_bytes(d[4:8], "big")
    xs = np.frombuffer(d, dtype=np.uint8, offset=16).reshape(n, 28, 28).copy()
    with gzip.open(os.path.join(raw, pfx + "-labels-idx1-ubyte.gz"), "rb") as f:
        d = f.read()
    ys = np.frombuffer(d, dtype=np.uint8, offset=8).astype(np.int64)
    return xs, ys


def qweight_tensor(w):
    """torch [N,C,R,S] -> [K,N] int8 k-major, single per-tensor scale."""
    wm = w.detach().cpu().numpy().astype(np.float64)
    wm = wm.transpose(0, 2, 3, 1).reshape(wm.shape[0], -1)  # [N,K]
    wmax = float(np.abs(wm).max())
    ws = wmax / 127.0 if wmax > 0 else 1.0
    wq = np.clip(np.rint(wm / ws), -127, 127).astype(np.int8)
    return wq.T.copy(), ws  # [K,N]


def conv_q(x, wq, mul, add, R, S, stride, pad, SH):
    H, W, C = x.shape
    N = wq.shape[1]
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
    A = cols.reshape(OH * OW, K).astype(np.int64)
    Cm = (A @ wq.astype(np.int64)).reshape(OH, OW, N)
    out = (Cm * int(mul) + int(add) + (1 << (SH - 1))) >> SH
    out = np.clip(out, -128, 127)
    out = np.maximum(out, 0)
    return out.astype(np.int8), Cm


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--epochs", type=int, default=8)
    ap.add_argument("--outdir", default="tools/cnn/out_wide")
    ap.add_argument("--ncalib", type=int, default=2000)
    ap.add_argument("--train-n", type=int, default=0)
    ap.add_argument("--threads", type=int, default=8)
    args = ap.parse_args()
    os.makedirs(args.outdir, exist_ok=True)
    torch.manual_seed(1); np.random.seed(1)
    torch.set_num_threads(args.threads)
    x_tr, y_tr = load_mnist(True)
    x_te, y_te = load_mnist(False)
    if args.train_n and args.train_n < len(x_tr):
        x_tr = x_tr[:args.train_n]; y_tr = y_tr[:args.train_n]
    model = Net()
    opt = torch.optim.Adam(model.parameters(), lr=1.5e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=args.epochs)
    xtr = torch.from_numpy(((x_tr.astype(np.float32) - 128.0) * SCALE_PIX))[:, None]
    xte = torch.from_numpy(((x_te.astype(np.float32) - 128.0) * SCALE_PIX))[:, None]
    ytr = torch.from_numpy(y_tr); yte = torch.from_numpy(y_te)
    for ep in range(args.epochs):
        t0 = time.time(); model.train(); perm = torch.randperm(len(xtr)); tot = 0.0
        for i in range(0, len(xtr), 128):
            idx = perm[i:i + 128]
            opt.zero_grad(); out = model(xtr[idx])
            loss = F.cross_entropy(out, ytr[idx]); loss.backward(); opt.step()
            tot += float(loss.detach()) * len(idx)
        sched.step()
        model.eval(); cor = 0
        with torch.no_grad():
            for i in range(0, len(xte), 1000):
                cor += int((model(xte[i:i + 1000]).argmax(1) == yte[i:i + 1000]).sum())
        print(f"epoch {ep+1}/{args.epochs} loss={tot/len(xtr):.4f} "
              f"float_acc={cor/len(xte):.4f} t={time.time()-t0:.1f}s", flush=True)
    torch.save(model.state_dict(), os.path.join(args.outdir, "model.pt"))

    # per-tensor weight quantization
    wq1, sw1 = qweight_tensor(model.c1.weight)
    wq2, sw2 = qweight_tensor(model.c2.weight)
    wq3, sw3 = qweight_tensor(model.c3.weight)
    whq, swh = qweight_tensor(model.head.weight.reshape(10, 1, 1, 144))
    print("w scales", sw1, sw2, sw3, swh, flush=True)

    # calibrate activation maxima on float fused (=plain) relu outputs
    n = args.ncalib
    xcal = torch.from_numpy(((x_tr[:n].astype(np.float32) - 128.0) * SCALE_PIX))[:, None]
    amax = []
    with torch.no_grad():
        h = xcal
        for conv in (model.c1, model.c2, model.c3):
            h = F.relu(conv(h))
            amax.append(float(h.amax().cpu()))
    SH = 22
    s_act = [a / 127.0 for a in amax]
    s_in = [SCALE_PIX, s_act[0], s_act[1]]
    sws = [sw1, sw2, sw3]
    muls = []
    for l in range(3):
        m = int(np.rint((s_in[l] * sws[l] / s_act[l]) * (1 << SH)))
        muls.append(m)
    print("amax", amax, "s_act", s_act, "muls", muls, flush=True)
    for m in muls:
        if abs(m) >= (1 << 17):
            raise SystemExit("mul exceeds 18-bit signed range: %d" % m)

    def infer(pix):
        aq = np.clip(pix.astype(np.int16) - 128, -128, 127).astype(np.int8)[:, :, None]
        y1, _ = conv_q(aq, wq1, muls[0], 0, 7, 7, 4, 3, SH)
        y2, _ = conv_q(y1, wq2, muls[1], 0, 3, 3, 1, 1, SH)
        y3, _ = conv_q(y2, wq3, muls[2], 0, 3, 3, 1, 1, SH)
        feat = np.clip(np.rint(y3.reshape(-1, 144).mean(axis=0)), 0, 127).astype(np.int64)
        raw = feat @ whq.astype(np.int64)  # int32 raw C from QCTRL=0 GEMM
        pred = int(np.argmax(raw))
        return pred, raw, y1, y2, y3, feat

    t0 = time.time(); cor = 0; ntest = 200
    for i in range(ntest):
        p, *_ = infer(x_te[i]); cor += int(p == y_te[i])
    print(f"PTQ int8 acc on first {ntest} test images = {cor/ntest:.4f} "
          f"({cor}/{ntest}) t={time.time()-t0:.1f}s", flush=True)
    np.savez(os.path.join(args.outdir, "quant.npz"),
             w1q=wq1, w2q=wq2, w3q=wq3, whq=whq,
             mul1=np.array(muls[0]), mul2=np.array(muls[1]), mul3=np.array(muls[2]),
             SH=np.array(SH), amax=np.array(amax), s_act=np.array(s_act),
             sw=np.array([sw1, sw2, sw3, swh]), qacc=np.array(cor / ntest))
    print("wrote", os.path.join(args.outdir, "quant.npz"), flush=True)


if __name__ == "__main__":
    main()
