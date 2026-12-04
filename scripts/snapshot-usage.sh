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
    TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    # 合理性闸门：网关重启后内存态未就绪时，所有号的 credits 会同时变 0。
    # 额度不会集体归零，所以这是不可能的值，必须拒绝写入。
    # 2026-12-03 实测发生过：15:45 和 15:55 两条快照写入全 0，无任何告警，
    # 后续若做趋势分析会得出"额度已耗尽"的假结论。
    # 见 docs/REFLECTIONS.md 反思 12。
    #
    # 注意：上游 overview 的 credits_total 在部分版本/部分时刻不存在，
    # 所以判据只用 credits（历史上正是因为假设它有 credits_total，清洗脚本漏判过）。
    IMPOSSIBLE="$(printf '%s' "$body" | jq -r '
      [.accounts[] | .credits // 0] as $c
      | if ($c | length) > 0 and ($c | add) == 0
        then "yes" else "no" end' 2>/dev/null || echo "no")"

    if [ "$IMPOSSIBLE" = "yes" ]; then
      # 拒绝写入，但留痕——否则事后无法区分"本来没数据"和"数据被拒了"
      printf '{"ts":"%s","invalid":true,"reason":"all_zero_credits"}\n' "$TS" >> "$OUT" \
        || echo "[snapshot] $TS 写 invalid 行失败（磁盘满/权限？）" >&2
      echo "[snapshot] $TS 拒绝写入：余额全 0 但额度非 0，疑似网关重启未就绪" >&2
    else
      # 写入失败不许静默：原来 `|| true` 会把磁盘满/权限错吞掉，
      # 表现是「快照在跑但历史不增长」，事后查不出来。
      if printf '%s' "$body" | jq -c --arg ts "$TS" \
        '{ts:$ts, healthy, total, usage_hours,
          accounts: [.accounts[] | {
            uid, credits,
            success: .success_count, err: .err_total,
            requests: (.usage.requests // 0),
            prompt: (.usage.prompt_tokens // 0),
            cache: (.usage.cache_hit_tokens // 0)
          }]}' >> "$OUT" 2>/tmp/snapshot-err.$$
      then
        :
      else
        echo "[snapshot] $TS 写入失败：$(cat /tmp/snapshot-err.$$ 2>/dev/null | head -1)" >&2
        rm -f /tmp/snapshot-err.$$
      fi
      rm -f /tmp/snapshot-err.$$
    fi
  fi
  sleep "$INTERVAL"
done
