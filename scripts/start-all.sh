#!/usr/bin/env bash
# 本机启动脚本：网关(7864) + session_id 注入壳(7865，含 /cost 看板) + 用量快照
#
# 用法：
#   bash scripts/start-all.sh            幂等启动（已跑的不动）
#   bash scripts/start-all.sh --restart  先停再起（改配置后用）
#   bash scripts/start-all.sh --status   只查状态
#
# 为什么所有进程都在这里起：早前 apply-policy.sh 自己 kill+nohup 重启网关，
# 只重启网关不重启注入壳，且 nohup 在非交互 shell 里不可靠 —— 实测把服务搞挂过
# （2026-12-03）。现在统一由本脚本管理，其他脚本只调用它。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

MODE="${1:-start}"

status() {
  local gw shim snap
  gw="$(pgrep -x tw2api 2>/dev/null | head -1 || true)"
  shim="$(pgrep -f 'scripts/tenant-shim.py' 2>/dev/null | head -1 || true)"
  snap="$(pgrep -f 'scripts/snapshot-usage.sh' 2>/dev/null | head -1 || true)"
  printf 'gateway(7864): %s\n' "${gw:-down}"
  printf 'shim   (7865): %s\n' "${shim:-down}"
  printf 'snapshot     : %s\n' "${snap:-down}"
  ss -ltn 2>/dev/null | grep -E ':(7864|7865) ' || echo "（无监听）"
  local h1 h2
  h1="$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:7864/healthz 2>/dev/null || true)"
  h2="$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:7865/healthz 2>/dev/null || true)"
  printf 'healthz: 7864=%s  7865=%s\n' "${h1:-000}" "${h2:-000}"
}

stop_all() {
  pkill -f 'scripts/tenant-shim.py' 2>/dev/null || true
  pkill -f 'scripts/snapshot-usage.sh' 2>/dev/null || true
  pkill -x tw2api 2>/dev/null || true
  sleep 2
}

case "$MODE" in
  --status)
    status
    exit 0
    ;;
  --restart)
    echo "== 停止 =="
    stop_all
    ;;
  start|"")
    ;;
  *)
    echo "用法：$0 [--restart|--status]" >&2
    exit 2
    ;;
esac

# 网关本体：7864（面板 /panel 与 API /v1）
if ! pgrep -x tw2api >/dev/null 2>&1; then
  setsid nohup ./app/tw2api -config "$(pwd)/config/config.json" >> data/tw2api.log 2>&1 < /dev/null &
  disown || true
  sleep 3
fi
pgrep -x tw2api 2>/dev/null | head -1 > data/tw2api.pid || true

# 注入壳：7865（企业号客户端入口 + /cost 看板）
if ! ss -ltn 2>/dev/null | grep -q ':7865 '; then
  setsid nohup python3 scripts/tenant-shim.py >> data/tenant-shim.log 2>&1 < /dev/null &
  disown || true
  sleep 2
fi

# 用量快照：每 10 分钟落盘
if ! pgrep -f 'scripts/snapshot-usage.sh' >/dev/null 2>&1; then
  setsid nohup bash scripts/snapshot-usage.sh >> data/usage-snapshot.log 2>&1 < /dev/null &
  disown || true
fi

echo
status
