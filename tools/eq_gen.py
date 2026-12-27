#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
LX06 TAS5805M EQ coefficient generator (v6 professional presets).

Format (verified against eq_stock.txt / taseq):
  30 lines: "L|R <0..14> b0 b1 b2 (-a1) (-a2)", hex Q4.27
  (1.0 == 0x08000000), H(z) = (b0+b1 z^-1+b2 z^-2)/(1-a1 z^-1-a2 z^-2).
  Right channel is pass-through (single woofer on left), bit-exact with stock.

Loudness convention (shared with /usr/bin/loudness_guard):
  L3  = loudness LOW shelf  (120 Hz), base gain per preset + extra by volume
  L10 = loudness HIGH shelf (8000 Hz), base gain per preset + extra by volume
  Generator pre-renders full 30-line files per preset x attenuation step into
  loudness/eq_<preset>_loud<atten>.txt because taseq only writes whole files.
  Loudness files are NOT re-normalised: the extra shelf gain is paid for by
  the softvol attenuation headroom (extra <= attenuation at every step).

Usage: python3 eq_gen.py [--out-dir DIR] [--stock eq_stock.txt] [--report eq_report.md]
"""
import argparse, cmath, copy, math, os, sys

FS = 48000.0
Q27 = 1 << 27
FREQS = [30, 40, 50, 70, 100, 150, 200, 500, 1000, 1600, 2500, 5000, 8000, 12500, 16000]

# ---------------------------------------------------------------- RBJ biquads
def _w(f): return 2.0 * math.pi * f / FS

def biquad(kind, f, gain_db=0.0, q=0.7071, shelf_s=None):
    """Return (b0,b1,b2,a1,a2) with a0 normalised to 1. RBJ Audio EQ Cookbook."""
    w = _w(f); cw, sw = math.cos(w), math.sin(w)
    A = 10.0 ** (gain_db / 40.0)
    if kind in ("lowshelf", "highshelf") and shelf_s is not None:
        alpha = sw / 2.0 * math.sqrt((A + 1.0 / A) * (1.0 / shelf_s - 1.0) + 2.0)
    else:
        alpha = sw / (2.0 * q)
    if kind == "hpf":
        b0, b1, b2 = (1 + cw) / 2, -(1 + cw), (1 + cw) / 2
        a0, a1, a2 = 1 + alpha, -2 * cw, 1 - alpha
    elif kind == "peaking":
        b0, b1, b2 = 1 + alpha * A, -2 * cw, 1 - alpha * A
        a0, a1, a2 = 1 + alpha / A, -2 * cw, 1 - alpha / A
    elif kind == "lowshelf":
        t = 2 * math.sqrt(A) * alpha
        b0 = A * ((A + 1) - (A - 1) * cw + t)
        b1 = 2 * A * ((A - 1) - (A + 1) * cw)
        b2 = A * ((A + 1) - (A - 1) * cw - t)
        a0 = (A + 1) + (A - 1) * cw + t
        a1 = -2 * ((A - 1) + (A + 1) * cw)
        a2 = (A + 1) + (A - 1) * cw - t
    elif kind == "highshelf":
        t = 2 * math.sqrt(A) * alpha
        b0 = A * ((A + 1) + (A - 1) * cw + t)
        b1 = -2 * A * ((A - 1) + (A + 1) * cw)
        b2 = A * ((A + 1) + (A - 1) * cw - t)
        a0 = (A + 1) - (A - 1) * cw + t
        a1 = 2 * ((A - 1) - (A + 1) * cw)
        a2 = (A + 1) - (A - 1) * cw - t
    elif kind == "pass":
        return (1.0, 0.0, 0.0, 0.0, 0.0)
    else:
        raise ValueError(kind)
    return (b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0)

# ---------------------------------------------------------------- file IO
def parse_coeff_file(path):
    """Return {'L':[15 x (b0,b1,b2,a1,a2) float], 'R':[...]} dequantised."""
    out = {"L": [None] * 15, "R": [None] * 15}
    with open(path) as fh:
        for line in fh:
            p = line.split()
            if len(p) != 7 or p[0] not in "LR":
                continue
            vals = []
            for h in p[2:]:
                v = int(h, 16)
                if v >= 1 << 31:
                    v -= 1 << 32
                vals.append(v / Q27)
            b0, b1, b2, neg_a1, neg_a2 = vals
            out[p[0]][int(p[1])] = (b0, b1, b2, -neg_a1, -neg_a2)
    if any(s is None for s in out["L"] + out["R"]):
        raise ValueError("incomplete coeff file: " + path)
    return out

def quantise(c):
    v = int(round(c * Q27))
    v = max(-(1 << 31), min((1 << 31) - 1, v))
    return v

def dequantise(v):
    return v / Q27

def sections_to_text(left, right):
    lines = []
    for side, secs in (("L", left), ("R", right)):
        for i, (b0, b1, b2, a1, a2) in enumerate(secs):
            vals = [quantise(x) for x in (b0, b1, b2, -a1, -a2)]
            lines.append("%s %2d %s" % (side, i, " ".join("%08x" % (v & 0xFFFFFFFF) for v in vals)))
    return "\n".join(lines) + "\n"

def quantised_sections(secs):
    out = []
    for b0, b1, b2, a1, a2 in secs:
        q = [dequantise(quantise(x)) for x in (b0, b1, b2, -a1, -a2)]
        out.append((q[0], q[1], q[2], -q[3], -q[4]))
    return out

# ---------------------------------------------------------------- analysis
def response_db(secs, freq):
    z = cmath.exp(-2j * math.pi * freq / FS)
    h = 1.0 + 0j
    for b0, b1, b2, a1, a2 in secs:
        h *= (b0 + b1 * z + b2 * z * z) / (1 + a1 * z + a2 * z * z)
    return 20 * math.log10(abs(h)) if abs(h) > 0 else -999.0

def dense_grid():
    return [20.0 * (1000.0 ** (i / 600.0)) for i in range(601)]  # 20Hz..20kHz log

def peak_db(secs):
    return max(response_db(secs, f) for f in dense_grid())

def pole_radius(sec):
    _, _, _, a1, a2 = sec
    disc = cmath.sqrt(a1 * a1 - 4 * a2)
    return max(abs((-a1 + disc) / 2), abs((-a1 - disc) / 2))

def normalise(secs):
    """Scale section-0 numerator so dense-grid peak == 0 dB. Returns (secs, peak_before)."""
    pk = peak_db(secs)
    g = 10.0 ** (-pk / 20.0)
    out = list(secs)
    b0, b1, b2, a1, a2 = out[0]
    out[0] = (b0 * g, b1 * g, b2 * g, a1, a2)
    return out, pk

# ---------------------------------------------------------------- definitions
# Reverse-engineered stock parameters (v6 plan section 2, table 1.2).
# Used only to reproduce eq_stock.txt and report the deviation.
STOCK_REPRO = [
    ("hpf",     40,    0.0, 0.71),
    ("hpf",     40,    0.0, 0.71),
    ("peaking", 70,    7.0, 1.0),
    ("peaking", 155,   1.5, 1.4),
    ("peaking", 550,   2.5, 1.0),
    ("peaking", 3500, -2.0, 2.6),
    ("peaking", 1740, -6.5, 2.4),
    ("peaking", 1180,  2.0, 4.5),
    ("peaking", 5000,  3.0, 2.4),
    ("peaking", 7500,  3.0, 1.4),
    ("peaking", 13000, 4.0, 1.5),
    ("peaking", 4000,  1.5, 2.6),
    ("peaking", 2700, -2.0, 3.9),
    ("peaking", 900,   1.5, 0.9),
    ("hpf",     40,    0.0, 0.71),
]

def stock_repro_sections():
    return [biquad(k, f, g, q) for k, f, g, q in STOCK_REPRO]

# v6 pro base. Sections 4-9,11-13 keep factory coefficients bit-exact ("raw",
# index into stock L) -- they encode unit/box correction incl. the 1.74kHz
# notch, which must not be re-derived blind. L3/L10 are the loudness shelves.
def pro_sections(stock_l, variant="stock_pro", loud_low_extra=0.0, loud_high_extra=0.0):
    # variant overrides: {section: (kind, freq, gain, q_or_None, shelf_s_or_None)}
    base_low, base_high = 3.0, 2.0          # L3 lowshelf / L10 highshelf base gains
    ov = {}
    if variant == "bass_pro":
        ov = {2: ("peaking", 70, 5.5, 0.9, None)}
        base_low = 4.0
    elif variant == "vocal_pro":
        ov = {13: ("peaking", 900, 3.2, 0.9, None),
              7:  ("peaking", 1180, 2.8, 2.0, None)}
    elif variant == "bright_pro":
        ov = {8: ("peaking", 5000, 5.5, 2.4, None)}
        base_high = 4.0
    elif variant == "warm_pro":
        ov = {8: ("peaking", 5000, 1.5, 2.4, None),
              9: ("peaking", 7500, 1.5, 1.4, None)}
        base_high = 0.5
    elif variant != "stock_pro":
        raise ValueError(variant)

    secs = [None] * 15
    secs[0]  = biquad("hpf", 45, 0.0, 0.518)          # 6th-order Butterworth
    secs[1]  = biquad("hpf", 45, 0.0, 0.707)          # decomposition
    secs[14] = biquad("hpf", 45, 0.0, 1.932)
    secs[2]  = biquad("peaking", 70, 4.0, 0.9)        # was +7dB stock
    secs[3]  = biquad("lowshelf", 120, base_low + loud_low_extra, shelf_s=0.9)
    secs[10] = biquad("highshelf", 8000, base_high + loud_high_extra, shelf_s=0.7)
    for i in (4, 5, 6, 7, 8, 9, 11, 12, 13):
        secs[i] = stock_l[i]                          # factory, bit-exact
    for i, (k, f, g, q, s) in ov.items():
        secs[i] = biquad(k, f, g, q if q else 0.7071, shelf_s=s)
    return secs

PRESETS = ["stock_pro", "bass_pro", "vocal_pro", "bright_pro", "warm_pro"]
# attenuation dB -> (extra low shelf dB, extra high shelf dB); ISO226 approx.
LOUDNESS = [(0, 0.0, 0.0), (10, 2.0, 1.0), (20, 4.0, 2.0),
            (30, 6.0, 3.0), (40, 7.0, 3.5)]

# ---------------------------------------------------------------- main
def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser()
    ap.add_argument("--stock", default=os.path.join(here, "..", "rootfs", "usr", "share", "tas5805m", "eq_stock.txt"))
    ap.add_argument("--out-dir", default=os.path.join(here, "..", "rootfs-v6", "usr", "share", "tas5805m"))
    ap.add_argument("--report", default=os.path.join(here, "eq_report.md"))
    args = ap.parse_args()

    stock = parse_coeff_file(args.stock)
    stock_l, right = stock["L"], stock["R"]
    os.makedirs(os.path.join(args.out_dir, "loudness"), exist_ok=True)
    R = []
    R.append("# LX06 v6 EQ 系数报告（eq_gen.py 生成）\n")

    # ---- 1. reproduce stock
    repro = stock_repro_sections()
    R.append("## 1. 复现 eq_stock.txt（反推参数验证）\n")
    R.append("| Hz | stock dB | 复现 dB | 偏差 dB |")
    R.append("|---:|---:|---:|---:|")
    max_dev = 0.0
    for f in FREQS:
        a, b = response_db(stock_l, f), response_db(repro, f)
        max_dev = max(max_dev, abs(a - b))
        R.append("| %d | %+.2f | %+.2f | %+.2f |" % (f, a, b, b - a))
    coef_dev = max(abs(x - y) for s1, s2 in zip(stock_l, repro) for x, y in zip(s1, s2))
    R.append("\n频响最大偏差 %.2f dB（关键频点）；系数最大绝对偏差 %.5f（Q4.27 满量程 16）。"
             "偏差来自反推表 f0/Q/增益为估读值；pro 预设对工厂校正段（L4-9,11-13）"
             "直接保留原系数，不依赖反推精度。\n" % (max_dev, coef_dev))

    # ---- 2. pro presets
    R.append("## 2. pro 预设频响（量化后系数，dB；峰值归一化 0dB）\n")
    R.append("| Hz | " + " | ".join(PRESETS) + " |")
    R.append("|---:|" + "---:|" * len(PRESETS))
    built = {}
    for name in PRESETS:
        secs, pk_before = normalise(pro_sections(stock_l, name))
        qsecs = quantised_sections(secs)
        built[name] = (secs, qsecs, pk_before)
        with open(os.path.join(args.out_dir, "eq_%s.txt" % name), "w") as fh:
            fh.write(sections_to_text(secs, right))
    for f in FREQS:
        R.append("| %d | %s |" % (f, " | ".join("%+.2f" % response_db(built[n][1], f) for n in PRESETS)))

    R.append("\n## 3. 稳定性与归一化\n")
    R.append("| 预设 | 归一化前峰值 dB | 归一化后峰值 dB | 最大极点半径 | 量化频响偏差 max dB | 相对 stock_pro max dB |")
    R.append("|---|---:|---:|---:|---:|---:|")
    base_q = built["stock_pro"][1]
    for name in PRESETS:
        secs, qsecs, pk_before = built[name]
        qdev = max(abs(response_db(secs, f) - response_db(qsecs, f)) for f in dense_grid())
        rel = max(abs(response_db(qsecs, f) - response_db(base_q, f)) for f in dense_grid())
        R.append("| %s | %+.2f | %+.3f | %.5f | %.4f | %.2f |" % (
            name, pk_before, peak_db(qsecs), max(pole_radius(s) for s in qsecs), qdev, rel))
    hpf_only = [biquad("hpf", 45, 0.0, q) for q in (0.518, 0.707, 1.932)]
    R.append("\n判据：极点半径 <0.9995、量化偏差 ≤0.05dB、预设相对 stock_pro ≤3dB（bass/vocal/bright/warm）。"
             "HPF 45Hz 6 阶单独响应：30Hz %+.2f dB、40Hz %+.2f dB；stock_pro 全链净值 30Hz %+.2f dB、40Hz %+.2f dB。"
             "注：方案原判据（30Hz ≤-24dB、40Hz ≤-10dB）与 fc=45Hz 的 6 阶 Butterworth 数学不一致"
             "（理论值 -21.2/-7.1dB），要满足原判据需 fc≈55Hz；本生成器按任务要求用 45Hz，净值靠 70Hz peaking "
             "低频裙边部分补偿。是否升 fc 待实机位移/失真测试决定。\n"
             % (response_db(hpf_only, 30), response_db(hpf_only, 40),
                response_db(base_q, 30), response_db(base_q, 40)))

    # ---- 3. loudness files
    R.append("## 4. 响度补偿分档文件（loudness/eq_<preset>_loud<衰减>.txt）\n")
    R.append("约定：L3=120Hz 低架、L10=8kHz 高架；分档文件不重归一化，额外增益由音量衰减余量支付。")
    R.append("| 衰减 dB | 低架额外 dB | 高架额外 dB |")
    R.append("|---:|---:|---:|")
    for atten, lo, hi in LOUDNESS:
        R.append("| %d | %+.1f | %+.1f |" % (atten, lo, hi))
        for name in PRESETS:
            secs, _ = normalise(pro_sections(stock_l, name))  # same norm gain as base
            # rebuild with extras but apply the *base* normalisation factor:
            base_secs, pk = normalise(pro_sections(stock_l, name))
            g = 10.0 ** (-pk / 20.0)
            loud = pro_sections(stock_l, name, lo, hi)
            b0, b1, b2, a1, a2 = loud[0]
            loud[0] = (b0 * g, b1 * g, b2 * g, a1, a2)
            with open(os.path.join(args.out_dir, "loudness", "eq_%s_loud%d.txt" % (name, atten)), "w") as fh:
                fh.write(sections_to_text(loud, right))
    R.append("\nloud0 文件与对应预设文件内容一致（守护在最大音量时回写基线）。"
             "守护脚本：rootfs-v6/usr/bin/loudness_guard，默认关，/data/webui/loudness_enabled 存在才运行。\n")

    with open(args.report, "w") as fh:
        fh.write("\n".join(R) + "\n")
    print("wrote presets + %d loudness files -> %s" % (len(PRESETS) * len(LOUDNESS), args.out_dir))
    print("report -> %s" % args.report)
    for name in PRESETS:
        secs, qsecs, pk = built[name]
        print("%-11s peak_before=%+.2fdB peak_after=%+.3fdB max_pole=%.5f 70Hz=%+.2f 1k=%+.2f 8k=%+.2f"
              % (name, pk, peak_db(qsecs), max(pole_radius(s) for s in qsecs),
                 response_db(qsecs, 70), response_db(qsecs, 1000), response_db(qsecs, 8000)))
    print("stock repro max dev %.2f dB" % max_dev)
    return 0

if __name__ == "__main__":
    sys.exit(main())
