#!/usr/bin/env python3
"""台账模型名迁移：把「实际跑了 A 但记成 B」的历史桶改名。

── 为什么需要这个工具（AGENTS.md 第 21 条）─────────────────────────────
台账的 `model` 字段记的是**请求名**，不是**实际跑的模型**。当 TRAE 改动路由后，
历史数据里的名字就和实际计费模型不一致了 —— 这是**命名错误**，不是计价错误。

2026-12-05 实例：R35 修复前 TRAE 把 `glm-5.4` 路由到豆包，那 788 次调用
按豆包价计费，但台账全叫 `glm-5.4`。独立核账时：
  我们算 ¥39.61（按 GLM 价）  账单只有 ¥0.0123
继续这样下去面板金额永远对不上账单。

第一版方案是「按时间片切价」（在计价层加 scopePriceOverride），被用户否掉：
「是你自己名字错误……把它改对很难吗」「直接从底层改不行吗」。
**数据错了改数据，不要在消费层打补丁。**

── 证据门槛（硬要求）──────────────────────────────────────────────────
**只迁账单能精确证明的部分。** 按机制「应该如此」批量迁 = 编。

`glm-5.4` 的迁移依据（两份独立账单）：
  11126：台账 197 次 = 账单 Doubao 197 条
  11139：台账 75 次 + 原始 Doubao 2 次 = 账单 77 条
`minimax-m4` / `step-5`：账单对不上（且失败率高，账单只记成功）→ **不迁**。

── 安全措施 ───────────────────────────────────────────────────────────
1. 先停网关 —— 否则它内存里的旧数据会把改动覆盖回去
2. 备份 `data/usage.json`
3. 同 (时间片, uid) 已有目标模型的桶时**合并**，不产生重复桶
4. 幂等：迁完再跑一次不会做任何事（找不到符合条件的桶）
5. 迁完自动重启并检查 healthz

用法：
  python3 scripts/migrate-ledger-names.py --dry-run     # 只看会改什么
  python3 scripts/migrate-ledger-names.py               # 实际执行
  python3 scripts/migrate-ledger-names.py --restore <备份文件>   # 回滚

注意：本脚本从 Windows 侧运行时，文件路径用 D:/…，bash 命令用 /mnt/d/…。
"""
import argparse
import glob
import json
import os
import shutil
import subprocess
import sys
import time
from collections import defaultdict

# ── 路径：两个形式都要（Windows 的 Python 读文件用 WIN，调用 bash 用 WSL）──
_HERE = os.path.dirname(os.path.abspath(__file__))
ROOT_WIN = os.path.dirname(_HERE)
ROOT_WSL = ROOT_WIN.replace("\\", "/")
if ROOT_WSL[1:3] == ":/":
    ROOT_WSL = "/mnt/" + ROOT_WSL[0].lower() + ROOT_WSL[2:]
USAGE = os.path.join(ROOT_WIN, "data", "usage.json")

# ── 迁移规则 ────────────────────────────────────────────────────────────
# (源模型前缀, 时间片上限（含）, 目标模型名, 证据说明)
# 时间片是 bucket.Scope，形如 "h:2026-12-05T06"；ISO 格式字典序 == 时间序。
RULES = [
    ("glm-5.4", "h:2026-12-05T06", "Doubao-Seed-Evolving",
     "两份账单精确对上：11126 197=197、11139 75+2=77"),
]


def sh(cmd, timeout=240):
    r = subprocess.run(["bash", "-c", cmd], cwd=ROOT_WSL,
                       capture_output=True, text=True, timeout=timeout)
    return (r.stdout + r.stderr).strip()


def migrate(dry):
    if not os.path.exists(USAGE):
        sys.exit(f"[x] 找不到 {USAGE}")

    payload = json.load(open(USAGE, encoding="utf-8"))
    buckets = payload.get("buckets", [])
    index = {(b.get("s"), b.get("u"), b.get("m")): b for b in buckets}

    # 统计
    plan = []
    for src_prefix, cutoff, dst, why in RULES:
        for b in buckets:
            m = (b.get("m") or "")
            if not m.lower().startswith(src_prefix.lower()):
                continue
            if (b.get("s") or "") > cutoff:
                continue
            plan.append((b, src_prefix, dst, cutoff, why))

    if not plan:
        print("  没有需要迁移的桶（幂等：可能已经迁过了）")
        return 0

    by_rule = defaultdict(lambda: {"n": 0, "q": 0, "p": 0})
    for b, src_prefix, dst, cutoff, why in plan:
        d = by_rule[(src_prefix, dst, cutoff, why)]
        d["n"] += 1
        d["q"] += b.get("q", 0) or 0
        d["p"] += b.get("p", 0) or 0

    print("\n迁移计划：")
    for (src_prefix, dst, cutoff, why), d in by_rule.items():
        print(f"  {src_prefix}  →  {dst}")
        print(f"    条件: 时间片 <= {cutoff}")
        print(f"    影响: {d['n']} 个桶 / {d['q']} 次调用 / prompt {d['p']:,}")
        print(f"    依据: {why}")

    if dry:
        print("\n[dry-run] 只查看，未改动。去掉 --dry-run 执行。")
        return 0

    # 停网关
    print("\n[1] 停网关")
    print("  " + sh("bash scripts/start-all.sh --stop 2>&1 | tail -2").replace("\n", "\n  "))
    time.sleep(2)
    pid = sh("pgrep -f 'app/tw2api -config' | head -1")
    if pid:
        sh(f"kill {pid}")
        time.sleep(1)

    # 备份
    bak = f"{USAGE}.bak-{time.strftime('%Y%m%d-%H%M%S')}"
    shutil.copy2(USAGE, bak)
    print(f"\n[2] 已备份 → {bak}")

    # 迁移
    renamed = merged = moved_q = moved_p = 0
    for b, src_prefix, dst, cutoff, why in plan:
        key_dst = (b.get("s"), b.get("u"), dst)
        existing = index.get(key_dst)
        if existing is not None and existing is not b:
            for f in ("q", "e", "p", "c", "t", "l", "ln", "v", "vn", "ch", "chn"):
                existing[f] = (existing.get(f, 0) or 0) + (b.get(f, 0) or 0)
            if (b.get("k") or 0) > (existing.get("k") or 0):
                existing["k"] = b["k"]
            moved_q += b.get("q", 0) or 0
            moved_p += b.get("p", 0) or 0
            buckets.remove(b)
            merged += 1
        else:
            moved_q += b.get("q", 0) or 0
            moved_p += b.get("p", 0) or 0
            b["m"] = dst
            index[key_dst] = b
            renamed += 1

    payload["buckets"] = buckets
    json.dump(payload, open(USAGE, "w", encoding="utf-8"), ensure_ascii=False)
    print(f"\n[3] 改名 {renamed} 个桶，合并 {merged} 个")
    print(f"    迁移 {moved_q} 次调用 / prompt {moved_p:,}")

    # 迁移后统计
    print("\n[4] 迁移后前 5 个模型（按请求数）")
    stat = defaultdict(lambda: {"q": 0, "p": 0})
    for b in payload.get("buckets", []):
        d = stat[b.get("m") or "?"]
        d["q"] += b.get("q", 0) or 0
        d["p"] += b.get("p", 0) or 0
    for m, d in sorted(stat.items(), key=lambda x: -x[1]["q"])[:5]:
        print(f"    {m:34} {d['q']:6} 次  prompt={d['p']:,}")

    # 重启
    print("\n[5] 重启网关")
    print("  " + sh("bash scripts/start-all.sh 2>&1 | tail -3").replace("\n", "\n  "))
    time.sleep(3)
    h1 = sh("curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:7864/healthz")
    h2 = sh("curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:7865/healthz")
    print(f"  healthz 7864={h1}  7865={h2}")
    if h1 != "200" or h2 != "200":
        sys.exit("[x] healthz 不是 200，请检查！备份在 " + bak)

    print(f"\n完成。回滚：python3 scripts/migrate-ledger-names.py --restore {bak}")
    return 0


def restore(bak):
    if not os.path.exists(bak):
        sys.exit(f"[x] 备份不存在: {bak}")
    print(f"回滚：{bak} → {USAGE}")
    print("  " + sh("bash scripts/start-all.sh --stop 2>&1 | tail -2").replace("\n", "\n  "))
    time.sleep(2)
    shutil.copy2(bak, USAGE)
    print("  " + sh("bash scripts/start-all.sh 2>&1 | tail -3").replace("\n", "\n  "))
    print("  已回滚")


def main():
    ap = argparse.ArgumentParser(description="台账模型名迁移（把历史桶改成实际计费的模型名）")
    ap.add_argument("--dry-run", action="store_true", help="只显示计划，不改动")
    ap.add_argument("--restore", metavar="备份文件", help="从备份回滚")
    args = ap.parse_args()

    print("=" * 96)
    print("台账模型名迁移")
    print("=" * 96)
    print(f"  usage: {USAGE}")
    print(f"  规则数: {len(RULES)}")

    if args.restore:
        restore(args.restore)
        return 0
    return migrate(args.dry_run)


if __name__ == "__main__":
    sys.exit(main())
