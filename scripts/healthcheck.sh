#!/usr/bin/env bash
# 只读健康检查。
#
# 分工原则：账号状态、积分、模型列表、用量、请求日志 —— 这些上游面板都有，去面板看，
# 本脚本不重复实现。这里只查三件上游不管的事：服务活着、池子没超限、策略没被改。
#
# 用法：./scripts/healthcheck.sh          常规
#       ./scripts/healthcheck.sh --verbose 额外打印日志里的风控码计数（启发式，依赖日志格式）
set -uo pipefail
cd "$(dirname "$0")/.."

VERBOSE=0
[ "${1:-}" = "--verbose" ] && VERBOSE=1

FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
head_(){ printf '\n\033[1m%s\033[0m\n' "$*"; }

# ---------- 1. 服务 ----------
head_ "服务"
if curl -fsS --max-time 5 http://127.0.0.1:7864/healthz >/dev/null 2>&1; then
  ok "/healthz 正常"
else
  bad "/healthz 不通（容器没起或端口不对）→ docker compose logs --tail=50"
fi

if command -v docker >/dev/null 2>&1; then
  state="$(docker inspect -f '{{.State.Status}}' trae-pool-gateway 2>/dev/null || echo missing)"
  case "$state" in
    running) ok "容器 running" ;;
    missing) bad "容器不存在，先跑 ./scripts/install.sh" ;;
    *)       bad "容器状态 $state" ;;
  esac
  restarts="$(docker inspect -f '{{.RestartCount}}' trae-pool-gateway 2>/dev/null || echo 0)"
  [ "${restarts:-0}" -gt 5 ] && warn "重启次数偏高：$restarts" || true
fi

# ---------- 2. 号池规模 ----------
# 上游没暴露"账号数"接口，只能数凭证文件；布局若变会失真（见 docs/03-accounts.md）
head_ "号池"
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
  warn "账号详情、积分、模型、用量请直接看面板，本脚本不代劳"
else
  bad "auths/ 目录不存在"
fi

# ---------- 3. 策略（复用 pool-guard，不另写一份） ----------
head_ "策略"
if ./scripts/pool-guard.sh >/tmp/_pg.out 2>&1; then
  ok "pool-guard 通过"
else
  bad "pool-guard 不通过，详情："
  sed 's/^/    /' /tmp/_pg.out
fi
rm -f /tmp/_pg.out

# ---------- 4. 可选：日志风控码 ----------
if [ "$VERBOSE" -eq 1 ] && command -v docker >/dev/null 2>&1; then
  head_ "日志风控码（最近 500 行，启发式）"
  logs="$(docker logs --tail 500 trae-pool-gateway 2>&1 || true)"
  for kw in 429 403 BLOCKED 9074 4015 4019; do
    c="$(printf '%s' "$logs" | grep -c "$kw" || true)"
    [ "$c" -gt 0 ] && printf '  %-8s %s 次\n' "$kw" "$c"
  done
  c403="$(printf '%s' "$logs" | grep -c '403' || true)"
  [ "$c403" -gt 0 ] && warn "命中 403，按 docs/05-runbook.md 的 P1 处理：整池停" || ok "未见 403"
  echo "  说明：日志格式由上游决定，本项可能在版本升级后失准，以面板为准"
fi

# ---------- 汇总 ----------
echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过\033[0m\n'
else
  printf '\033[1;31m有需要处理的问题\033[0m —— 处理流程：docs/05-runbook.md\n'
fi
exit "$FAIL"
