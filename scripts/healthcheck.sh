#!/usr/bin/env bash
# 只读健康检查。
#
# 分工原则（严格执行）：账号状态、积分、模型列表、用量、风控码、请求日志 —— 上游面板全都有，
# 本脚本**一律不重复实现**，也不解析上游日志。这里只查三件上游不管的事：
#   1. 服务活着
#   2. 池子没超限（策略层，不是观测层）
#   3. 策略没有被改坏
#
# 退出码：0 正常 / 1 有需要处理的问题
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$*"; }

hdr "服务"
if curl -fsS --max-time 5 http://127.0.0.1:7864/healthz >/dev/null 2>&1; then
  ok "/healthz 正常"
else
  bad "/healthz 不通 → docker compose logs --tail=50"
fi

if command -v docker >/dev/null 2>&1; then
  state="$(docker inspect -f '{{.State.Status}}' trae-pool-gateway 2>/dev/null || echo missing)"
  case "$state" in
    running) ok "容器 running" ;;
    missing) bad "容器不存在，先跑 ./scripts/install.sh" ;;
    *)       bad "容器状态 $state" ;;
  esac
  restarts="$(docker inspect -f '{{.RestartCount}}' trae-pool-gateway 2>/dev/null || echo 0)"
  [ "${restarts:-0}" -gt 5 ] && warn "重启次数偏高：$restarts"
fi

hdr "号池规模（策略层检查，不是观测）"
if [ -d auths ]; then
  n="$(find auths -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$n" -eq 0 ]; then
    bad "池子是空的（auths/ 下没有凭证）"
  elif [ "$n" -gt 12 ]; then
    bad "号数 $n 超过硬上限 12"
  elif [ "$n" -gt 10 ]; then
    warn "号数 $n 超过建议上限 10"
  else
    ok "在用 $n / 10 个号"
  fi
else
  bad "auths/ 目录不存在"
fi

hdr "策略"
if ./scripts/pool-guard.sh >/tmp/_pg.out 2>&1; then
  ok "pool-guard 通过"
else
  bad "pool-guard 不通过："
  sed 's/^/    /' /tmp/_pg.out
fi
rm -f /tmp/_pg.out

echo
warn "账号/积分/模型/用量/风控码 → 看上游面板 http://127.0.0.1:7864/ ，本脚本不代劳"

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过\033[0m\n'
else
  printf '\033[1;31m有需要处理的问题\033[0m —— 处理流程：docs/05-runbook.md\n'
fi
exit "$FAIL"
