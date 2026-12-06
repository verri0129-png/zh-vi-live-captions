#!/usr/bin/env python3
"""把 run.sh 的輸出彙總成一張 markdown 表。

用法：python3 summary.py <workdir> [每日句數]
預設每日句數 960（2 小時會議 × 每分鐘 8 句），只用來把每句成本放大成日成本。
"""
import json
import os
import re
import sys

CJK = re.compile(r"[\u4e00-\u9fff]")


def pct(vals, p):
    if not vals:
        return None
    v = sorted(vals)
    k = (len(v) - 1) * p / 100.0
    lo = int(k)
    hi = min(lo + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (k - lo)


def norm(s):
    return re.sub(r"\s+", " ", (s or "").lower()).strip()


def load(workdir):
    meta = {m["id"]: m for m in json.load(open(os.path.join(workdir, "meta.json"), encoding="utf-8"))}
    outroot = os.path.join(workdir, "out")
    rows = []
    for model_dir in sorted(os.listdir(outroot)) if os.path.isdir(outroot) else []:
        d = os.path.join(outroot, model_dir)
        if not os.path.isdir(d):
            continue
        try:  # run.sh 把真名寫在 model.name；舊輸出沒有就只還原第一個底線（org_name → org/name）
            model = open(os.path.join(d, "model.name"), encoding="utf-8").read().strip()
        except OSError:
            model = model_dir.replace("_", "/", 1)
        for m in meta.values():
            base = os.path.join(d, m["id"])
            try:
                t = open(base + ".time").read().split()
                txt = open(base + ".txt", encoding="utf-8").read().strip()
                usage = json.load(open(base + ".usage"))
            except Exception:
                continue
            row = dict(model=model, id=m["id"], target=m["target"], text=txt,
                       ttft=float(t[0]) * 1000, total=float(t[1]) * 1000, **usage)
            low = norm(txt)
            exp = [v for v in m["exp"].values() if v]
            row["hit"] = sum(1 for v in exp if norm(v) in low)
            row["expn"] = len(exp)
            row["polluted"] = bool(CJK.search(txt)) if m["target"] == "vi" else False
            row["missing_cjk"] = (not CJK.search(txt)) if m["target"] == "zh" else False
            rows.append(row)
    return rows


def main():
    workdir = sys.argv[1] if len(sys.argv) > 1 else "/tmp/translate-eval"
    per_day = int(sys.argv[2]) if len(sys.argv) > 2 else 960
    rows = load(workdir)
    models = sorted({r["model"] for r in rows})
    print("| 模型 | 句數 | 首包 p50/p90 | 整句 p50/p90 | 每句成本 | 每日(%d) | 術語命中 | 污染/沒中文 |" % per_day)
    print("|---|---|---|---|---|---|---|---|")
    for m in models:
        rs = [r for r in rows if r["model"] == m]
        tt = [r["ttft"] for r in rs]
        to = [r["total"] for r in rs]
        cost = sum(r.get("cost") or 0 for r in rs) / len(rs)
        hit = sum(r["hit"] for r in rs)
        expn = sum(r["expn"] for r in rs)
        bad = sum(1 for r in rs if r["polluted"] or r["missing_cjk"])
        print("| %s | %d | %.0f/%.0f | %.0f/%.0f | $%.6f | $%.4f | %.0f%% | %d |" % (
            m, len(rs), pct(tt, 50), pct(tt, 90), pct(to, 50), pct(to, 90),
            cost, cost * per_day, 100.0 * hit / expn if expn else 0, bad))
    print("\n註：首包＝curl time_starttransfer（含佇列與網路，各家幾乎相同）；整句＝串流跑完。")
    print("術語命中＝該句期望術語出現在譯文的比例（忽略大小寫與空白）。污染/沒中文＝模型留原文或整句沒翻。")


if __name__ == "__main__":
    main()
