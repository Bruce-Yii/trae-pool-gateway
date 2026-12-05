#!/usr/bin/env python3
"""用官方账单回填台账缺失的 ch（缓存命中 token）。

## 为什么需要

`scripts/build-patched.sh:309` 的补丁传 `b.CH` 却丢了 `b.CHN`（样本数）：

    if y, ok := EstimateYuan(b.Model, b.PT, b.CT, b.CH); ok {

上游 `internal/usage/usage.go:151` 明写：

    HasCacheHit=false 表示这次上游没报，不能当成 0% 命中

补丁把「上游没报」当成「0% 命中」，于是未命中 = PT - 0 = PT，
全部按输入单价算。而缓存单价是未命中单价的 1/50（DeepSeek 2.00 vs 0.04），
**金额被放大几十倍**。

实测（2026-12-05）：236 个桶缺 `ch`，按 cache=0 算贡献 ¥18.81。
有 `ch` 的 333 个桶与官方账单精确对上（11129 差 0.002 / 11138 差 0.088）。

## 怎么回填

官方账单的「问答用量明细」每行都有 `读取 Cache Token（折前）`，
按 `(uid, 小时桶, 模型)` 聚合后回填。

**只回填有账单的号**（2026-12-05 只有 6 个：11125/11126/11129/11130/11138/11139）。
没账单的号不动 —— 没有证据就不改，改了就是编（AGENTS.md 第 21 条）。

## 用法

    python3 scripts/backfill-cache.py --dry-run   # 只报告
    python3 scripts/backfill-cache.py             # 真改（先备份）
    python3 scripts/backfill-cache.py --restore   # 从备份回滚

## 幂等

回填前先判 `ch` 是否已存在；已存在就跳过。所以重复跑不会二次累加。
"""
import argparse
import glob
import json
import os
import shutil
import sys
import time
from collections import defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))

USAGE = os.path.join(ROOT, "data", "usage.json")
AUTHS = os.path.join(ROOT, "auths")
# 官方账单目录。WSL 里要用 /mnt/d/...，Windows 里是 D:\...
# 用环境变量覆盖：TRAE_BILL_DIR
BILL_DIR = os.environ.get("TRAE_BILL_DIR")
if not BILL_DIR:
    for cand in (r"D:\12412\Documents", "/mnt/d/12412/Documents"):
        if os.path.isdir(cand):
            BILL_DIR = cand
            break
BILLS = os.path.join(BILL_DIR or "", "个人用量明细_*.xlsx")


def load_uid_map():
    """uid -> nickname（从 auths 读，凭证不入 git）。"""
    m = {}
    for fn in os.listdir(AUTHS):
        if not fn.endswith(".json"):
            continue
        with open(os.path.join(AUTHS, fn), encoding="utf-8") as fh:
            acc = json.load(fh).get("account", {})
        if acc.get("uid"):
            m[str(acc["uid"])] = acc.get("nickname") or ""
    return m


def load_official_cache():
    """官方账单逐行聚合 -> {(uid, 'h:YYYY-MM-DDTHH', model_lower): (in, out, cache)}。

    折前 token（官方明细同时给折前/折后，台账存的是折前口径）。
    """
    import openpyxl

    uid_of = {v: k for k, v in load_uid_map().items()}
    agg = defaultdict(lambda: [0, 0, 0])
    seen = set()
    bills = sorted(glob.glob(BILLS), key=os.path.getmtime)
    for f in bills:
        try:
            wb = openpyxl.load_workbook(f, data_only=True)
        except Exception:
            continue
        if "问答用量明细" not in wb.sheetnames or "成员用量配额" not in wb.sheetnames:
            continue
        q = list(wb["成员用量配额"].iter_rows(values_only=True))
        if len(q) < 2:
            continue
        uid = uid_of.get(str(q[1][0]))
        if not uid:
            continue
        ws = wb["问答用量明细"]
        rows = list(ws.iter_rows(values_only=True))
        hdr = [str(c) for c in rows[0]]
        try:
            iT = hdr.index("时间")
            iM = hdr.index("模型")
            iIn = hdr.index("输入Token（折前）")
            iOut = hdr.index("输出Token（折前）")
            iCa = hdr.index("读取 Cache Token（折前）")
        except ValueError:
            continue
        for r in rows[1:]:
            if not r[iT]:
                continue
            # 去重：同一 (uid, 时间, 模型, 输入, 输出) 只算一次。
            # 多份账单覆盖范围重叠（单日 + 全周期），不去重会重复累加。
            dedup = (uid, str(r[iT]), str(r[iM]), r[iIn], r[iOut], r[iCa])
            if dedup in seen:
                continue
            seen.add(dedup)
            hour = "h:" + str(r[iT])[:13].replace(" ", "T")
            k = (uid, hour, str(r[iM]).lower())
            a = agg[k]
            a[0] += r[iIn] or 0
            a[1] += r[iOut] or 0
            a[2] += r[iCa] or 0
    return agg


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--restore", action="store_true")
    args = ap.parse_args()

    if args.restore:
        baks = sorted(glob.glob(USAGE + ".bak-backfill-*"))
        if not baks:
            sys.exit("找不到备份 usage.json.bak-backfill-*")
        shutil.copy(baks[-1], USAGE)
        print("已从 %s 回滚" % os.path.basename(baks[-1]))
        return

    with open(USAGE, encoding="utf-8") as fh:
        usage = json.load(fh)
    buckets = usage["buckets"]
    nick = load_uid_map()
    official = load_official_cache()

    plan = []
    unmatched = []
    for b in buckets:
        if "ch" in b:
            continue  # 幂等：已回填过就跳过
        k = (b["u"], b["s"], b["m"].lower())
        if k not in official:
            unmatched.append(b)
            continue
        oi, oo, oc = official[k]
        plan.append((b, oi, oo, oc))

    print("=" * 78)
    print("台账桶 %d 个，缺 ch 的 %d 个" % (len(buckets), len(plan) + len(unmatched)))
    print("有官方明细可回填: %d 个" % len(plan))
    print("无官方明细（不动）: %d 个" % len(unmatched))
    print("=" * 78)
    print()
    print("%-7s %-20s %-28s %12s %12s %12s %10s" % (
        "号", "小时", "模型", "台账prompt", "官方输入", "官方cache", "命中率"))
    for b, oi, oo, oc in plan:
        rate = oc / oi * 100 if oi else 0
        print("%-7s %-20s %-28s %12d %12d %12d %9.1f%%" % (
            nick.get(b["u"], "?"), b["s"], b["m"][:28], b["p"], oi, oc, rate))
    print()
    print("注：台账 prompt 与官方输入不一致是正常的 —— 台账按小时桶聚合，")
    print("    官方按行；边界上的请求会落到不同桶。回填只取官方的 cache 绝对值。")
    print()

    if args.dry_run:
        print("[dry-run] 未改动任何文件")
        return

    bak = USAGE + ".bak-backfill-" + time.strftime("%Y%m%d-%H%M%S")
    shutil.copy(USAGE, bak)
    print("已备份 -> %s" % os.path.basename(bak))

    for b, oi, oo, oc in plan:
        b["ch"] = oc
        b["chn"] = b["q"]

    with open(USAGE, "w", encoding="utf-8") as fh:
        json.dump(usage, fh, ensure_ascii=False, indent=1)
    print("已回填 %d 个桶的 ch" % len(plan))
    print()
    print("⚠ 台账是网关**内存里的状态**落盘的。改文件后网关仍持有旧数据，")
    print("  下次 flush 会覆盖你的修改。要让回填生效必须重启网关 ——")
    print("  而重启会中断服务（包括正在跑的请求）。")


if __name__ == "__main__":
    main()
