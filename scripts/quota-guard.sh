#!/usr/bin/env bash
# 超支自动禁用：已花 >= 席位额度的号直接下线。
#
# 为什么需要（2026-12-05 实测）：
#   docs/04-risk.md:127 写着「超支号会自动禁用，不会失控」，HANDOFF.md:197 写「超支会标红」。
#   **两条都是假的。** 实测 6 个超支号里 4 个还在正常接请求，超支最多的 11126（超 ¥7.95）
#   状态是「可用」。后端 QuotaYuan 只在 panel.go 当显示字段用，
#   选号逻辑 internal/pool/pool.go 里零引用 —— 自动禁用从来没有实现过。
#   那两个禁用是用户手动点的（reason="disabled from panel"），与超支无关。
#
# 用法：
#   bash scripts/quota-guard.sh            # 检查并禁用超支号（写操作）
#   bash scripts/quota-guard.sh --dry-run  # 只报告不动手
#
# 退出码：0 正常（含「没有超支」） / 1 有超支且已禁用 / 2 执行失败
#
# 口径：金额用 /panel/api/overview 的 credits_yuan（后端按桶算，与面板同一权威源），
# 额度用 quota_yuan。**不自己算钱** —— AGENTS.md 第 7 条：不重写上游已有的能力。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

PORT="${TW2API_PORT:-7864}"
BASE="http://127.0.0.1:${PORT}"
LOG="data/quota-guard.log"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

mkdir -p data
log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"; }

# api_key 从 config.json 读（不进 git，见 .gitignore）
KEY="$(jq -r '.api_key // ""' config/config.json 2>/dev/null)"
[ -n "$KEY" ] || { echo "读不到 config/config.json 的 api_key" >&2; exit 2; }

# 一次拿全部账号快照。overview 是本机回环接口，不打上游。
SNAP="$(curl -fsS --max-time 20 -H "Authorization: Bearer $KEY" "$BASE/panel/api/overview" 2>/dev/null)" \
  || { echo "拉 /panel/api/overview 失败（网关没起来？）" >&2; exit 2; }

# 找出「已花 >= 额度 且 还没禁用」的号。
# 输出格式：nickname<TAB>uid<TAB>spent<TAB>over
# 用 jq 一次算完，不在 shell 里循环解析 JSON。
OVER="$(printf '%s' "$SNAP" | jq -r '
  .accounts[]
  | select((.quota_yuan // 0) > 0)
  | select((.credits_yuan // 0) >= .quota_yuan)
  | select((.disabled // false) | not)
  | [ (.nickname // .uid), .uid, (.credits_yuan | tostring), ((.credits_yuan - .quota_yuan) | tostring) ]
  | @tsv
' 2>/dev/null)"

if [ -z "$OVER" ]; then
  log "没有超支号"
  exit 0
fi

n=0
while IFS=$'\t' read -r nick uid spent over; do
  [ -n "$uid" ] || continue
  n=$((n + 1))
  if [ "$DRY" = "1" ]; then
    log "[dry-run] 会禁用 $nick ($uid) 已花 ¥$spent 超支 ¥$over"
    continue
  fi
  # 走面板同一个接口：状态落盘、重启后仍生效，reason 写明是超支自动禁用，
  # 与「手动禁用」在日志里能区分开。
  code="$(curl -fsS --max-time 20 -X POST -H "Authorization: Bearer $KEY" \
          -H 'Content-Type: application/json' -d '{}' \
          -o /dev/null -w '%{http_code}' \
          "$BASE/panel/api/accounts/$uid/disable" 2>/dev/null || echo 000)"
  if [ "$code" = "200" ]; then
    log "已禁用 $nick ($uid) 已花 ¥$spent 超支 ¥$over"
  else
    log "禁用 $nick ($uid) 失败 HTTP=$code"
  fi
done <<< "$OVER"

[ "$DRY" = "1" ] && exit 0
log "本轮禁用 $n 个超支号"
exit 1
