#!/usr/bin/env bash
# 只读健康检查。
#
# 分工原则（严格执行）：账号状态、积分、模型列表、用量、风控码、请求日志 —— 上游面板
# （http://127.0.0.1:7864/panel/）全都有，本脚本一律不重复实现，也不解析上游日志。
# 这里只查上游不管的三件事：
#   1. 进程/端口活着
#   2. 池子没超限（策略层）
#   3. 策略没被改坏
#   4. 企业网关注入壳（7865）活着 —— 企业号缓存依赖它
#
# 退出码：0 正常 / 1 有问题
set -uo pipefail
SYSTEMD_MARKER="${SYSTEMD_MARKER:-/run/systemd/system}"
cd "$(dirname "$0")/.." || exit 2
PORT="${TW2API_PORT:-7864}"

FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$*"; }

hdr "服务"
if curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1; then
  ok "/healthz 正常"
else
  bad "/healthz 不通"
fi

ALIVE=0
if command -v systemctl >/dev/null 2>&1 && [ -d "$SYSTEMD_MARKER" ]; then
  state="$(systemctl is-active trae-pool-gateway 2>/dev/null || true)"
  if [ "$state" = "active" ]; then
    ok "systemd active"
    ALIVE=1
  fi
fi
if [ "$ALIVE" -eq 0 ]; then
  if [ -f data/tw2api.pid ] && kill -0 "$(cat data/tw2api.pid)" 2>/dev/null; then
    ok "进程在跑（nohup pid $(cat data/tw2api.pid)）"
    ALIVE=1
    warn "nohup 模式：由 scripts/start-all.sh 负责拉起（本机开机自启用 Startup 里的 VBS 指向它）"
  else
    bad "进程没在跑（systemd inactive 且无活的 pid 文件）"
  fi
fi

if command -v ss >/dev/null 2>&1; then
  # 只看本地地址列（第 4 列）。ss 的远端列永远是 0.0.0.0:*，不能整行 grep。
  listening="$(ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -E ":${PORT}$" || true)"
  if [ -z "$listening" ]; then
    bad "没监听 ${PORT}"
  elif printf '%s\n' "$listening" | grep -qvE "^127\\.0\\.0\\.1:${PORT}$"; then
    bad "${PORT} 绑定地址异常：$listening（必须只有 127.0.0.1:${PORT}）"
  else
    ok "监听 127.0.0.1:${PORT}（仅回环）"
  fi
fi

hdr "企业网关注入壳"
if command -v ss >/dev/null 2>&1; then
  if ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -qE ':7865$'; then
    if curl -fsS --max-time 5 http://127.0.0.1:7865/healthz >/dev/null 2>&1; then
      ok "注入壳 7865 正常（企业号缓存走这里）"
    else
      bad "7865 在监听但 /healthz 不通"
    fi
  else
    warn "注入壳 7865 未运行：客户端请用 7864，企业号会 4001（缓存失效）"
  fi
fi
hdr "号池规模（策略层）"
if [ -d auths ]; then
  n="$(find auths -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')"
  MAX="${TRAE_POOL_MAX:-12}"
  SOFT="${TRAE_POOL_SOFT:-10}"
  if [ "$n" -eq 0 ]; then
    warn "池子是空的（正常：刚装完还没加号；按 docs/03-accounts.md 一个一个加）"
  elif [ "$n" -gt "$MAX" ]; then
    bad "号数 $n 超过硬上限 $MAX（要更多号：TRAE_POOL_MAX=... 并在 docs/04-risk.md 留论证）"
  elif [ "$n" -gt "$SOFT" ]; then
    warn "号数 $n 超过建议上限 $SOFT"
  else
    ok "在用 $n / $SOFT 个号"
  fi
else
  bad "auths/ 目录不存在"
fi

hdr "策略"
if bash scripts/pool-guard.sh >/tmp/_pg.out 2>&1; then
  ok "pool-guard 通过"
else
  bad "pool-guard 不通过："
  sed 's/^/    /' /tmp/_pg.out
fi
rm -f /tmp/_pg.out

echo
warn "账号/积分/模型/用量/风控码 → 看上游面板 http://127.0.0.1:7864/panel/ ，本脚本不代劳"

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过\033[0m\n'
else
  printf '\033[1;31m有需要处理的问题\033[0m —— 处理流程：docs/05-runbook.md\n'
fi
exit "$FAIL"
