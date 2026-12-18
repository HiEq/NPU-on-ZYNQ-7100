#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""perfmon - Task Manager "Performance" style monitor, pure terminal.

Left: a scrollable list of 4-5 devices (CPU, memory, NPU, MicroBlaze,
thermal, disk, network) with a live preview graph for each visible row.
Right: the selected device - a large percentage, a 60 s graph and details.
The CPU page splits into one box per core, like Task Manager's dual-core view.
Borders are shared, lf-style, and follow the terminal size.

Keys: 1..7 select device, Up/Down or j/k move selection (window scrolls),
PgUp/PgDn page the list, Home/End jump to ends, mouse wheel scrolls, q quits.

    perfmon            interactive (raw terminal)
    perfmon --dump     print one frame as plain text
"""
import os, sys, time, select, shutil, termios, tty, mmap, struct
from collections import deque

INTERVAL = 1.0
DEV_N = 7
HIST = 240
CPU_WINDOW = 2.0          # byobu samples /proc/stat over 2 s
SPARK = '▁▂▃▄▅▆▇█'

def rd(path):
    with open(path, 'r') as f:
        return f.read()

def cpu_times():
    out = []
    for line in rd('/proc/stat').splitlines():
        if not line.startswith('cpu'):
            continue
        p = line.split()
        v = [int(x) for x in p[1:9]]
        out.append((p[0], v))
    return out

def pct(prev, cur):
    if prev is None:
        return 0.0
    d = [c - p for c, p in zip(cur, prev)]
    total = sum(d)
    if total <= 0:
        return 0.0
    busy = total - d[3] - d[4]        # byobu: idle + iowait are not busy
    return max(0.0, min(100.0, 100.0 * busy / total))

def meminfo():
    m = {}
    for line in rd('/proc/meminfo').splitlines():
        k, v = line.split(':', 1)
        m[k] = int(v.split()[0]) * 1024
    return m

def diskstat(dev='mmcblk0'):
    p = '/sys/class/block/%s/stat' % dev
    if not os.path.exists(p):
        return None
    f = [int(x) for x in rd(p).split()]
    return {'rsect': f[2], 'wsect': f[6], 'ticks': f[9]}

def netstat():
    best = None
    for line in rd('/proc/net/dev').splitlines()[2:]:
        name, rest = line.split(':', 1)
        name = name.strip()
        if name in ('lo', 'sit0'):
            continue
        f = [int(x) for x in rest.split()]
        if best is None or f[0] + f[8] > best[1][0] + best[1][8]:
            best = (name, f)
    if best is None:
        return None
    return {'kind': 'net', 'name': best[0], 'rx': best[1][0], 'tx': best[1][8]}

def uart_irq():
    for line in rd('/proc/interrupts').splitlines():
        if 'xuartps' in line or 'ttyPS' in line:
            try:
                return sum(int(x) for x in line.split(':', 1)[1].split() if x.isdigit())
            except ValueError:
                return None
    return None

def cpu_freq_mhz():
    p = '/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq'
    if os.path.exists(p):
        try:
            return float(rd(p).strip()) / 1000.0
        except ValueError:
            pass
    for line in rd('/proc/cpuinfo').splitlines():
        if line.lower().startswith('bogomips'):
            try:
                return float(line.split(':', 1)[1]) * 2.0
            except ValueError:
                pass
    return 0.0

def cpu_model():
    for line in rd('/proc/cpuinfo').splitlines():
        if line.startswith('model name') or line.startswith('Processor'):
            m = line.split(':', 1)[1].strip()
            if 'ARMv7' in m or 'ARMv8' in m:
                return 'ARM Cortex-A9'
            return m
    return 'ARM Cortex-A9'


# ---------------- hardware telemetry (/dev/mem) ----------------
def _mmap_page(base):
    try:
        fd = os.open('/dev/mem', os.O_RDWR | os.O_SYNC)
        m = mmap.mmap(fd, 4096, mmap.MAP_SHARED,
                      mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        return m
    except PermissionError:
        raise
    except Exception:
        return None

def _r32(m, off):
    try:
        return struct.unpack_from('<I', m, off)[0]
    except Exception:
        return 0

def _w32(m, off, v):
    try:
        struct.pack_into('<I', m, off, v & 0xFFFFFFFF)
    except Exception:
        pass

def _r64(m, lo, hi):
    while True:
        a = _r32(m, hi); b = _r32(m, lo); c = _r32(m, hi)
        if a == c:
            return (a << 32) | b

class HwMon:
    def _map(self, base):
        try:
            return _mmap_page(base)
        except PermissionError:
            self.mem_denied = True
            return None

    def __init__(self):
        self.mem_denied = False
        self._npu = self._map(0x43C00000)
        self._mbx = self._map(0x43C10000)
        self._slcr = self._map(0xF8000000)
        self._xadc = self._map(0xF8007000)
        self.prev_npu = None
        self.prev_mb = None
        self.npu_ok = False
        self.npu_legacy = False
        self.npu_freq = 0.0
        self.npu_pct = 0.0
        self.npu_tops = 0.0
        self.npu = {}
        self.mb = {}
        self.mb_online = False
        self.mb_pct = None
        self.mb_hb = 0.0
        self.mb_freq = 0.0
        self.temp = None
        self.vint = None
        self.vaux = None
        self.vbram = None
        self.f0 = 0; self.f1 = 0; self.thr1 = 0; self.pll = 0; self.iopll = 0
        if self._xadc is not None:
            try:
                cfg = _r32(self._xadc, 0x100)
                if not (cfg & 0x80000000):
                    _w32(self._xadc, 0x100, cfg | 0x80000000)
                    time.sleep(0.02)
            except Exception:
                pass

    def _xadc_drain(self):
        last = None
        for _ in range(8):
            if _r32(self._xadc, 0x10C) & 0x0000F000:
                d = _r32(self._xadc, 0x114)
                last = (d >> 4) & 0xFFF
                time.sleep(0.0005)
            else:
                break
        return last

    def _xadc_raw(self, addr):
        if self._xadc is None:
            return None
        try:
            cmd = 0x04000000 | ((addr & 0x3FF) << 16)
            # PS-XADC returns the previous command's conversion on the next
            # write: issue twice, discard the first output, take the fresh one.
            self._xadc_drain()
            _w32(self._xadc, 0x110, cmd)
            time.sleep(0.0015)
            self._xadc_drain()
            _w32(self._xadc, 0x110, cmd)
            time.sleep(0.0015)
            for _ in range(50):
                if _r32(self._xadc, 0x10C) & 0x0000F000:
                    d = _r32(self._xadc, 0x114)
                    self._xadc_drain()
                    return (d >> 4) & 0xFFF
                time.sleep(0.0005)
        except Exception:
            pass
        return None

    def _iio_num(self, name):
        try:
            with open('/sys/bus/iio/devices/iio:device0/' + name) as f:
                return float(f.read().strip())
        except Exception:
            return None

    def sample_iio_xadc(self):
        """Non-root XADC fallback via Linux iio sysfs (world readable)."""
        raw = self._iio_num('in_temp0_raw')
        if raw is not None:
            scale = self._iio_num('in_temp0_scale')
            off = self._iio_num('in_temp0_offset')
            if scale is not None and off is not None:
                t = (raw + off) * scale / 1000.0
            else:
                t = raw * 503.975 / 4096.0 - 273.15
            if -50.0 < t < 150.0:
                self.temp = t
        for name, attr in (('vint', 'in_voltage0_vccint'),
                           ('vaux', 'in_voltage1_vccaux'),
                           ('vbram', 'in_voltage2_vccbram')):
            raw = self._iio_num(attr + '_raw')
            if raw is None:
                continue
            scale = self._iio_num(attr + '_scale')
            v = raw * scale / 1000.0 if scale is not None else raw * 3.0 / 4096.0
            if 0.3 < v < 3.0:
                setattr(self, name, v)

    def sample_xadc(self):
        if self._xadc is not None:
            t = self._xadc_raw(0)
            if t is not None and t >= 1000:
                self.temp = t * 503.975 / 4096.0 - 273.15
            for name, ch in (('vint', 1), ('vaux', 2), ('vbram', 6)):
                raw = self._xadc_raw(ch)
                if raw is not None:
                    setattr(self, name, raw * 3.0 / 4096.0)
        if (self._xadc is None or self.temp is None or self.vint is None or
                self.vaux is None or self.vbram is None):
            self.sample_iio_xadc()
        if self._slcr is not None:
            self.f0 = _r32(self._slcr, 0x170)
            self.f1 = _r32(self._slcr, 0x180)
            self.thr1 = _r32(self._slcr, 0x188)
            self.pll = _r32(self._slcr, 0x10C)
            self.iopll = _r32(self._slcr, 0x108)

    def sample(self, dt):
        # ---- NPU ----
        if self._npu is not None:
            cyc = _r32(self._npu, 0x140)
            mac = _r32(self._npu, 0x144)
            legacy = (cyc == 0xDEADBEEF or mac == 0xDEADBEEF)
            if legacy:
                cyc = _r32(self._npu, 0x028)
                mac = _r32(self._npu, 0x024)
                op = _r64(self._npu, 0x01C, 0x020)
            else:
                op = _r64(self._npu, 0x148, 0x14C)
            cur = {'cyc': cyc, 'mac': mac, 'op': op,
                   'st': _r32(self._npu, 0x008), 'kst': _r32(self._npu, 0x014),
                   'stall': _r32(self._npu, 0x018), 'run': _r32(self._npu, 0x034),
                   'wc': _r32(self._npu, 0x064)}
            self.npu_ok = _r32(self._npu, 0x000) == 0x4E505531
            self.npu_legacy = legacy
            if self.prev_npu is not None and dt > 0:
                dcyc = (cyc - self.prev_npu['cyc']) & 0xFFFFFFFF
                dmac = (mac - self.prev_npu['mac']) & 0xFFFFFFFF
                dop = (op - self.prev_npu['op']) & 0xFFFFFFFFFFFFFFFF
                if legacy:
                    # reset-per-run counters: last-run instantaneous estimate
                    self.npu_freq = 0.0
                    run = cur['run']
                    self.npu_pct = min(100.0, 100.0 * mac / run) if run else 0.0
                    self.npu_tops = 0.0
                else:
                    self.npu_freq = (dcyc / dt) / 1e6 if dcyc else 0.0
                    self.npu_pct = min(100.0, 100.0 * dmac / dcyc) if dcyc else 0.0
                    self.npu_tops = (2.0 * dop / dt) / 1e12
            elif not legacy:
                self.npu_pct = min(100.0, 100.0 * mac / cyc) if cyc else 0.0
            self.prev_npu = cur
            self.npu = cur
        # ---- MicroBlaze mailbox ----
        if self._mbx is not None:
            magic = _r32(self._mbx, 0x18)
            hb = _r32(self._mbx, 0x08)
            busy = _r32(self._mbx, 0x2C)
            total = _r32(self._mbx, 0x30)
            cur = {'magic': magic, 'hb': hb, 'ack': _r32(self._mbx, 0x04),
                   'prog': _r32(self._mbx, 0x10), 'head': _r32(self._mbx, 0x20),
                   'tail': _r32(self._mbx, 0x24), 'mst': _r32(self._mbx, 0x28),
                   'busy': busy, 'total': total, 'jobs': _r32(self._mbx, 0x34)}
            self.mb_online = (magic == 0x4D420003)
            self.mb_freq = self.npu_freq
            if self.prev_mb is not None and dt > 0:
                dh = (hb - self.prev_mb['hb']) & 0xFFFFFFFF
                dbu = (busy - self.prev_mb['busy']) & 0xFFFFFFFF
                dto = (total - self.prev_mb['total']) & 0xFFFFFFFF
                self.mb_hb = dh / dt
                self.mb_pct = min(100.0, 100.0 * dbu / dto) if (self.mb_online and dto) else None
            self.prev_mb = cur
            self.mb = cur
        self.sample_xadc()

class Sampler:
    def __init__(self):
        self.cpu_hist = deque(maxlen=16)      # (t, {key: times})
        self.prev_disk = None
        self.prev_net = None
        self.prev_irq = None
        self.prev_t = None
        self.cpu = 0.0
        self.cores = []
        self.mem = {}
        self.mem_pct = 0.0
        self.disk = {'name': 'mmcblk0', 'r': 0.0, 'w': 0.0}
        self.disk_busy = 0.0
        self.net = {'name': '-', 'rx': 0.0, 'tx': 0.0}
        self.load = (0.0, 0.0, 0.0)
        self.uptime = 0.0
        self.hist = {'cpu': deque(maxlen=HIST), 'mem': deque(maxlen=HIST),
                     'disk': deque(maxlen=HIST), 'net': deque(maxlen=HIST),
                     'npu': deque(maxlen=HIST), 'mb': deque(maxlen=HIST),
                     'thermal': deque(maxlen=HIST)}
        self.hist_core = [deque(maxlen=HIST) for _ in range(4)]
        self.hw = HwMon()
        self.npu_ok = False
        self.npu_legacy = False
        self.npu_freq = 0.0
        self.npu_pct = 0.0
        self.npu_tops = 0.0
        self.npu = {}
        self.mb_online = False
        self.mb_pct = None
        self.mb_hb = 0.0
        self.mb_freq = 0.0
        self.mb = {}
        self.temp = None
        self.vint = None
        self.vaux = None
        self.vbram = None
        self.f0 = self.f1 = self.thr1 = self.pll = self.iopll = 0
        self.thermal_pct = 0.0
        self.hw_denied = False

    def step(self):
        now = time.time()
        cur = cpu_times()
        self.cpu_hist.append((now, dict(cur)))
        old = None
        for (t, sample) in self.cpu_hist:
            if now - t >= CPU_WINDOW:
                old = sample
        if old is None and len(self.cpu_hist) > 1:
            old = self.cpu_hist[0][1]
        vals = {}
        for key, v in cur:
            vals[key] = pct(old.get(key) if old else None, v)
        self.cpu = vals.get('cpu', 0.0)
        names = sorted(k for k in vals if k != 'cpu')
        self.cores = [vals[k] for k in names]

        self.mem = meminfo()
        used = self.mem.get('MemTotal', 1) - self.mem.get('MemAvailable', 0)
        self.mem_pct = 100.0 * used / max(1, self.mem.get('MemTotal', 1))

        d = diskstat()
        self.disk_busy = 0.0
        if d and self.prev_disk and self.prev_t:
            dt = max(now - self.prev_t, 0.05)
            self.disk = {'name': 'mmcblk0',
                         'r': (d['rsect'] - self.prev_disk['rsect']) * 512 / dt,
                         'w': (d['wsect'] - self.prev_disk['wsect']) * 512 / dt}
            self.disk_busy = min(100.0, (d['ticks'] - self.prev_disk['ticks']) / (dt * 1000.0) * 100.0)
        self.prev_disk = d

        n = netstat()
        irq = uart_irq() if n is None else None
        if n is not None:
            if self.prev_net and self.prev_t:
                dt = max(now - self.prev_t, 0.05)
                self.net = {'kind': 'net', 'name': n['name'],
                            'rx': (n['rx'] - self.prev_net['rx']) / dt,
                            'tx': (n['tx'] - self.prev_net['tx']) / dt}
            else:
                self.net = {'kind': 'net', 'name': n['name'], 'rx': 0.0, 'tx': 0.0}
            self.net_pct = min(100.0, (self.net['rx'] + self.net['tx']) / 12500000.0 * 100.0)
            self.prev_net = n
        elif irq is not None:
            rate = 0.0
            if self.prev_irq is not None and self.prev_t:
                rate = max(0.0, (irq - self.prev_irq) / max(now - self.prev_t, 0.05))
            self.prev_irq = irq
            self.prev_net = None
            self.net = {'kind': 'tty', 'name': 'ttyPS0', 'irq': rate,
                        'rx': rate * 32.0, 'tx': 0.0}
            self.net_pct = min(100.0, rate * 32.0 / 92160.0 * 100.0)
        else:
            self.net = {'kind': 'none', 'name': '-', 'rx': 0.0, 'tx': 0.0}
            self.net_pct = 0.0
            self.prev_net = None
            self.prev_irq = None

        self.load = os.getloadavg()
        self.uptime = float(rd('/proc/uptime').split()[0])
        self.freq = cpu_freq_mhz()
        self.model = cpu_model()
        hw_dt = max(0.05, now - self.prev_t) if self.prev_t else 0.05
        self.prev_t = now

        hw = self.hw
        hw.sample(hw_dt)
        self.npu_ok = hw.npu_ok; self.npu_legacy = hw.npu_legacy
        self.npu_freq = hw.npu_freq; self.npu_pct = hw.npu_pct
        self.npu_tops = hw.npu_tops; self.npu = hw.npu
        self.mb_online = hw.mb_online; self.mb_pct = hw.mb_pct
        self.mb_hb = hw.mb_hb; self.mb_freq = hw.mb_freq; self.mb = hw.mb
        self.temp = hw.temp; self.vint = hw.vint; self.vaux = hw.vaux; self.vbram = hw.vbram
        self.f0 = hw.f0; self.f1 = hw.f1; self.thr1 = hw.thr1
        self.pll = hw.pll; self.iopll = hw.iopll
        self.hw_denied = hw.mem_denied
        self.thermal_pct = self.temp if self.temp is not None else 0.0

        self.hist['cpu'].append(self.cpu)
        self.hist['mem'].append(self.mem_pct)
        self.hist['disk'].append(self.disk_busy)
        self.hist['net'].append(getattr(self, 'net_pct', 0.0))
        self.hist['npu'].append(self.npu_pct)
        self.hist['mb'].append(self.mb_pct if self.mb_pct is not None else 0.0)
        self.hist['thermal'].append(self.thermal_pct)
        for i, c in enumerate(self.cores[:4]):
            self.hist_core[i].append(c)

def fmt_rate(b):
    if b >= 1048576:
        return '%.1f MB/s' % (b / 1048576.0)
    if b >= 1024:
        return '%.1f kB/s' % (b / 1024.0)
    return '%d B/s' % int(b)

def fmt_up(s):
    s = int(s)
    d, s = divmod(s, 86400)
    h, s = divmod(s, 3600)
    m, s = divmod(s, 60)
    return '%dd %02d:%02d' % (d, h, m) if d else '%02d:%02d:%02d' % (h, m, s)

def spark(vals, width, vmax=None):
    v = list(vals)[-width:]
    vmax = vmax or max(v) or 1.0
    out = [' '] * width
    n = min(width, len(v))
    off = width - n
    for i, x in enumerate(v[-width:]):
        k = int(max(0.0, min(1.0, x / vmax)) * (len(SPARK) - 1) + 0.5)
        out[off + i] = SPARK[k]
    return ''.join(out)

def graph(vals, width, height, vmax=None):
    v = list(vals)[-width:]
    vmax = vmax or max(v) or 1.0
    grid = [[0] * width for _ in range(height)]
    n = min(width, len(v))
    off = width - n
    dots = (0x40 | 0x80, 0x04 | 0x20, 0x02 | 0x10, 0x01 | 0x08)
    for i, x in enumerate(v[-width:]):
        sub = int(max(0.0, min(1.0, x / vmax)) * height * 4 + 0.5)
        if sub == 0:
            sub = 1
        for k in range(sub):
            grid[height - 1 - k // 4][off + i] |= dots[k % 4]
    return [''.join(chr(0x2800 + c) if c else ' ' for c in r) for r in grid]

def tier_max(p):
    for t in (20.0, 40.0, 60.0, 80.0, 100.0):
        if p <= t:
            return t
    return 100.0

def dev_index(name):
    return {'CPU': 0, 'Memory': 1, 'NPU': 2, 'MicroBlaze': 3, 'Thermal': 4,
            'Disk': 5, 'Network': 6, 'Serial': 6}.get(name, 0)

BASE_RGB = (
    (159, 216, 236),   # CPU    light blue
    (199, 222, 242),   # Memory pale blue
    (255, 214, 170),   # NPU    light amber
    (170, 235, 200),   # MB     mint
    (255, 190, 190),   # Thermal warm coral
    (205, 233, 164),   # Disk   light green
    (246, 201, 218),   # Serial pink
)
WHITE = (255, 255, 255)

def mix(rgb, t):
    return (int(rgb[0] + (255 - rgb[0]) * t + 0.5),
            int(rgb[1] + (255 - rgb[1]) * t + 0.5),
            int(rgb[2] + (255 - rgb[2]) * t + 0.5))

def color(c):
    if isinstance(c, tuple):
        return c
    if 2 <= c <= 5:
        return BASE_RGB[c - 2]
    return WHITE

def grad_rgb(dev, row, height, tmax=0.75):
    if height <= 1:
        t = 0.0
    else:
        t = tmax * (height - 1 - row) / float(height - 1)
    return mix(BASE_RGB[dev], t)

def graph_tops(vals, width, height, vmax):
    v = list(vals)[-width:]
    n = min(width, len(v))
    off = width - n
    tops = [height - 1] * width
    for i, x in enumerate(v[-width:]):
        sub = int(max(0.0, min(1.0, x / vmax)) * height * 4 + 0.5)
        if sub == 0:
            sub = 1
        tops[off + i] = height - 1 - (sub - 1) // 4
    return tops

def nice_max(vals, floor=2.0, cap=100.0):
    m = max(vals) if vals else 0.0
    m = max(m * 1.2, floor)
    for step in (1, 2, 5, 10, 20, 25, 50, 100):
        if m <= step:
            return float(min(cap, step))
    return float(cap)

def put(c, y, x, s, col=6):
    col = color(col)
    for ch in s:
        if 0 <= y < len(c) and 0 <= x < len(c[0]):
            c[y][x] = (ch, col)
        x += 1

def pane(c, x0, y0, x1, y1, col=1, shared=None, outer=False):
    col = color(col)
    for x in range(x0 + 1, x1):
        c[y0][x] = ('─', col)
        c[y1][x] = ('─', col)
    if shared == 'right':
        c[y0][x0] = ('┌' if y0 == 0 else '├', col)
        c[y1][x0] = ('└' if y1 == len(c) - 1 else '├', col)
        c[y0][x1] = ('┤', col)
        c[y1][x1] = ('┤', col)
        for y in range(y0 + 1, y1):
            c[y][x0] = ('│', col)
    elif shared == 'left':
        c[y0][x1] = ('┤' if outer else '┐', col)
        c[y1][x1] = ('┤' if outer else '┘', col)
        c[y0][x0] = ('├', col)
        c[y1][x0] = ('├', col)
        for y in range(y0 + 1, y1):
            c[y][x1] = ('│', col)
    else:
        for y in range(y0 + 1, y1):
            c[y][x0] = ('│', col)
            c[y][x1] = ('│', col)
        c[y0][x0] = ('┌', col)
        c[y0][x1] = ('┐', col)
        c[y1][x0] = ('└', col)
        c[y1][x1] = ('┘', col)

def left_vis(h):
    """Number of device rows visible in the left column (4 or 5).

    Four rows in normal 30-39 line terminals so each preview graph stays
    roomy; five rows on taller screens (>= 40 lines).
    """
    return 5 if h >= 40 else 4

def fix_scroll(sel, top, vis, ndev):
    """Keep selected device inside the [top, top+vis) window."""
    if sel < top:
        top = sel
    elif sel >= top + vis:
        top = sel - vis + 1
    return max(0, min(max(0, ndev - vis), top))

def render(s, sel, w, h, top=0):
    c = [[(' ', WHITE)] * w for _ in range(h)]
    left = max(24, min(32, w // 3))
    pane(c, 0, 0, w - 1, h - 1, 1)

    net_label = 'Serial' if s.net.get('kind') == 'tty' else 'Network'
    devices = [
        ('CPU', s.cpu, s.hist['cpu']),
        ('Memory', s.mem_pct, s.hist['mem']),
        ('NPU', s.npu_pct, s.hist['npu']),
        ('MicroBlaze', s.mb_pct if s.mb_pct is not None else 0.0, s.hist['mb']),
        ('Thermal', s.thermal_pct, s.hist['thermal']),
        ('Disk', s.disk_busy, s.hist['disk']),
        (net_label, getattr(s, 'net_pct', 0.0), s.hist['net']),
    ]
    ndev = len(devices)
    sel = max(0, min(ndev - 1, sel))
    det_top = max(8, h - 7)
    vis = min(ndev, left_vis(h))
    top = fix_scroll(sel, top, vis, ndev)
    left_rows = [i * (h - 1) // vis for i in range(vis)] + [h - 1]
    # Small terminals: use the same style (sparkline) for every slot so the
    # CPU preview never differs from the other devices.
    use_box = all((left_rows[k + 1] - left_rows[k]) > 4 for k in range(vis))

    # left: a scrollable window of device boxes sharing the outer border
    for slot in range(vis):
        idx = top + slot
        if idx >= ndev:
            break
        y0, y1 = left_rows[slot], left_rows[slot + 1]
        if y0 >= h - 1 or y1 <= y0:
            break
        pane(c, 0, y0, left, y1, 1, 'right')
        name, p, hist = devices[idx]
        dev = idx
        col = 2 + dev
        mark = '>' if idx == sel else ' '
        if y0 + 1 < y1:
            put(c, y0 + 1, 2, ('%s %s' % (mark, name))[:left - 10], 6)
            if name == 'Thermal':
                pctxt = ('%5.1f°C' % p) if s.temp is not None else '   --  '
            elif name == 'NPU' and (not s.npu_ok or s.npu_legacy):
                pctxt = '%5.1f%%' % p if s.npu_ok else '   --  '
            elif name == 'MicroBlaze' and (not s.mb_online or s.mb_pct is None):
                pctxt = '   --  '
            else:
                pctxt = '%5.1f%%' % p
            put(c, y0 + 1, max(2, left - len(pctxt) - 2), pctxt, 6)
        vmax = 100.0
        if use_box:
            pane(c, 2, y0 + 2, left - 2, y1 - 1, 1)
            gy0 = y0 + 3
            gh = max(1, y1 - 2 - gy0 + 1)
            gw = max(1, left - 7)
            g = graph(hist, gw, gh, vmax)
            for j, r in enumerate(g):
                for xx, ch in enumerate(r):
                    if ch != ' ':
                        c[gy0 + j][4 + xx] = (ch, BASE_RGB[dev])
        elif y1 - y0 > 2:
            put(c, y1 - 1, 2, spark(hist, left - 4, vmax), col)

    # right: title bar, graph box, details box
    sel = max(0, min(ndev - 1, sel))
    name, p, hist = devices[sel]
    dev = sel
    col = 2 + dev
    pane(c, left, 0, w - 1, 2, 1, 'left', True)

    if name == 'CPU':
        t_left, t_right = 'CPU', 'AMD Xilinx ZYNQ-7000 Series'
    elif name == 'Memory':
        t_left, t_right = 'Memory', '1GB DDR3'
    elif name == 'NPU':
        t_left, t_right = 'NPU', '64x48 INT8 GEMM'
    elif name == 'MicroBlaze':
        t_left, t_right = 'MicroBlaze', 'AXI-Lite Coprocessor'
    elif name == 'Thermal':
        t_left, t_right = 'Thermal / Power', 'XADC · ZYNQ-7000'
    else:
        t_left, t_right = name, ''
    put(c, 1, left + 2, t_left[:w - left - 6], 6)
    if t_right:
        rx = (w - 1) - 2 - len(t_right)
        if rx > left + 2 + len(t_left) + 1:
            put(c, 1, rx, t_right, 6)

    pane(c, left, 2, w - 1, det_top, 1, 'left', True)
    iy = 3
    cpu_dual = name == 'CPU' and len(s.cores) >= 2
    inner_top = iy
    inner_bot = det_top - 1
    pane(c, left + 2, inner_top, w - 2, inner_bot, 1)
    ih = max(1, inner_bot - inner_top - 1)

    if cpu_dual:
        mid = (left + w) // 2
        for y in range(inner_top + 1, inner_bot):
            c[y][mid] = ('│', 1)
        c[inner_top][mid] = ('┬', 1)
        c[inner_bot][mid] = ('┴', 1)
        for k in range(2):
            x0 = (left + 3) if k == 0 else (mid + 1)
            x1 = (mid - 1) if k == 0 else (w - 3)
            gw = max(1, x1 - x0 + 1)
            g = graph(s.hist_core[k], gw, ih, 100.0)
            tops = graph_tops(s.hist_core[k], gw, ih, 100.0)
            for j, r in enumerate(g):
                y = inner_top + 1 + j
                if y >= inner_bot:
                    break
                for xx, ch in enumerate(r):
                    if ch != ' ':
                        c[y][x0 + xx] = (ch, grad_rgb(dev, j, len(g)))
    else:
        recent = list(hist)[-(w - left - 8):]
        peak = max(recent) if recent else 0.0
        if name == 'Memory':
            vmax = 100.0
        elif name == 'Disk':
            vmax = min(100.0, max(0.8, peak * 1.1))
        else:
            vmax = min(100.0, max(1.0, peak * 1.1))
        x0 = left + 3
        gw = max(1, w - 3 - x0)
        g = graph(hist, gw, ih, vmax)
        tops = graph_tops(hist, gw, ih, vmax)
        for j, r in enumerate(g):
            y = inner_top + 1 + j
            if y >= inner_bot:
                break
            for xx, ch in enumerate(r):
                if ch != ' ':
                    c[y][x0 + xx] = (ch, grad_rgb(dev, j, len(g)))

    # details
    pane(c, left, det_top, w - 1, h - 1, 1, 'left', True)
    if name == 'CPU':
        f = getattr(s, 'freq', 0.0)
        det = ['ARM Cortex-A9',
               'Speed %.0f MHz    Cores %d' % (f, len(s.cores)),
               'Load %.2f  %.2f  %.2f' % (s.load[0], s.load[1], s.load[2]),
               'Uptime %s' % fmt_up(s.uptime)]
    elif name == 'Memory':
        mt = s.mem.get('MemTotal', 0) // 1048576
        mu = (s.mem.get('MemTotal', 0) - s.mem.get('MemAvailable', 0)) // 1048576
        mf = s.mem.get('MemFree', 0) // 1048576
        ca = s.mem.get('Cached', 0) // 1048576
        bu = s.mem.get('Buffers', 0) // 1048576
        st = s.mem.get('SwapTotal', 0) // 1048576
        su = (s.mem.get('SwapTotal', 0) - s.mem.get('SwapFree', 0)) // 1048576
        det = ['1GB DDR3    %d MB total' % mt,
               'Speed 1066 MHz',
               'Used %d MB    Free %d MB' % (mu, mf),
               'Cached %d MB    Buffers %d MB' % (ca, bu),
               'Swap %d / %d MB' % (su, st)]
    elif name == 'NPU':
        n = s.npu
        if not s.npu_ok:
            if getattr(s, 'hw_denied', False):
                det = ['No /dev/mem access (run perfmon as root)',
                       'NPU hardware telemetry unavailable']
            else:
                det = ['NPU PL not responding', 'Check bitstream / PL clock']
        elif s.npu_legacy:
            det = ['Legacy V4.2 bitstream (no free perf counters)',
                   'Instantaneous MAC/cycle %.1f%%' % s.npu_pct,
                   'Run %d cyc  KSTEP %d / STALL %d' % (n.get('run', 0), n.get('kst', 0), n.get('stall', 0)),
                   'W_CACHE %d step' % n.get('wc', 0),
                   'Rebuild with V4.3 RTL for FCLK0/util/TOPS']
        else:
            det = ['64x48 INT8 GEMM    FCLK0 %.2f MHz' % s.npu_freq,
                   'Utilization %.1f%%    Effective %.3f TOPS' % (s.npu_pct, s.npu_tops),
                   'Status %s    W_CACHE %d step' % ('busy' if (n.get('st') or 0) & 1 else 'idle', n.get('wc', 0)),
                   'Last run %d cyc    KSTEP %d / STALL %d' % (n.get('run', 0), n.get('kst', 0), n.get('stall', 0)),
                   'Cumulative MAC ops %d' % n.get('op', 0)]
    elif name == 'MicroBlaze':
        m = s.mb
        if not s.mb_online:
            if getattr(s, 'hw_denied', False):
                det = ['No /dev/mem access (run perfmon as root)',
                       'MicroBlaze mailbox telemetry unavailable']
            else:
                det = ['Mailbox offline (firmware not loaded)',
                       'magic 0x%08x' % (m.get('magic', 0),),
                       'FCLK0 %.2f MHz' % s.npu_freq if s.npu_freq else 'FCLK0 n/a']
        else:
            mst = m.get('mst', 0)
            state = 'error' if (mst & 2) else ('running' if (mst & 1) else 'ready')
            util = ('%.1f%%' % s.mb_pct) if s.mb_pct is not None else 'n/a (old firmware)'
            det = ['MicroBlaze @ FCLK0 %.2f MHz' % s.npu_freq if s.npu_freq else 'MicroBlaze @ FCLK0 n/a',
                   'Utilization %s    Jobs %d' % (util, m.get('jobs', 0)),
                   'Heartbeat %.0f/s    State %s' % (s.mb_hb, state),
                   'Layer %d / queue %d / %d    ACK 0x%08x' % (m.get('prog', 0), m.get('head', 0), m.get('tail', 0), m.get('ack', 0)),
                   'Busy %d / Total %d cyc' % (m.get('busy', 0), m.get('total', 0))]
    elif name == 'Thermal':
        if getattr(s, 'hw_denied', False) and s.temp is None:
            det = ['No /dev/mem access (run perfmon as root)',
                   'XADC temperature / voltage unavailable']
        else:
            det = [
                ('Die temperature %.2f C' % s.temp) if s.temp is not None else 'Die temperature n/a',
                ('VCCINT %.3f V    VCCAUX %.3f V' % (s.vint, s.vaux)) if (s.vint is not None and s.vaux is not None) else 'VCCINT / VCCAUX n/a',
                ('VCCBRAM %.3f V' % s.vbram) if s.vbram is not None else 'VCCBRAM n/a',
            ]
            if getattr(s, 'hw_denied', False):
                det.append('FCLK/PLL/IO lock: need /dev/mem (root)')
            else:
                det += [
                    'FCLK0 0x%08x    FCLK1 0x%08x' % (s.f0, s.f1),
                    'THR1 0x%08x    PLL 0x%08x    IO lock %d' % (s.thr1, s.pll, (s.pll >> 2) & 1),
                ]
    elif name == 'Disk':
        v = os.statvfs('/')
        tot = v.f_blocks * v.f_frsize // 1048576
        free = v.f_bavail * v.f_frsize // 1048576
        det = ['%s' % s.disk['name'],
               'Read %s    Write %s' % (fmt_rate(s.disk['r']), fmt_rate(s.disk['w'])),
               'Root %d MB free / %d MB' % (free, tot),
               'Busy %.1f%%' % s.disk_busy]
    elif s.net.get('kind') == 'tty':
        det = ['ttyPS0    921600 baud    8N1',
               'IRQ/s %.0f' % s.net.get('irq', 0.0),
               'Est. receive %s' % fmt_rate(s.net['rx'])]
    elif s.net.get('kind') == 'net':
        det = ['Interface %s' % s.net['name'],
               'Receive %s' % fmt_rate(s.net['rx']),
               'Send %s' % fmt_rate(s.net['tx'])]
    else:
        det = ['No network interface']
    for i, line in enumerate(det):
        if det_top + 1 + i < h - 1:
            put(c, det_top + 1 + i, left + 2, line[:w - left - 4], 6)

    # divider last: junctions must win over the pane corners
    left_rows = set(left_rows)
    right_rows = {0, 2, det_top, h - 1}
    for y in range(1, h - 1):
        c[y][left] = ('│', 1)
    for y in left_rows | right_rows:
        if not (0 <= y < h):
            continue
        inL = y in left_rows
        inR = y in right_rows
        if y == 0:
            c[y][left] = ('┬', 1)
        elif y == h - 1:
            c[y][left] = ('┴', 1)
        elif inL and inR:
            c[y][left] = ('┼', 1)
        elif inL:
            c[y][left] = ('┤', 1)
        else:
            c[y][left] = ('├', 1)
    # scroll indicators on the divider when the 7-device list is windowed
    if top > 0:
        c[1][left] = ('▲', 1)
    if top + vis < ndev:
        c[h - 2][left] = ('▼', 1)
    c[0][w - 1] = ('┐', 1)
    c[h - 1][w - 1] = ('┘', 1)
    return c

def draw(out, grid):
    parts = ['\x1b[H']
    for y, row in enumerate(grid):
        parts.append('\x1b[%d;1H' % (y + 1))
        x = 0
        n = len(row)
        while x < n:
            rgb = row[x][1]
            run = row[x][0]
            x += 1
            while x < n and row[x][1] == rgb:
                run += row[x][0]
                x += 1
            cr = color(rgb)
            parts.append('\x1b[38;2;%d;%d;%dm%s' % (cr[0], cr[1], cr[2], run))
    parts.append('\x1b[0m')
    out.write(''.join(parts))
    out.flush()

def main():
    dump = '--dump' in sys.argv
    dsel = 0
    if dump:
        i = sys.argv.index('--dump')
        if i + 1 < len(sys.argv) and sys.argv[i + 1].isdigit():
            dsel = int(sys.argv[i + 1])
    s = Sampler()
    s.step()
    if dump:
        time.sleep(CPU_WINDOW + 0.1)
        s.step()
        try:
            w = int(os.environ.get('COLUMNS', '80'))
            h = int(os.environ.get('LINES', '24'))
        except ValueError:
            w, h = 80, 24
        grid = render(s, dsel, w, h)
        print('\n'.join(''.join(ch for ch, _ in row) for row in grid))
        return

    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    out = sys.stdout
    out.write('\x1b[?1049h\x1b[?25l')
    out.flush()
    sel = 0
    top = 0
    last = 0.0
    buf = b''
    known_seq = (b'\x1b[A', b'\x1bOA', b'\x1b[B', b'\x1bOB',
                 b'\x1b[5~', b'\x1b[6~', b'\x1b[H', b'\x1b[1~', b'\x1bOH',
                 b'\x1b[F', b'\x1b[4~', b'\x1bOF')

    def win_vis():
        sz = shutil.get_terminal_size((80, 24))
        return min(DEV_N, left_vis(max(12, sz.lines)))

    try:
        tty.setraw(fd)
        while True:
            now = time.time()
            wait = min(0.1, max(0.0, INTERVAL - (now - last)))
            r, _, _ = select.select([sys.stdin], [], [], wait)
            redraw = False
            quit_ = False
            if r:
                buf += os.read(fd, 32)
                while buf:
                    if buf.startswith(b'\x1b[A') or buf.startswith(b'\x1bOA') or buf[:1] in (b'k', b'K'):
                        buf = buf[(3 if buf[:1] == b'\x1b' else 1):]
                        sel = (sel - 1) % DEV_N
                        redraw = True
                    elif buf.startswith(b'\x1b[B') or buf.startswith(b'\x1bOB') or buf[:1] in (b'j', b'J'):
                        buf = buf[(3 if buf[:1] == b'\x1b' else 1):]
                        sel = (sel + 1) % DEV_N
                        redraw = True
                    elif buf.startswith(b'\x1b[5~'):
                        buf = buf[4:]
                        sel = max(0, sel - win_vis())
                        redraw = True
                    elif buf.startswith(b'\x1b[6~'):
                        buf = buf[4:]
                        sel = min(DEV_N - 1, sel + win_vis())
                        redraw = True
                    elif buf.startswith(b'\x1b[H') or buf.startswith(b'\x1bOH'):
                        buf = buf[3:]
                        sel = 0
                        redraw = True
                    elif buf.startswith(b'\x1b[1~'):
                        buf = buf[4:]
                        sel = 0
                        redraw = True
                    elif buf.startswith(b'\x1b[F') or buf.startswith(b'\x1bOF'):
                        buf = buf[3:]
                        sel = DEV_N - 1
                        redraw = True
                    elif buf.startswith(b'\x1b[4~'):
                        buf = buf[4:]
                        sel = DEV_N - 1
                        redraw = True
                    elif buf[:1] in (b'q', b'\x03'):
                        quit_ = True
                        buf = b''
                    elif buf[:1].isdigit():
                        d = int(buf[:1])
                        if 1 <= d <= DEV_N:
                            sel = d - 1
                            redraw = True
                        buf = buf[1:]
                    elif buf[:1] == b'\x1b':
                        if any(k.startswith(buf) for k in known_seq):
                            break
                        if len(buf) == 1:
                            break
                        if buf.startswith(b'\x1b['):
                            # Unknown CSI sequence (e.g. SGR mouse wheel):
                            # consume it up to its final byte 0x40..0x7e so
                            # stray digits cannot trigger device selection.
                            end = None
                            for i in range(2, len(buf)):
                                if 0x40 <= buf[i] <= 0x7e:
                                    end = i + 1
                                    break
                            if end is None:
                                if len(buf) < 16:
                                    break
                                buf = buf[1:]
                                continue
                            seq = buf[:end]
                            if seq.startswith(b'\x1b[<'):
                                try:
                                    btn = int(seq[3:-1].decode('ascii').split(';')[0])
                                    if btn & 0x40:
                                        if (btn & 3) == 0:
                                            sel = (sel - 1) % DEV_N
                                            redraw = True
                                        elif (btn & 3) == 1:
                                            sel = (sel + 1) % DEV_N
                                            redraw = True
                                except Exception:
                                    pass
                            buf = buf[end:]
                        elif buf.startswith(b'\x1bO'):
                            if len(buf) < 3:
                                break
                            buf = buf[3:]
                        else:
                            buf = buf[1:]
                    else:
                        buf = buf[1:]
            if quit_:
                break
            now = time.time()
            if now - last >= INTERVAL:
                s.step()
                last = now
                redraw = True
            if not redraw:
                continue
            sz = shutil.get_terminal_size((80, 24))
            w = max(40, sz.columns)
            h = max(12, sz.lines)
            vis = min(DEV_N, left_vis(h))
            top = fix_scroll(sel, top, vis, DEV_N)
            draw(out, render(s, sel, w, h, top))
    finally:
        out.write('\x1b[0m\x1b[?25h\x1b[?1049l')
        out.flush()
        termios.tcsetattr(fd, termios.TCSADRAIN, old)

if __name__ == '__main__':
    main()
