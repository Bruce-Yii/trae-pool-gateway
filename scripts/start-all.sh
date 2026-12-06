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

# alias_pids 是 7865 兼容中继（脚本 port-alias.py）。
alias_pids() {
  pgrep -f "$LOCAL_DIR/scripts/port-alias.py" 2>/dev/null || true
}

PORT="${TW2API_PORT:-7864}"

# env_get 读 .env 里的单个变量。
#
# **不要 source .env**：那会把文件内容当 shell 执行。.env 里只有 KEY=VALUE 和注释时
# 看似安全，但一个手滑写的反引号/分号就会变成任意命令。本项目 .env 是运维频繁改的文件，
# 不能给它执行权限。用 grep 精确取一行，宁可麻烦。
env_get() {
  [ -f .env ] || return 1
  grep -E "^$1=" .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'" | tr -d ' '
}

# 兼容端口 7865：**2026-12-05 起默认关闭**。
#
# 原因见 AGENTS.md 第 13 条：它是 port-alias.py 的纯 TCP 中继，链路
# Windows → wslrelay → port-alias(7865) → 网关(7864)，而 wslrelay 在网关/中继重启后
# 会把 7865 卡死（Windows 侧超时、WSL 内 200、netstat 堆 CLOSE_WAIT）。
# 2026-12-05 一天断了三次，7864 直连实测稳定（10/10、平均 859ms），所以去掉这一层。
#
# 设 TW2API_ALIAS_PORT=7865（.env 或环境变量）可临时恢复。
# 环境变量优先于 .env，方便临时覆盖而不改文件。
TW2API_ALIAS_PORT="${TW2API_ALIAS_PORT:-$(env_get TW2API_ALIAS_PORT || true)}"
ALIAS_PORT="${TW2API_ALIAS_PORT:-0}"
MODE="${1:-start}"

# ── 网关日志轮转（P-09，2026-12-05）──────────────────────────────────────
#
# 问题：网关一直用 `>> data/tw2api.log` 追加，从不轮转。实测 12-04 08:20 装好、
# 到 12-05 06:00 已经 2.9MB / 1.5 万行；照这个速度单文件会无限长下去，
# 而**真正的痛点不是"文件太大"，是"早期的没了"**：12-05 排查时日志首行是
# `2026/12/04 08:20:50 loaded 10 account(s)`，官方账单却从 11-30 开始 ——
# 11-30 ~ 12-04 08:20 那段彻底不存在，对账只能靠猜。
# （那段丢失的直接原因是 12-04 那次 install.sh 用 `>` 重建了文件，见 install.sh:276。
#  轮转解决的是"以后别再把历史全丢在一次重装里"，不是"把已丢的找回来"。）
#
# 规则（启动前跑，不碰运行中的进程 —— 追加写模式下改名后原 fd 仍指向旧 inode，
# 所以即便网关正在跑也不会写丢，但为清晰起见只在启动前调用）：
#   · > 50MB → 改名成 data/tw2api.log.YYYYmmdd-HHMMSS
#   · 只保留最近 5 个归档，更老的删掉
#
# 为什么是 50MB 而不是按天：本机流量是脉冲式的（一次长会话几百 MB token 但只有几行日志），
# 按天轮转会产生大量几乎空的文件；按大小轮转才和"文件大到不方便打开"这件事对齐。
# 50MB ≈ 当前增速的 2 周，5 个归档 ≈ 10 周历史，足够覆盖一次月度对账。
LOG_ROTATE_BYTES="${TW2API_LOG_ROTATE_BYTES:-52428800}"   # 50MB
LOG_KEEP="${TW2API_LOG_KEEP:-5}"

rotate_gateway_log() {
  local log="data/tw2api.log"
  [ -f "$log" ] || return 0

  # stat 在 Linux / macOS 上参数不同；取不到大小就跳过，不猜。
  local size
  size="$(stat -c '%s' "$log" 2>/dev/null || stat -f '%z' "$log" 2>/dev/null || echo '')"
  case "$size" in
    ''|*[!0-9]*) return 0 ;;
  esac

  if [ "$size" -lt "$LOG_ROTATE_BYTES" ]; then
    return 0
  fi

  local stamp dest
  stamp="$(date +%Y%m%d-%H%M%S)"
  dest="data/tw2api.log.$stamp"
  # 同一秒内连轮转两次会撞名（mv 会静默覆盖旧归档，等于删掉一份历史）。
  local n=1
  while [ -e "$dest" ]; do
    dest="data/tw2api.log.$stamp-$n"
    n=$((n + 1))
  done

  if mv "$log" "$dest" 2>/dev/null; then
    printf '日志轮转：%s（%s 字节）→ %s\n' "$log" "$size" "$dest"
  else
    # 轮转失败不该阻止启动：日志写不进去比服务起不来轻得多。
    printf '[!] 日志轮转失败（%s 可能被占用），继续启动\n' "$log" >&2
    return 0
  fi

  # 只留最近 LOG_KEEP 个归档。按文件名里的时间戳排序（= 按时间），不是按 mtime ——
  # mtime 在拷贝/解包/备份恢复后会全部变成"现在"，按它删会把最老的当成最新的。
  local archives
  archives="$(ls -1 data/tw2api.log.* 2>/dev/null | sort -r || true)"
  [ -n "$archives" ] || return 0
  local i=0 f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    i=$((i + 1))
    if [ "$i" -gt "$LOG_KEEP" ]; then
      rm -f -- "$f" 2>/dev/null && printf '日志清理：删除旧归档 %s（只保留最近 %s 个）\n' "$f" "$LOG_KEEP"
    fi
  done <<< "$archives"
}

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
  # 2026-12-04：7865 注入壳和 7866 面板代理的**逻辑**已编进 app/tw2api。
  # 但 7865 作为**兼容入口**保留（客户端都配的这个），由 port-alias.py 转发到 7864。
  local gw snap alias
  gw="$(gw_pids | head -1 || true)"
  snap="$(snap_pids | head -1 || true)"
  alias="$(alias_pids | head -1 || true)"
  printf 'gateway(%s): %s\n' "$PORT" "${gw:-down}"
  printf 'snapshot     : %s\n' "${snap:-down}"
  if [ "$ALIAS_PORT" != "0" ]; then
    printf 'alias(%s)   : %s\n' "$ALIAS_PORT" "${alias:-down}"
  fi
  ss -ltn 2>/dev/null | grep -E ":(${PORT}|${ALIAS_PORT}) " || echo "（无监听）"
  local h1 h2
  h1="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PORT}/healthz" 2>/dev/null || true)"
  printf 'healthz: %s=%s' "$PORT" "${h1:-000}"
  if [ "$ALIAS_PORT" != "0" ]; then
    h2="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${ALIAS_PORT}/healthz" 2>/dev/null || true)"
    printf '  %s=%s' "$ALIAS_PORT" "${h2:-000}"
  fi
  printf '\n'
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
  for p in $(alias_pids); do kill "$p" 2>/dev/null || true; done
  sleep 2
}

case "$MODE" in
  --status)
    status
    exit 0
    ;;
  --stop)
    # 2026-12-06 补：switch.ps1 / rollback.ps1 需要「只停不启」。
    # 之前只有 --restart（停+启）和 --status，而 stop_all() 早就存在，
    # 只是没暴露成参数 —— switch.ps1 照着文档调 --stop 时直接 exit 2，
    # 切换在「停 WSL 版」这一步就失败了（服务没受影响，但切换没完成）。
    echo "== 停止 =="
    stop_all
    echo "== 已停止 =="
    exit 0
    ;;
  --restart)
    echo "== 停止 =="
    stop_all
    ;;
  start|"")
    ;;
  *)
    echo "用法：$0 [--restart|--status|--stop]" >&2
    exit 2
    ;;
esac

# 网关本体：7864（面板 /panel 与 API /v1）
if [ -z "$(gw_pids)" ]; then
  # 只在真的要拉起新进程时轮转：--status / --restart 的 stop 阶段不轮转，
  # 避免"杀进程时顺手把日志搬走"让运维找不到刚发生的崩溃现场。
  rotate_gateway_log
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

# 兼容中继：7865 → 7864
#
# **2026-12-06：port-alias.py 已禁用（重命名为 .disabled）**。
#
# 为什么：7865 反复被不知名来源拉起（一天内停了三次，每次 ps 都显示相对路径启动、
# 父进程是 /init —— 是某个遗留调用方的孤儿进程）。而 Windows 原生版根本不需要它。
# 留着可执行文件就是留一个「任何遗留调用都能把它拉起来」的隐患。
#
# 现在加两道闸：
#   ① .env 里 TW2API_ALIAS_PORT=0（默认值也是 0）
#   ② 可执行文件不存在 —— 即使有人显式 `--listen 7865`，也没有脚本可跑
#
# 要恢复 7865：mv scripts/port-alias.py.disabled scripts/port-alias.py，
# 再 TW2API_ALIAS_PORT=7865 bash scripts/start-all.sh
alias_script="$LOCAL_DIR/scripts/port-alias.py"
if [ "$ALIAS_PORT" != "0" ] && [ -z "$(alias_pids)" ]; then
  if [ ! -f "$alias_script" ]; then
    printf '%s\n' "[start-all] 想启 7865 中继，但 $alias_script 不存在（已禁用）。" \
      "  要恢复：mv $alias_script.disabled $alias_script" >&2
  else
    setsid nohup python3 "$alias_script" \
      --listen "$ALIAS_PORT" --target "$PORT" \
      >> data/port-alias.log 2>&1 < /dev/null &
    disown || true
    sleep 1
  fi
fi


echo
status
