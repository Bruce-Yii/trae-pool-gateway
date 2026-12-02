#!/usr/bin/env bash
# 本机启动脚本：网关(7864) + session_id 注入壳(7865，含 /cost 看板) + 用量快照
# 幂等：可被开机自启重复调用
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# 网关本体：对外 7864（面板 /panel 与 API /v1 都在这里）
if ! pgrep -x tw2api >/dev/null 2>&1; then
  setsid nohup ./app/tw2api -config "$(pwd)/config/config.json" >> data/tw2api.log 2>&1 < /dev/null &
  disown || true
  sleep 3
fi
pgrep -x tw2api | head -1 > data/tw2api.pid 2>/dev/null || true

# 注入壳：对外 7865（企业号客户端入口，自动补 session_id；/cost 是成本看板）
if ! ss -ltn | grep -q ':7865 '; then
  setsid nohup python3 scripts/tenant-shim.py >> data/tenant-shim.log 2>&1 < /dev/null &
  disown || true
  sleep 2
fi

# 用量快照：每 10 分钟落盘一次
if ! pgrep -f 'scripts/snapshot-usage.sh' >/dev/null 2>&1; then
  setsid nohup bash scripts/snapshot-usage.sh >> data/usage-snapshot.log 2>&1 < /dev/null &
  disown || true
fi

echo "gateway: $(pgrep -x tw2api | head -1 || echo down)"
echo "shim   : $(pgrep -f 'scripts/tenant-shim.py' | head -1 || echo down)"
ss -ltn | grep -E ':(7864|7865) ' || true
