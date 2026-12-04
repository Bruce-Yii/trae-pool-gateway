#!/usr/bin/env bash
# 本机启动脚本：网关(7864) + 用量快照
#
# 2026-12-04：7865（session_id 注入壳）与 7866（面板代理）已废弃，
# 两个功能都编进了 app/tw2api。现在只有一个端口 7864。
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

# macOS 由 launchd 托管（install.sh 装好 plist）。本脚本依赖 setsid（util-linux，macOS 没有）
# 和 ss（Linux 专有），在 Mac 上跑只会启动第二个 tw2api 抢 7864，跟 KeepAlive 互相打架。
if [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
  cat >&2 <<'EOS'
macOS 上不用本脚本：launchd 已经在管进程（install.sh 装了 plist）。
  看状态：launchctl print gui/$(id -u)/com.trae.pool-gateway
  重启  ：launchctl kickstart -k gui/$(id -u)/com.trae.pool-gateway
  看日志：tail -f data/tw2api.log
EOS
  exit 2
fi

status() {
  # 2026-12-04：7865（session_id 注入壳）和 7866（面板代理）已废弃。
  # 两个功能都编进了 app/tw2api，现在只有一个端口 7864。
  local gw snap
  gw="$(pgrep -x tw2api 2>/dev/null | head -1 || true)"
  snap="$(pgrep -f 'scripts/snapshot-usage.sh' 2>/dev/null | head -1 || true)"
  printf 'gateway(7864): %s\n' "${gw:-down}"
  printf 'snapshot     : %s\n' "${snap:-down}"
  ss -ltn 2>/dev/null | grep -E ':7864 ' || echo "（无监听）"
  local h1
  h1="$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:7864/healthz 2>/dev/null || true)"
  printf 'healthz: 7864=%s\n' "${h1:-000}"
}

stop_all() {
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

# 用量快照：每 10 分钟落盘
if ! pgrep -f 'scripts/snapshot-usage.sh' >/dev/null 2>&1; then
  setsid nohup bash scripts/snapshot-usage.sh >> data/usage-snapshot.log 2>&1 < /dev/null &
  disown || true
fi

echo
status
