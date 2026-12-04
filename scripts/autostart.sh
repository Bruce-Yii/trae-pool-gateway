#!/usr/bin/env bash
# 开机自启入口：拉起网关 + 看门狗（幂等，重复跑不会起第二份）。
#
# Windows 启动项 `trae-pool-gateway.vbs` 调的就是本脚本。
# 为什么不让 VBS 直接调 start-all.sh：start-all.sh 只起进程，不管之后崩没崩。
# 实测 2026-12-05：机器通宵开着，网关在某时刻挂掉后没人拉，用户早上发现"又挂了"。
#
# 用法：bash scripts/autostart.sh

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

LOCAL_DIR="$(pwd -P)"
LOG="data/autostart.log"
mkdir -p data

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }

log "=== 开机自启开始 ==="

# 1. 网关 + 用量快照
bash scripts/start-all.sh >> "$LOG" 2>&1
log "start-all.sh 退出码 $?"

# 2. 看门狗（按「本次安装的脚本绝对路径」判重，不用进程名全局匹配）
wd_pids() { pgrep -f -- "$LOCAL_DIR/scripts/watchdog.sh" 2>/dev/null || true; }

if [ -z "$(wd_pids)" ]; then
  setsid nohup bash "$LOCAL_DIR/scripts/watchdog.sh" >> data/watchdog-stdout.log 2>&1 < /dev/null &
  disown 2>/dev/null || true
  log "看门狗已启动（pid $(wd_pids | head -1)）"
else
  log "看门狗已在运行（pid $(wd_pids | head -1)），跳过"
fi

log "=== 开机自启结束 ==="
