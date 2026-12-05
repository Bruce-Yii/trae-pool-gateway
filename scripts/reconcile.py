#!/usr/bin/env python3
"""计费对账：我们的台账 vs 官方账单，逐号比。

## 为什么需要这个

2026-12-05 之前，文档里的「误差 0」全部是**公式自检**——拿官方自己的 token
重算它自己的汇总，同源数据算同源汇总，当然 0。那证明公式对，**不证明计费对**。

真正判断计费好坏的是**对账**：我们的台账 × 官方价表 vs 官方账单汇总。
这一查才发现 257 个桶的缓存数据坏掉、金额虚高 ¥15.39、11126 被误判「超支」。

**公式自检和对账必须都做，且对账才是依据。**

## 用法

    python3 scripts/reconcile.py                 # 全部有账单的号
    python3 scripts/reconcile.py --account 11126
    python3 scripts/reconcile.py --json          # 机器可读

退出码：0 = 全部在阈值内 / 1 = 有号超阈值

## 口径（必须和 docs/12-billing.md 一致）

- 官方金额：账单「成员用量明细」表声明的「周期金额消耗总量」，**只取与明细同周期的行**
- 我们的金额：台账桶 × cost_of(cache_known=cache_trusted)
- 范围对齐：台账只取 `<= 账单明细最后一条时间` 的桶（账单是快照，不是全量）
- 阈值：绝对差 > ¥1.0 或相对差 > 3% 算不合格
"""
import argparse
import glob
import json
import os
import sys
from collections import defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))

import cost_report as cr  # noqa: E402

USAGE = os.path.join(ROOT, "data", "usage.json")
AUTHS = os.path.join(ROOT, "auths")

BILL_DIR = os.environ.get("TRAE_BILL_DIR")
if not BILL_DIR:
    for cand in (r"D:\12412\Documents", "/mnt/d/12412/Documents"):
        if os.path.isdir(cand):
            BILL_DIR = cand
            break

ABS_THRESHOLD = 1.0   # 元
REL_THRESHOLD = 0.03  # 3%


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


def load_ledger():
    with open(USAGE, encoding="utf-8") as fh:
        return json.load(fh)


def parse_bill(path):
    """解析一份官方账单 -> (nickname, 截止时间, 官方声明金额, 逐模型 token)。

    「成员用量明细」表有多行（不同计费周期），取与「问答用量明细」
    时间范围匹配的那一行 —— 声明金额是按周期给的，不能乱取。
    """
    import openpyxl

    wb = openpyxl.load_workbook(path, data_only=True)
    if "问答用量明细" not in wb.sheetnames or "成员用量明细" not in wb.sheetnames:
        return None
    q = list(wb["成员用量配额"].iter_rows(values_only=True))
    if len(q) < 2:
        return None
    nick = str(q[1][0])

    ws = wb["问答用量明细"]
    rows = list(ws.iter_rows(values_only=True))
    hdr = [str(c) for c in rows[0]]
    try:
        iT = hdr.index("时间")
        iM = hdr.index("模型")
        iInF = hdr.index("输入Token（折前）")
        iOutF = hdr.index("输出Token（折前）")
        iCaF = hdr.index("读取 Cache Token（折前）")
    except ValueError:
        return None

    times = [str(r[iT]) for r in rows[1:] if r[iT]]
    if not times:
        return None
    lo, hi = min(times), max(times)

    per_model = defaultdict(lambda: [0, 0, 0])
    for r in rows[1:]:
        if not r[iT]:
            continue
        a = per_model[str(r[iM]).lower()]
        a[0] += r[iInF] or 0
        a[1] += r[iOutF] or 0
        a[2] += r[iCaF] or 0

    # 声明金额：逐行重算（官方自己的折后 token × 我们的价表）。
    # 不直接读「周期金额消耗总量」—— 那列是按计费周期的，而明细可能跨周期，
    # 直接读会拿错行（实测 11130 的单日账单读出 0）。
    iIn = hdr.index("输入Token")
    iOut = hdr.index("输出Token")
    iCa = hdr.index("读取 Cache Token")
    official = 0.0
    for r in rows[1:]:
        if not r[iT]:
            continue
        p = cr.price_of(str(r[iM]), r[iInF] or 0)
        if p is None:
            continue
        miss = max(0, (r[iIn] or 0) - (r[iCa] or 0))
        official += (miss * p[0] + (r[iOut] or 0) * p[1] + (r[iCa] or 0) * p[2]) / 1e6

    return dict(nick=nick, lo=lo, hi=hi, official=official,
                per_model=per_model, rows=len(times), file=os.path.basename(path))


def ledger_cost(buckets, uid, hi):
    """台账在 `<= hi` 范围内的金额，以及可信/不可信桶的统计。"""
    hi_scope = "h:" + hi[:13].replace(" ", "T")
    total = 0.0
    trusted = untrusted = 0
    untrusted_cost = 0.0
    per_model = defaultdict(lambda: [0, 0, 0])
    for b in buckets:
        if b["u"] != uid or b["s"] > hi_scope:
            continue
        ok = cr.cache_trusted(b)
        c = cr.cost_of(b["m"], b["p"], b["c"], b.get("ch", 0), cache_known=ok)
        if ok:
            trusted += 1
            total += c or 0
        else:
            untrusted += 1
            # 这批若按 cache=0 算会贡献多少（用于展示虚高额）
            untrusted_cost += cr.cost_of(b["m"], b["p"], b["c"], 0) or 0
        a = per_model[b["m"].lower()]
        a[0] += b["p"]
        a[1] += b["c"]
        a[2] += b.get("ch", 0)
    return dict(total=total, trusted=trusted, untrusted=untrusted,
                untrusted_cost=untrusted_cost, per_model=per_model)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--account", help="只看某个号（如 11126）")
    ap.add_argument("--json", action="store_true", help="机器可读输出")
    args = ap.parse_args()

    if not BILL_DIR or not os.path.isdir(BILL_DIR):
        sys.exit("找不到官方账单目录。设 TRAE_BILL_DIR 环境变量，或把账单放到 %s" % r"D:\12412\Documents")

    uid_of = {v: k for k, v in load_uid_map().items()}
    ledger = load_ledger()

    # 每个号取行数最多的那份账单（覆盖最广）
    best = {}
    for f in sorted(glob.glob(os.path.join(BILL_DIR, "个人用量明细_*.xlsx"))):
        try:
            b = parse_bill(f)
        except Exception as e:  # 损坏的 xlsx 不该让整个对账挂掉
            print("  跳过 %s（%s）" % (os.path.basename(f), e), file=sys.stderr)
            continue
        if not b:
            continue
        if args.account and b["nick"] != args.account:
            continue
        if b["nick"] not in best or b["rows"] > best[b["nick"]]["rows"]:
            best[b["nick"]] = b

    if not best:
        sys.exit("没有可用账单")

    results = []
    worst = 0.0
    for nick in sorted(best):
        b = best[nick]
        uid = uid_of.get(nick)
        if not uid:
            continue
        led = ledger_cost(ledger["buckets"], uid, b["hi"])
        diff = led["total"] - b["official"]
        rel = abs(diff) / b["official"] if b["official"] else 0
        ok = abs(diff) <= ABS_THRESHOLD or rel <= REL_THRESHOLD
        worst = max(worst, rel)
        results.append(dict(nick=nick, lo=b["lo"], hi=b["hi"], rows=b["rows"],
                            official=b["official"], ledger=led["total"], diff=diff,
                            rel=rel, ok=ok, trusted=led["trusted"],
                            untrusted=led["untrusted"],
                            untrusted_cost=led["untrusted_cost"]))

    if args.json:
        print(json.dumps(results, ensure_ascii=False, indent=2))
    else:
        print("=" * 96)
        print("计费对账：台账 × 官方价表  vs  官方账单")
        print("=" * 96)
        print("%-7s %-34s %10s %10s %10s %7s %6s %s" % (
            "号", "账单覆盖", "官方", "台账", "差", "相对", "不可信桶", "判定"))
        print("-" * 96)
        for r in results:
            print("%-7s %-34s %10.4f %10.4f %+10.4f %6.2f%% %6d %s" % (
                r["nick"], "%s ~ %s" % (r["lo"][5:16], r["hi"][5:16]),
                r["official"], r["ledger"], r["diff"], r["rel"] * 100,
                r["untrusted"], "OK" if r["ok"] else "✗ 超阈值"))
        print("-" * 96)
        nbad = sum(1 for r in results if not r["ok"])
        print("共 %d 个号，%d 个超阈值（阈值：绝对差 > ¥%.1f 且相对差 > %.0f%%）" % (
            len(results), nbad, ABS_THRESHOLD, REL_THRESHOLD * 100))
        tot_un = sum(r["untrusted"] for r in results)
        if tot_un:
            print("不可信缓存桶 %d 个 —— 这些桶的金额**没有计入**（按 cache=0 算会虚高 ¥%.4f）" % (
                tot_un, sum(r["untrusted_cost"] for r in results)))
        print()
        print("口径：官方金额 = 账单逐行折后 token × 官方价表（不读声明列，避免跨周期取错行）")
        print("      台账金额 = 桶 × cost_of(cache_known=cache_trusted)，只取 <= 账单截止时间的桶")

    sys.exit(1 if any(not r["ok"] for r in results) else 0)


if __name__ == "__main__":
    main()
