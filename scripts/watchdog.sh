#!/usr/bin/env bash
# 网关看门狗：进程挂了自动拉起。
#
# 为什么需要：Windows 开机自启只跑一次（trae-pool-gateway.vbs → start-all.sh）。
# 如果 tw2api 之后崩溃、被 OOM 杀掉、或 WSL 里被误杀，没有任何东西会重启它 ——
# 表现就是用户说的"怎么又挂了"，而实际上机器一直开着。
#
# 2026-12-05 实测：Windows 03:18:30 启动 → 网关 03:21:03 就绪，空窗约 2.5 分钟。
# 那 2.5 分钟是 WSL 冷启动 + 加载 20 个账号，看门狗管不了；它管的是「起来之后又挂了」。
#
# 用法：
#   bash scripts/watchdog.sh            # 前台守护（由 VBS / nohup 拉起）
#   bash scripts/watchdog.sh --once     # 只检查一次（给 cron / 手动用）
#
# 判定：连续 3 次 healthz 失败才重启，避免上游抖动误判。

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

LOCAL_DIR="$(pwd -P)"
PORT="${TW2API_PORT:-7864}"

# env_get 读 .env 里的单个变量。**不要 source .env**（会把文件内容当 shell 执行）。
# 和 start-all.sh 用同一个写法：这两个脚本必须对 ALIAS_PORT 得出同一个值，
# 否则会出现「start-all 不启 7865、watchdog 又因为 7865 不通反复重启」的死亡循环
# —— 2026-12-05 19:39~19:43 就这么重启了 6 次。
env_get() {
  [ -f .env ] || return 1
  grep -E "^$1=" .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'" | tr -d ' '
}

# 兼容中继端口：**2026-12-05 起默认关闭**（AGENTS.md 第 13 条）。
#
# ⚠ 这里曾经是 `${TW2API_ALIAS_PORT:-7865}` 且不读 .env —— 后果是：
# start-all.sh 按 .env 关掉了 7865，watchdog 却仍以为它在，每 30 秒判定一次
# 「不健康」，连续 3 次就 `start-all.sh --restart`，重启完 7865 还是不启，
# 于是无限重启。实测 19:39~19:43 重启 6 次。
#
# 默认值改成 0，并且**先读环境变量、再读 .env**：环境变量优先，方便临时覆盖。
TW2API_ALIAS_PORT="${TW2API_ALIAS_PORT:-$(env_get TW2API_ALIAS_PORT || true)}"
ALIAS_PORT="${TW2API_ALIAS_PORT:-0}"
INTERVAL="${WATCHDOG_INTERVAL:-30}"     # 检查间隔（秒）
FAIL_THRESHOLD="${WATCHDOG_FAILS:-3}"   # 连续失败几次才重启
LOG="data/watchdog.log"

mkdir -p data
log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }

healthy() {
  curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1 || return 1
  # 中继能开就一起查：监听端口不等于能转发，所以直接打 /healthz
  if [ "$ALIAS_PORT" != "0" ]; then
    curl -fsS --max-time 5 "http://127.0.0.1:${ALIAS_PORT}/healthz" >/dev/null 2>&1 || return 1
  fi
  return 0
}

gw_alive() {
  pgrep -f -- "-config $LOCAL_DIR/config/config.json" >/dev/null 2>&1
}

check_once() {
  if healthy; then
    # 超支自动禁用（docs/04-risk.md:127 承诺过但从未实现，2026-12-05 补上）。
    # 放在 healthz 通过之后：网关没起来时 overview 拉不到，跑了也是白跑。
    # 只在健康时跑，且失败不影响看门狗自己的重启判定。
    if [ -x scripts/quota-guard.sh ]; then
      bash scripts/quota-guard.sh >> "$LOG" 2>&1 || true
    fi
    return 0
  fi
  # healthz 不通：先把进程状态记下来，重启时能区分"进程死了"和"进程活着但不响应"
  if gw_alive; then
    log "healthz 不通，但进程还在（可能正在启动或卡住）"
  else
    log "进程不在"
  fi
  return 1
}

if [ "${1:-}" = "--once" ]; then
  check_once && exit 0 || exit 1
fi

log "看门狗启动（间隔 ${INTERVAL}s，连续 ${FAIL_THRESHOLD} 次失败才重启）"
fails=0

while true; do
  if check_once; then
    if [ "$fails" -gt 0 ]; then
      log "已恢复（之前连续失败 ${fails} 次）"
      fails=0
    fi
  else
    fails=$((fails + 1))
    log "连续失败 ${fails}/${FAIL_THRESHOLD}"
    if [ "$fails" -ge "$FAIL_THRESHOLD" ]; then
      log "超过阈值，执行 start-all.sh --restart"
      bash scripts/start-all.sh --restart >> "$LOG" 2>&1
      # 给进程 10 秒起来，然后重新计数，避免立刻再触发一轮重启
      sleep 10
      if healthy; then
        log "重启成功"
      else
        log "重启后仍不健康，等下一轮"
      fi
      fails=0
    fi
  fi
  sleep "$INTERVAL"
done
