#!/usr/bin/env bash
# 重新把 config/policy.jq 的策略套到 config/config.json 上。
#
# 为什么需要：上游面板在保存配置/某些启动路径下会把 config.json 重写成默认值
# （实测 max_in_flight / breaker_threshold 会被改回 3），策略会被静默失效。
# 改动面板配置后、或发现 pool-guard 报策略不符时，跑一次本脚本。
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

[ -f config/config.json ] || { echo "缺少 config/config.json（先跑 install.sh）" >&2; exit 1; }
[ -x app/tw2api ] || echo "[!] 还没装 app/tw2api，只改配置"

KEY="$(jq -r '.api_key // ""' config/config.json)"
PORT="${TW2API_PORT:-7864}"
TMP="$(mktemp)"
if [ -n "$KEY" ]; then
  jq --arg api_key "$KEY" --arg port "$PORT" -f config/policy.jq config/config.json > "$TMP"
else
  jq --arg api_key "$(openssl rand -hex 24)" --arg port "$PORT" -f config/policy.jq config/config.json > "$TMP"
fi
mv "$TMP" config/config.json
chmod 600 config/config.json 2>/dev/null || true

echo "策略已重新套用："
jq -c '{listen, checkin:.schedule.checkin_enabled, max_in_flight:.pool.max_in_flight, breaker:.pool.breaker_threshold}' config/config.json

if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet trae-pool-gateway 2>/dev/null; then
  echo "重启服务使其生效：sudo systemctl restart trae-pool-gateway"
elif [ -f data/tw2api.pid ] && kill -0 "$(cat data/tw2api.pid)" 2>/dev/null; then
  kill "$(cat data/tw2api.pid)" || true; sleep 1
  nohup ./app/tw2api -config "$(pwd)/config/config.json" > data/tw2api.log 2>&1 &
  echo $! > data/tw2api.pid
  echo "已重启（nohup pid $(cat data/tw2api.pid)）"
else
  echo "服务未运行，下次启动即生效"
fi
