#!/usr/bin/env bash
# 本机启动脚本：网关 + 企业网关 session_id 注入壳 + 用量快照（幂等，可被开机自启重复调用）
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

if ! pgrep -x tw2api >/dev/null 2>&1; then
  setsid nohup ./app/tw2api -config "$(pwd)/config/config.json" >> data/tw2api.log 2>&1 < /dev/null &
  disown || true
  sleep 3
fi
pgrep -x tw2api | head -1 > data/tw2api.pid 2>/dev/null || true

if ! ss -ltn | grep -q ':7865 '; then
  setsid nohup python3 scripts/tenant-shim.py >> data/tenant-shim.log 2>&1 < /dev/null &
  disown || true
  sleep 2
fi

if ! pgrep -f 'scripts/snapshot-usage.sh' >/dev/null 2>&1; then
  setsid nohup bash scripts/snapshot-usage.sh >> data/usage-snapshot.log 2>&1 < /dev/null &
  disown || true
fi

echo "gateway: $(pgrep -x tw2api | head -1 || echo down)"
ss -ltn | grep -E ':786[45] ' || true
