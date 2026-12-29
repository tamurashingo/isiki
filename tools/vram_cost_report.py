#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""test/lisp/qemu_boot_vram_cost_probe.lisp が出した生の値から表を作る。

**手で数えない**(規則 13 / R-count)。台本は生の TSC を全部出すだけで、
中央値・ばらつき・比はここで導出する。ms への換算は台本が出した
tsc_per_tick(PIT の 1 tick = 10ms)だけを通す。

使い方:
    python3 tools/vram_cost_report.py test-results.txt [...]

複数のファイルを渡すとブートをまたいだ比較になる(**陰性対照**)。
"""

import re
import sys

KINDS = {
    0: ("write", "VRAM", "線形"),
    1: ("write", "RAM ", "線形"),
    2: ("read ", "VRAM", "線形"),
    3: ("read ", "RAM ", "線形"),
    4: ("write", "VRAM", "字形"),
    5: ("write", "RAM ", "字形"),
}


def median(xs):
    s = sorted(xs)
    n = len(s)
    if n == 0:
        return 0
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2.0


def parse(path):
    info = {}
    rows = []   # (rep, kind, t1, t2)
    warm = {}
    segs = []
    for line in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"#info (.*)", line)
        if m:
            for kv in m.group(1).split():
                k, _, v = kv.partition("=")
                info[k] = int(v)
            continue
        m = re.match(r"#t rep=(\d+) kind=(\d+) t1=(\d+) t2=(\d+)", line)
        if m:
            rows.append(tuple(int(g) for g in m.groups()))
            continue
        m = re.match(r"#warm kind=(\d+) first=(\d+) second=(\d+)", line)
        if m:
            warm[int(m.group(1))] = (int(m.group(2)), int(m.group(3)))
            continue
        m = re.match(r"#seg (\S+) gc=(\d+) ticks=(\d+)", line)
        if m:
            segs.append((m.group(1), int(m.group(2)), int(m.group(3))))
    return info, rows, warm, segs


def report(path):
    info, rows, warm, segs = parse(path)
    if not info or not rows:
        print(f"{path}: #info / #t の行が無い")
        return
    n1, n2 = info["n1"], info["n2"]
    tpt = info["tsc_per_tick"]
    tsc_per_ms = tpt / 10.0          # PIT 1 tick = 10ms (clock.c TICKS_PER_SECOND=100)
    dn = n2 - n1

    print(f"=== {path} ===")
    print(f"画面 {info['words']} 語 (stride={info['stride']} cols={info['cols']} "
          f"rows={info['rows']})  n1={n1} n2={n2} reps={info['reps']}")
    print(f"較正: 1 PIT tick = {tpt} TSC  ->  1ms = {tsc_per_ms:.0f} TSC")
    print()

    per_kind = {}
    print(f"{'kind':>4} {'操作':<6} {'対象':<5} {'並び':<5} "
          f"{'n2 中央値[ms]':>13} {'最小':>8} {'最大':>8} {'散り':>7} "
          f"{'勾配/画面[ms]':>13} {'ns/語':>8}")
    for k in sorted(KINDS):
        t1s = [r[2] for r in rows if r[1] == k]
        t2s = [r[3] for r in rows if r[1] == k]
        if not t2s:
            continue
        med2 = median(t2s)
        spread = (max(t2s) - min(t2s)) / med2 * 100.0 if med2 else 0.0
        # 勾配法: (t2 - t1) を n2-n1 語ぶんの費用とし、1 画面ぶんへ伸ばす
        grad = median([b - a for a, b in zip(t1s, t2s)]) * (n2 / dn)
        ns_per_word = grad / tsc_per_ms * 1e6 / n2
        op, tgt, order = KINDS[k]
        # **陽性対照(規則 8)**: 仕事を n1 -> n2 (= 2 倍)にしたとき、
        # 時間も 2 倍になること。ならなければ計器は仕事量を見ていない
        slope = median([b / a for a, b in zip(t1s, t2s) if a])
        per_kind[k] = {"med2": med2, "grad": grad, "spread": spread,
                       "ns": ns_per_word, "t2s": t2s, "slope": slope}
        print(f"{k:>4} {op:<6} {tgt:<5} {order:<5} "
              f"{med2 / tsc_per_ms:>13.2f} {min(t2s) / tsc_per_ms:>8.2f} "
              f"{max(t2s) / tsc_per_ms:>8.2f} {spread:>6.1f}% "
              f"{grad / tsc_per_ms:>13.2f} {ns_per_word:>8.2f}")
    print()
    print("陽性対照(規則 8): n を 2 倍にしたときの時間の倍率(2.0 に乗ること)")
    for k in sorted(per_kind):
        print(f"  kind={k} t2/t1 = {per_kind[k]['slope']:.3f}")
    print()

    def ratio(a, b, label):
        if a in per_kind and b in per_kind and per_kind[b]["grad"]:
            r = per_kind[a]["grad"] / per_kind[b]["grad"]
            print(f"  {label:<46} {r:6.3f} 倍")
            return r
        return None

    print("判定(勾配どうしの比。測定自身の費用は引き算で消えている)")
    ratio(0, 1, "判定 A: VRAM 線形書き / RAM 線形書き")
    ratio(2, 0, "判定 B: VRAM 線形読み / VRAM 線形書き")
    ratio(3, 1, "        RAM 線形読み / RAM 線形書き")
    ratio(4, 0, "        VRAM 字形書き / VRAM 線形書き")
    ratio(5, 1, "        RAM 字形書き / RAM 線形書き")
    print()
    print("判定 C: 影が得になる条件")
    print("  (字形の VRAM 書き) - (線形の VRAM 書き) > (RAM 書き) + (RAM 読み)")
    if all(k in per_kind for k in (0, 1, 3, 4)):
        lhs = per_kind[4]["grad"] - per_kind[0]["grad"]
        rhs = per_kind[1]["grad"] + per_kind[3]["grad"]
        print(f"  左辺 = {lhs / tsc_per_ms:8.2f} ms / 画面")
        print(f"  右辺 = {rhs / tsc_per_ms:8.2f} ms / 画面")
        print(f"  -> 影を作る価値は {'ある' if lhs > rhs else 'ない'}"
              f"(左辺 / 右辺 = {lhs / rhs:.3f})")
    print()
    if warm:
        print("1 回目が特別かどうか(ウォームアップの 1 回目 / 2 回目)")
        for k in sorted(warm):
            a, b = warm[k]
            print(f"  kind={k} first={a / tsc_per_ms:8.2f}ms "
                  f"second={b / tsc_per_ms:8.2f}ms  比={a / b if b else 0:.3f}")
        print()
    if segs:
        print("ゲートの区間(命令数は tmp/instcount-gate.out 側)")
        for label, gc, ticks in segs:
            print(f"  {label:<12} gc={gc} ticks={ticks}")
        print()
    return per_kind


if __name__ == "__main__":
    paths = sys.argv[1:] or ["test-results.txt"]
    results = [report(p) for p in paths]
    if len(results) > 1:
        print("=== ブートをまたいだ再測(陰性対照) ===")
        for k in sorted(KINDS):
            vals = [r[k]["grad"] for r in results if r and k in r]
            if len(vals) > 1 and median(vals):
                sp = (max(vals) - min(vals)) / median(vals) * 100.0
                print(f"  kind={k} 勾配のずれ {sp:5.1f}%  ({vals})")
