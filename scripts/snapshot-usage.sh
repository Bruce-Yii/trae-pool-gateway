#!/usr/bin/env bash
# 用量快照：每 10 分钟把面板聚合结果追加到 data/usage-history.jsonl
#
# 为什么需要：面板的 cache_hit_tokens 只活在内存里，网关一重启历史就归零，
# 事后没法回答"缓存到底省了多少"。这里只做落盘，不解析任何上游协议。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

INTERVAL="${SNAPSHOT_INTERVAL_SECONDS:-600}"
OUT="data/usage-history.jsonl"
KEY="$(jq -r '.api_key // ""' config/config.json)"
[ -n "$KEY" ] || { echo "没有 api_key，退出"; exit 1; }

while true; do
  body="$(curl -s --max-time 15 -H "Authorization: Bearer $KEY" \
    http://127.0.0.1:7864/panel/api/overview 2>/dev/null || true)"
  if [ -n "$body" ]; then
    echo "$body" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{ts:$ts, healthy, total, usage_hours,
        accounts: [.accounts[] | {
          uid, credits,
          success: .success_count, err: .err_total,
          requests: (.usage.requests // 0),
          prompt: (.usage.prompt_tokens // 0),
          cache: (.usage.cache_hit_tokens // 0)
        }]}' >> "$OUT" 2>/dev/null || true
  fi
  sleep "$INTERVAL"
done
