#!/usr/bin/env bash
# 一键恢复号池：把所有「非 disabled」的 paused 号全部解回选号。
#
# ## 为什么必须有这个脚本
#
# 2026-12-05 同一天里，我**三次**因为「锁号测试后忘了恢复」把网关打挂：
#
#   1. `probe-accounts.py` 第一版暂停 18 个号，finally 被 409 打断 → 号池全 paused
#   2. 手动 pause 测试后忘了 unpause
#   3. 手动 pause 测试后忘了 unpause（再次）
#
# 每次症状都一样：网关回 `503 no_healthy_account`，日志里账号列是空的。
# 每次都是我手忙脚乱敲一堆 curl 才恢复。
#
# 结论：**锁号测试不是「小心点」能保证的事，必须有现成的恢复入口。**
# 以后任何测试只要动过 pause，结束时无条件跑这一个命令。
#
# ## 用法
#
#   bash scripts/unpause-all.sh          # 恢复所有非 disabled 的号
#   bash scripts/unpause-all.sh --check  # 只报告，不改
#
# 退出码：0 = 恢复后至少有一个号可选 / 1 = 恢复后仍然没有可用号
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

PORT="${TW2API_PORT:-7864}"
BASE="http://127.0.0.1:${PORT}"
KEY="$(jq -r '.api_key // ""' config/config.json 2>/dev/null || echo '')"
[ -n "$KEY" ] || { echo "读不到 config/config.json 的 api_key" >&2; exit 2; }

CHECK=0
[ "${1:-}" = "--check" ] && CHECK=1

api() {
  curl -fsS --max-time 15 -H "Authorization: Bearer $KEY" \
       -H 'Content-Type: application/json' "$@"
}

# 从 state.json 读真实 paused 集合：`Paused` 是 omitempty，overview 里看不到；
# `reason` 在 Unpause 后不清空，拿它判断会把「已恢复」误判成「仍暂停」。
paused_uids() {
  python3 -c '
import json
d = json.load(open("data/state.json", encoding="utf-8"))
for uid, v in d.get("accounts", {}).items():
    if v.get("paused") and not v.get("disabled"):
        print(uid)
' 2>/dev/null
}

list="$(paused_uids)"
n="$(printf '%s\n' "$list" | grep -c . || true)"

if [ "$n" -eq 0 ]; then
  echo "没有处于 paused 的号（无需恢复）"
else
  echo "发现 $n 个 paused 号"
  if [ "$CHECK" = "1" ]; then
    printf '%s\n' "$list" | sed 's/^/  /'
    exit 0
  fi
  while read -r uid; do
    [ -n "$uid" ] || continue
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST \
            -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
            -d '{}' "$BASE/panel/api/accounts/$uid/unpause" 2>/dev/null || echo 000)"
    echo "  unpause $uid -> $code"
  done <<< "$list"
fi

# 恢复后必须验一次：至少有一个号可选，否则明说失败（不能假装恢复成功）
cur="$(api "$BASE/panel/api/overview" 2>/dev/null || echo '')"
if [ -z "$cur" ]; then
  echo "拉不到 overview —— 网关没起来？" >&2
  exit 1
fi
printf '%s' "$cur" | python3 -c '
import json, sys
d = json.load(sys.stdin)
ok = [a["nickname"] for a in d["accounts"]
      if not a.get("disabled") and not a.get("cooling")]
print("号池：total=%s healthy=%s cooling=%s disabled=%s" % (
    d["total"], d["healthy"], d["cooling"], d["disabled"]))
print("可选号 %d 个：%s" % (len(ok), ", ".join(ok) if ok else "无"))
sys.exit(0 if ok else 1)
'
