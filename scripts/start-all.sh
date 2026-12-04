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

# LOCAL_DIR 是本次安装的绝对路径。所有进程查找 / 杀进程都只用它做前缀，
# 绝不按进程名全局匹配 —— 一个机器上可能同时存在生产实例和一个用于验证的
# 临时 clone，按名杀会把另一个打死（2026-12-04 就这么打死过生产，502）。
LOCAL_DIR="$(pwd -P)"

# gw_pids 列出「属于本次安装」的 tw2api 进程。
#
# 按 `-config <LOCAL_DIR>/config/config.json` 匹配，而不是按二进制路径：
# 老版本用相对路径启动（`./app/tw2api`），新版本用绝对路径（`$LOCAL_DIR/app/tw2api`），
# 只有 config 的绝对路径在两种形式下都一样，所以它才是可靠的身份标识。
gw_pids() {
  pgrep -f -- "-config $LOCAL_DIR/config/config.json" 2>/dev/null || true
}

# snap_pids 同理，按脚本绝对路径匹配，避免杀掉别处的快照进程。
snap_pids() {
  pgrep -f "$LOCAL_DIR/scripts/snapshot-usage.sh" 2>/dev/null || true
}

PORT="${TW2API_PORT:-7864}"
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
  # 两个功能都编进了 app/tw2api，现在只有一个端口。
  local gw snap
  gw="$(gw_pids | head -1 || true)"
  snap="$(snap_pids | head -1 || true)"
  printf 'gateway(%s): %s\n' "$PORT" "${gw:-down}"
  printf 'snapshot     : %s\n' "${snap:-down}"
  ss -ltn 2>/dev/null | grep -E ":${PORT} " || echo "（无监听）"
  local h1
  h1="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PORT}/healthz" 2>/dev/null || true)"
  printf 'healthz: %s=%s\n' "$PORT" "${h1:-000}"
}

stop_all() {
  # 必须按「本次安装目录」限定，不能用 pkill -x tw2api / pkill -f 脚本名。
  #
  # 2026-12-04 一次真实事故：在 /tmp 里 clone 一份仓库跑 build-patched.sh，
  # 它结尾会调 start-all.sh，而这里原来的 `pkill -x tw2api` 把**生产实例**杀了，
  # 结果 sandbox 因为缺 data/ 又没起起来，生产直接 502。
  # 同理 snapshot-usage.sh 也要按路径限定，否则会杀别人的快照进程。
  local p
  for p in $(gw_pids); do kill "$p" 2>/dev/null || true; done
  for p in $(snap_pids); do kill "$p" 2>/dev/null || true; done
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
if [ -z "$(gw_pids)" ]; then
  setsid nohup "$LOCAL_DIR/app/tw2api" -config "$LOCAL_DIR/config/config.json" >> data/tw2api.log 2>&1 < /dev/null &
  disown || true
  sleep 3
fi
gw_pids | head -1 > data/tw2api.pid || true

# 用量快照：每 10 分钟落盘
# 必须用绝对路径启动（和 snap_pids 的匹配口径一致），否则下次 status 找不到它，
# 会重复起第二个快照进程。
if [ -z "$(snap_pids)" ]; then
  setsid nohup bash "$LOCAL_DIR/scripts/snapshot-usage.sh" >> data/usage-snapshot.log 2>&1 < /dev/null &
  disown || true
fi


echo
status
