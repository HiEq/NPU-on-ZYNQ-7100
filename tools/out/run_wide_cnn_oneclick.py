#!/usr/bin/env python3
"""One-click PC runner for the high-occupancy wide-channel CNN inference.

Final architecture (matches QSPI-baked firmware):
  - MicroBlaze runs the general control/monitor firmware mb_fw.c v4 baked in
    the QSPI BOOT.BIN (heartbeat = 10 Hz liveness tick, NPU monitor in word15;
    no JTAG injection needed, idle unless PS rings the doorbell)
  - PS preloads W cache + PL DDR3 A tiles and runs the wide-CNN DMA loop
    (/tmp/npu_wide_run), giving ~33% NPU occupancy.

Usage:
  python tools/out/run_wide_cnn_oneclick.py            # upload/preload + start + sample 10 s
  python tools/out/run_wide_cnn_oneclick.py --seconds 20
  python tools/out/run_wide_cnn_oneclick.py --stop     # stop PS wide-CNN runner
"""
import argparse, base64, gzip, hashlib, io, json, os, re, subprocess, sys, time
import serial

sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, "tools", "out")
CNNDIR = os.path.join(ROOT, "tools", "cnn")
PORT = "COM3"
BAUD = 921600


def log(msg):
    print(msg, flush=True)


def ensure_artifacts():
    q = os.path.join(CNNDIR, "out_wide", "quant.npz")
    if not os.path.exists(q):
        log("[1/4] quant.npz missing -> training wide CNN...")
        subprocess.check_call([sys.executable, os.path.join(CNNDIR, "train_wide.py"),
                               "--epochs", "5", "--train-n", "24000", "--threads", "8",
                               "--outdir", os.path.join(CNNDIR, "out_wide")])
    paths = [os.path.join(OUT, n) for n in ("wide_weights.bin", "wide_activations.bin", "wide_plan.h")]
    if any(not os.path.exists(p) for p in paths) or \
       min(os.path.getmtime(p) for p in paths) < os.path.getmtime(q):
        log("[1/4] building board artifacts (prepare_wide_plan.py)...")
        subprocess.check_call([sys.executable, os.path.join(CNNDIR, "prepare_wide_plan.py")])
    else:
        log("[1/4] model artifacts ready")


class Board:
    def __init__(self):
        self.ser = serial.Serial(PORT, BAUD, timeout=0.05)
        time.sleep(0.2)
        self.ser.reset_input_buffer()
        self._ensure_shell()

    def _read_until(self, tokens, timeout=8.0):
        buf = b""
        t0 = time.time()
        while time.time() - t0 < timeout:
            x = self.ser.read(4096)
            if x:
                buf += x
                if any(t in buf for t in tokens):
                    return True, buf
            else:
                time.sleep(0.01)
        return False, buf

    def _ensure_shell(self):
        """Auto login root/root if the board is sitting at a cold-boot login."""
        self.ser.write(b"\r")
        ok, buf = self._read_until([b"login:", b"Password:", b"#", b"$"], 2.0)
        if b"login:" in buf:
            self.ser.write(b"root\r")
            self._read_until([b"Password:"], 5.0)
            self.ser.write(b"root\r")
            self._read_until([b"# ", b"#\x1b", b"~]"], 8.0)
            time.sleep(0.2)
            self.ser.reset_input_buffer()
        elif b"Password:" in buf:
            self.ser.write(b"root\r")
            self._read_until([b"# ", b"~]"], 8.0)
            time.sleep(0.2)
            self.ser.reset_input_buffer()

    def close(self):
        try:
            self.ser.write(b"stty echo\r")
            time.sleep(0.05)
        except Exception:
            pass
        self.ser.close()

    def wait(self, marker, timeout=10.0, settle=0.05):
        buf = ""
        t0 = time.time()
        while time.time() - t0 < timeout:
            x = self.ser.read(65536)
            if x:
                buf += x.decode("utf-8", "replace")
                if marker in buf:
                    time.sleep(settle)
                    y = self.ser.read(65536)
                    if y:
                        buf += y.decode("utf-8", "replace")
                    return True, buf
            else:
                time.sleep(0.003)
        return False, buf

    def cmd(self, text, marker, timeout=10.0):
        self.ser.write(text.encode("utf-8") + b"\r")
        ok, buf = self.wait(marker, timeout)
        if not ok:
            raise RuntimeError("timeout waiting %s tail=%r" % (marker, buf[-400:]))
        return buf

    def put_gz(self, local, remote, chunk=512, sleep=0.006, sync_every=8):
        raw = open(local, "rb").read()
        md5 = hashlib.md5(raw).hexdigest()
        gz = gzip.compress(raw, compresslevel=6)
        b64 = base64.b64encode(gz).decode("ascii")
        log("      upload %-28s raw=%d gz=%d b64=%d" % (os.path.basename(local), len(raw), len(gz), len(b64)))
        self.cmd("rm -f /tmp/.put.b64; echo __RM" + "''" + "OK__", "__RMOK__")
        n = (len(b64) + chunk - 1) // chunk
        for i in range(0, len(b64), chunk):
            idx = i // chunk + 1
            self.ser.write(("printf '%%s' '%s' >> /tmp/.put.b64\r" %
                            b64[i:i + chunk]).encode("ascii"))
            time.sleep(sleep)
            if idx % sync_every == 0 or idx == n:
                self.ser.write(("echo __SY''NC%d__\r" % idx).encode("ascii"))
                ok, buf = self.wait("__SYNC%d__" % idx, 15.0)
                if not ok:
                    raise RuntimeError("upload sync timeout %d/%d" % (idx, n))
        out = self.cmd("base64 -d /tmp/.put.b64 | gzip -d > %s; md5sum %s; "
                       "wc -c %s; echo __DEC__" % (remote, remote, remote), "__DEC__", 15.0)
        if md5 not in out:
            raise RuntimeError("md5 mismatch for %s: %r" % (remote, out[-400:]))
        self.cmd("rm -f /tmp/.put.b64; echo __DONE__", "__DONE__")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=float, default=10.0)
    ap.add_argument("--stop", action="store_true")
    args = ap.parse_args()
    if args.stop:
        b = Board()
        try:
            b.cmd("pkill -f '[n]pu_wide_run' 2>/dev/null; sleep 1; echo __STOPOK__",
                  "__STOPOK__", 10.0)
        finally:
            b.close()
        log("Stopped PS wide-CNN runner; QSPI-baked MB general control/monitor firmware stays online.")
        return

    ensure_artifacts()
    log("[2/4] uploading payloads + wide-CNN runner source over COM3...")
    b = Board()
    try:
        b.ser.write(b"\r"); time.sleep(0.15); b.ser.read(65536)
        b.cmd("stty -echo; echo __EO" + "''" + "FF__", "__EOFF__")
        b.put_gz(os.path.join(OUT, "wide_weights.bin"), "/tmp/wide_weights.bin")
        b.put_gz(os.path.join(OUT, "wide_activations.bin"), "/tmp/wide_activations.bin")
        b.put_gz(os.path.join(OUT, "wide_plan.h"), "/tmp/wide_plan.h")
        b.put_gz(os.path.join(OUT, "npu_wide_run.c"), "/tmp/npu_wide_run.c")
        log("[3/4] compiling + preloading W cache/PL DDR3 + starting PS wide-CNN runner...")
        b.cmd("pkill -f '[n]pu_wide_run' 2>/dev/null; sleep 1; rm -f /tmp/wide_run.log /tmp/wide_run.pid; "
              "cd /tmp && gcc -O2 -Wall -o /tmp/npu_wide_run /tmp/npu_wide_run.c && echo __BUILDOK__",
              "__BUILDOK__", 40.0)
        b.cmd("cd /tmp && nohup /tmp/npu_wide_run >/tmp/wide_run.log 2>&1 </dev/null & "
              "echo $! > /tmp/wide_run.pid; sleep 4; echo __STARTED__", "__STARTED__", 15.0)
        out2 = b.cmd("cat /tmp/wide_run.log; echo __LOGEND__", "__LOGEND__", 10.0)
        log(out2)
        if ("WIDE_VERIFY" not in out2 or "fc_logits_bad=0" not in out2 or
                "layer_hash=9/9" not in out2 or "AVERIFY words=341248 bad=0" not in out2):
            raise RuntimeError("on-board verification failed; see log above")
    finally:
        b.close()

    log("[4/4] sampling npu_perf for %.0f s (COM3 will be released)..." % args.seconds)
    b = Board()
    try:
        dur = float(args.seconds)
        b.ser.write(b"\r"); time.sleep(0.1); b.ser.read(65536)
        b.ser.write(("\rtimeout %d /usr/local/bin/npu_perf.py --stream --interval 0.5\r" % int(dur)).encode())
        buf = b""
        t0 = time.time()
        while time.time() - t0 < dur + 3.5:
            x = b.ser.read(65536)
            if x:
                buf += x
            else:
                time.sleep(0.005)
        txt = buf.decode("utf-8", "replace")
        txt = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", txt)
        recs = []
        for line in txt.splitlines():
            i = line.find("@PM ")
            if i >= 0:
                try:
                    recs.append(json.loads(line[i + 4:]))
                except Exception:
                    pass
        if not recs:
            raise RuntimeError("no @PM records parsed during sample")
        def stat(k):
            v = [r.get(k) for r in recs if isinstance(r.get(k), (int, float))]
            return (min(v), max(v), sum(v) / len(v)) if v else (0, 0, 0)
        nu = stat("nu"); to = stat("to"); mu = stat("mu"); temp = stat("temp"); pl = stat("pl"); mh = stat("mh")
        log("PS WIDE CNN RUNNING: samples=%d mo=%s mst=%s mb_hb=%.1f/s mack=0x%08x" %
            (len(recs), recs[-1].get("mo"), recs[-1].get("mst"), mh[2], recs[-1].get("mack", 0)))
        log("  NPU occupancy nu : min=%.2f%% max=%.2f%% avg=%.2f%%" %
            (nu[0], nu[1], nu[2]))
        log("  TOPS             : min=%.4f max=%.4f avg=%.4f" % to)
        log("  MB occupancy mu  : avg=%.2f%% (QSPI general control/monitor firmware)" % mu[2])
        log("  PL freq / temp   : %.2f MHz / %.1f C" % (pl[2], temp[2]))
        if not (recs[-1].get("mo") == 1 and 5.0 <= mh[2] <= 20.0):
            log("WARN: MB mailbox/heartbeat not matching QSPI general firmware v4 (expect mo=1, ~10 Hz tick)")
    finally:
        b.close()
    log("Done. PS wide-CNN runner keeps running until --stop or board reset; MB stays online.")
    log("Watch live: open web PerfMon and connect COM3. Stop: run this script with --stop.")


if __name__ == "__main__":
    main()
