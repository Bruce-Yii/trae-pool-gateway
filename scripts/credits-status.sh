#!/usr/bin/env bash
# 积分余量查询：**只读**，不上传、不写盘、不进台账、不换算成钱。
#
# ## 为什么需要它
#
# 2026-12-05 起，席位额度（40 元/号/月）用完的号会自动降级到积分通道（R42）。
# 但按 AGENTS.md 第 16 条，**面板不显示积分** —— 它和元不是同一本账，混显示会误导。
# 结果就是：积分在悄悄烧，用户看不见。
#
# 这个脚本补上「看得见」这一环，但保持三条边界：
#   1. 只读（GET 官方接口），不改任何状态
#   2. 只显示「分」，**绝不**乘汇率变成元
#   3. 手动跑，不进面板、不进台账、不做告警
#
# ## 实测校准（2026-12-05）
#
#   短对话（~500 token 输出）           ≈ 0.36 分
#   56K token 输入 + 500 字输出         ≈ 1.87 分
#   → 约 0.0000334 分/token
#   → DSH 的 375K token 大请求          ≈ 12-13 分
#   → 每号 500 分 ≈ 39 次大请求
#
# **别按次数线性外推**：小请求有固定开销，大请求摊薄，按 token 折算才准。
#
# ## 用法
#
#   bash scripts/credits-status.sh          # 全部号
#   bash scripts/credits-status.sh 11125    # 单号
#
# 退出码：0 = 查询成功（哪怕有余量为 0 的号）/ 1 = 一个号都没查成
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

ONLY="${1:-}"
# 一个「大请求」按 375K token 计（DSH 实测的典型值）
BIG_TOKENS=375000
PER_TOKEN=0.0000334

python3 - "$ONLY" "$BIG_TOKENS" "$PER_TOKEN" << 'PY'
import glob, json, sys, urllib.request, urllib.error

only, big_tokens, per_token = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
ENT_CN = "https://api.trae.cn/trae/api/v2/pay/ide_user_ent_usage"

def used_credits(tok):
    """返回 (已用分, 总量, 错误)。国际号走另一个 host，这里按 cn 处理。"""
    req = urllib.request.Request(ENT_CN, headers={"Authorization": "Cloud-IDE-JWT " + tok})
    try:
        with urllib.request.urlopen(req, timeout=25) as r:
            d = json.loads(r.read())
        us = d.get("usage_summary") or {}
        used = us.get("consumed_amount")
        total = us.get("total_amount") or 500
        if used is None:
            return None, total, "接口没给 consumed_amount"
        return float(used), float(total), None
    except urllib.error.HTTPError as e:
        return None, 500, "HTTP %s" % e.code
    except Exception as e:
        return None, 500, str(e)[:40]

# 台账里的每号花费（元）—— 用来标注「这个号席位额度用完没」
spent = {}
try:
    sys.path.insert(0, "scripts")
    import cost_report as cr
    u = json.load(open("data/usage.json", encoding="utf-8"))
    for b in u["buckets"]:
        spent[b["u"]] = spent.get(b["u"], 0.0) + (
            cr.cost_of(b["m"], b["p"], b["c"], b.get("ch", 0),
                       cache_known=cr.cache_trusted(b)) or 0)
except Exception:
    pass

rows, errs = [], []
for f in sorted(glob.glob("auths/*.json")):
    a = json.load(open(f, encoding="utf-8"))
    nick = a["account"].get("nickname") or a["account"].get("uid")
    uid = str(a["account"].get("uid") or "")
    if only and nick != only:
        continue
    tok = a["auth"].get("accessToken")
    if not tok:
        errs.append((nick, "没有 accessToken"))
        continue
    used, total, err = used_credits(tok)
    if err:
        errs.append((nick, err))
        continue
    left = max(0.0, total - used)
    s = spent.get(uid, 0.0)
    rows.append(dict(nick=nick, uid=uid, used=used, total=total, left=left,
                     spent=s,
                     # 席位额度按 40 元/号/月算
                     quota_done=(s >= 39.5)))

rows.sort(key=lambda r: r["left"])
if not rows and not errs:
    print("没有匹配的号")
    sys.exit(1)

print("积分余量（只读 · 单位「分」· 不与元换算）")
print("=" * 88)
print("%-7s %8s %9s %9s %-14s %s" % ("号", "席位已花", "积分已用", "积分剩余", "席位额度", "剩余能撑"))
print("-" * 88)
for r in rows:
    per_big = big_tokens * per_token
    est = int(r["left"] // per_big) if per_big > 0 else 0
    state = "用完→走积分" if r["quota_done"] else "还有 ¥%.2f" % max(0, 40 - r["spent"])
    print("%-7s %8.2f %9.2f %9.2f %-14s 约 %d 次大请求" % (
        r["nick"], r["spent"], r["used"], r["left"], state, est))

if rows:
    tot_left = sum(r["left"] for r in rows)
    per_big = big_tokens * per_token
    print("-" * 88)
    print("合计：%d 个号，积分剩余 %.0f 分，约 %d 次 375K-token 大请求" % (
        len(rows), tot_left, int(tot_left // per_big)))
    done = [r["nick"] for r in rows if r["quota_done"]]
    if done:
        print("席位额度已用完（靠积分续命）：%s" % ", ".join(done))
    print()
    print("口径：约 %.6f 分/token（2026-12-05 实测：56K token 输入 + 500 字输出 = 1.87 分）" % per_token)
    print("      小请求有固定开销、大请求摊薄，**不要按次数线性外推**。")
    print("      积分不能换算成钱：它和席位额度是两本账，混算会误导。")

if errs:
    print()
    print("查询失败 %d 个：" % len(errs))
    for n, e in errs:
        print("  %-7s %s" % (n, e))

sys.exit(0 if rows else 1)
PY
