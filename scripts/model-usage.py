#!/usr/bin/env python3
"""查单个模型的时间用量与金额。

## 为什么需要

面板的「用量」页只有**全局**时间序列（所有模型加总），`by_model` 只是汇总数字。
想看「minimax-m4 今天各小时花了多少」，面板答不了。

## 为什么不能走面板 API

实测 `/panel/api/usage?hours=N` 的返回里：
  - `by_model[]`  每模型汇总，**没有时间维度**
  - `series[]`    时间序列，**没有模型维度**
  - `buckets`     只是一个**计数**（Int），不是桶数组

**面板 API 里没有「模型 × 时间」的交叉数据。** 唯一来源是台账文件
`data/usage.json` —— 那里每个桶都带 `s`（小时）+ `m`（模型）+ `v`（金额）。

所以本脚本直接读台账，金额用 `cost_report.cost_of` 按官方公式算
（与面板 `credits_yuan` 同一套口径，不是另起一套）。

## 用法

    python3 scripts/model-usage.py                      # 全部模型汇总（最近 24h）
    python3 scripts/model-usage.py --hours 72
    python3 scripts/model-usage.py --model minimax-m4   # 单模型按小时
    python3 scripts/model-usage.py --model minimax-m4 --by-day
    python3 scripts/model-usage.py --all-hours          # 全部历史
    python3 scripts/model-usage.py --model minimax-m4 --all-hours --by-day

## 金额口径

`cost_report.cost_of(model, prompt, completion, cache, cache_known=cache_trusted(b))`
—— 与 `reconcile.py` / 面板 `credits_yuan` 同一套：
官方刊例价 × 每项 token 四舍五入折半（5 折的实现方式）。

**缓存不可信的桶返回 None，不计入金额**（按 cache=0 算会虚高 50 倍），
但 token 数照常显示，并在末尾单独统计有多少桶没算钱。
"""
import argparse
import json
import os
import sys
from collections import defaultdict
from datetime import datetime, timedelta

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import cost_report as cr  # noqa: E402

LEDGER = os.path.join(ROOT, "data", "usage.json")


def load_buckets():
    with open(LEDGER, encoding="utf-8") as fh:
        return json.load(fh)["buckets"]


def bucket_cost(b):
    return cr.cost_of(b["m"], b["p"], b["c"], b.get("ch", 0),
                      cache_known=cr.cache_trusted(b))


def scope_time(b):
    """s 形如 h:2026-12-06T15 → datetime；解析不了返回 None。"""
    s = b.get("s") or ""
    if not s.startswith("h:"):
        return None
    try:
        return datetime.strptime(s[2:], "%Y-%m-%dT%H")
    except ValueError:
        return None


def fmt(n):
    return format(int(n or 0), ",")


def money(v):
    return "¥%.2f" % (v or 0)


def cutoff(hours):
    if hours <= 0:
        return None
    return datetime.now() - timedelta(hours=hours)


def agg(buckets):
    d = dict(q=0, e=0, p=0, c=0, ch=0, yuan=0.0, n=0, unknown=0)
    for b in buckets:
        d["q"] += b.get("q") or 0
        d["e"] += b.get("e") or 0
        d["p"] += b.get("p") or 0
        d["c"] += b.get("c") or 0
        d["ch"] += b.get("ch") or 0
        d["n"] += 1
        v = bucket_cost(b)
        if v is None:
            d["unknown"] += 1
        else:
            d["yuan"] += v
    return d


def hit_rate(g):
    return ("%.1f%%" % (100.0 * g["ch"] / g["p"])) if g["p"] else "-"


def print_row(label, g, w=16):
    print("%-*s %8s %8s %16s %12s %16s %8s %10s" % (
        w, label, fmt(g["q"]), fmt(g["e"]), fmt(g["p"]), fmt(g["c"]),
        fmt(g["ch"]), hit_rate(g), money(g["yuan"])))


HEADER = "%-16s %8s %8s %16s %12s %16s %8s %10s" % (
    "时间", "请求", "失败", "输入token", "输出token", "缓存命中", "命中率", "金额")
RULE = "-" * 116


def show_summary(buckets, hours):
    by = defaultdict(list)
    for b in buckets:
        by[b["m"]].append(b)
    rows = []
    for m, bs in by.items():
        g = agg(bs)
        if g["q"]:
            rows.append((m, g))
    rows.sort(key=lambda kv: -kv[1]["yuan"])

    label = "全部历史" if hours <= 0 else "最近 %d 小时" % hours
    print("按模型汇总（%s）" % label)
    print()
    print("%-42s %8s %8s %16s %12s %16s %8s %10s" % (
        "模型", "请求", "失败", "输入token", "输出token", "缓存命中", "命中率", "金额"))
    print("-" * 122)
    for m, g in rows:
        print("%-42s %8s %8s %16s %12s %16s %8s %10s" % (
            m, fmt(g["q"]), fmt(g["e"]), fmt(g["p"]), fmt(g["c"]),
            fmt(g["ch"]), hit_rate(g), money(g["yuan"])))
    print("-" * 122)
    tot = agg([b for bs in by.values() for b in bs])
    print("%-42s %8s %8s %16s %12s %16s %8s %10s" % (
        "合计", fmt(tot["q"]), fmt(tot["e"]), fmt(tot["p"]), fmt(tot["c"]),
        fmt(tot["ch"]), hit_rate(tot), money(tot["yuan"])))
    print()
    print("金额口径：官方刊例价 × 每项 token 四舍五入折半（与面板 credits_yuan / reconcile.py 同一套）。")
    if tot["unknown"]:
        print("⚠ %d 个桶缓存数据不可信，金额未计入（按 cache=0 算会虚高 50 倍）。" % tot["unknown"])


def show_model(buckets, model, by_day, hours):
    want = model.lower()
    sel = [b for b in buckets
           if (b.get("m") or "").lower() == want
           or (b.get("m") or "").lower().endswith(":" + want)]
    if not sel:
        print("没有找到模型 %r。" % model)
        print()
        print("可用模型（按花费排序）：")
        by = defaultdict(float)
        for b in buckets:
            v = bucket_cost(b)
            if v:
                by[b["m"]] += v
        for m, v in sorted(by.items(), key=lambda kv: -kv[1])[:12]:
            print("  %-42s %s" % (m, money(v)))
        return 1

    groups = defaultdict(list)
    for b in sel:
        t = scope_time(b)
        key = (t.strftime("%Y-%m-%d") if by_day else t.strftime("%m-%d %H:00")) if t else "?"
        groups[key].append(b)

    names = sorted({b.get("m") for b in sel})
    label = "全部历史" if hours <= 0 else "最近 %d 小时" % hours
    print("模型：%s（%s）" % (", ".join(names), label))
    print("按%s：" % ("天" if by_day else "小时"))
    print()
    print(HEADER)
    print(RULE)
    for k in sorted(groups):
        print_row(k, agg(groups[k]))
    print(RULE)
    tot = agg(sel)
    print_row("合计", tot)
    print()
    if tot["q"]:
        print("平均每次请求：输入 %s token，输出 %s token，花费 %s" % (
            fmt(tot["p"] // tot["q"]), fmt(tot["c"] // tot["q"]),
            money(tot["yuan"] / tot["q"])))
    if tot["unknown"]:
        print("⚠ %d 个桶缓存数据不可信，金额未计入。" % tot["unknown"])
    return 0


def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--model", help="模型名（裸名或带域前缀都行）")
    ap.add_argument("--hours", type=int, default=24, help="时间窗，默认 24")
    ap.add_argument("--all-hours", action="store_true", help="全部历史")
    ap.add_argument("--by-day", action="store_true", help="单模型时按天聚合")
    args = ap.parse_args()

    try:
        buckets = load_buckets()
    except FileNotFoundError:
        print("找不到台账 %s" % LEDGER)
        return 1
    except Exception as e:
        print("读台账失败：%s" % e)
        return 1

    hours = 0 if args.all_hours else args.hours
    co = cutoff(hours)
    if co:
        buckets = [b for b in buckets
                   if (scope_time(b) or datetime.min) >= co]

    if not buckets:
        print("该时间窗内没有任何桶（hours=%s）。" % (hours or "全部"))
        return 0

    if args.model:
        return show_model(buckets, args.model, args.by_day, hours)
    show_summary(buckets, hours)
    return 0


if __name__ == "__main__":
    sys.exit(main())
