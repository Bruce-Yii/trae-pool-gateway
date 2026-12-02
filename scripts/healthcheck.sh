#!/usr/bin/env bash
# 只读健康检查：服务状态、号池规模、最近日志里的风控信号。
# 退出码：0 正常 / 1 有需要处理的问题
set -uo pipefail
cd "$(dirname "$0")/.."

FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
head_() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# ---------- 1. 进程 ----------
head_ "服务"
if curl -fsS --max-time 5 http://127.0.0.1:7864/healthz >/dev/null 2>&1; then
  ok "/healthz 正常"
else
  bad "/healthz 不通（容器没起或端口不对）"
fi

if command -v docker >/dev/null 2>&1; then
  state="$(docker inspect -f '{{.State.Status}}' trae-pool-gateway 2>/dev/null || echo missing)"
  case "$state" in
    running) ok "容器 running" ;;
    missing) bad "容器不存在，先跑 ./scripts/install.sh" ;;
    *)       bad "容器状态 $state" ;;
  esac
  restarts="$(docker inspect -f '{{.RestartCount}}' trae-pool-gateway 2>/dev/null || echo 0)"
  [ "$restarts" -gt 5 ] && warn "重启次数偏高：$restarts"
fi

# ---------- 2. 号池 ----------
head_ "号池"
if [ -d auths ]; then
  n="$(find auths -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$n" -eq 0 ]; then
    bad "池子是空的（auths/ 下没有凭证文件）"
  elif [ "$n" -gt 12 ]; then
    bad "号数 $n 超过硬上限 12，去 docs/03-accounts.md 看为什么要收"
  elif [ "$n" -gt 10 ]; then
    warn "号数 $n 超过建议上限 10"
  else
    ok "在用 $n / 10 个号"
  fi
else
  bad "auths/ 目录不存在"
fi

# ---------- 3. 日志里的风控信号 ----------
head_ "最近 500 行日志"
if command -v docker >/dev/null 2>&1; then
  logs="$(docker logs --tail 500 trae-pool-gateway 2>&1 || true)"
  for kw in 429 403 BLOCKED 9074 4015 4019 4023; do
    c="$(printf '%s' "$logs" | grep -c "$kw" || true)"
    [ "$c" -gt 0 ] && printf '  %-8s %s 次\n' "$kw" "$c"
  done
  c429="$(printf '%s' "$logs" | grep -c '429' || true)"
  c403="$(printf '%s' "$logs" | grep -c '403' || true)"
  if [ "$c403" -gt 0 ]; then
    bad "命中 403（风控）。按 docs/05-runbook.md 的 P1 处理：先整池停，别继续压"
  elif [ "$c429" -ge 5 ]; then
    warn "429 偏多（$c429 次）。考虑减少并发或缩池"
  else
    ok "没有风控命中痕迹"
  fi
  # 最近有没有明显的 token 失效
  if printf '%s' "$logs" | grep -qiE 'refresh.*(fail|invalid|expired)'; then
    warn "日志里有 refresh 失败，去面板看该账号状态"
  fi
else
  warn "没有 docker 命令，跳过日志检查"
fi

# ---------- 4. 配置不变量 ----------
head_ "配置"
if command -v jq >/dev/null 2>&1 && [ -f config/config.json ]; then
  # jq 的 // 会把 false 当空值，这里必须显式判 null
  ci="$(jq -r '.schedule.checkin_enabled | if . == null then "missing" else tostring end' config/config.json)"
  [ "$ci" = "false" ] && ok "签到关闭" || bad "签到是开启的（checkin_enabled=$ci），按策略必须关"
  api="$(jq -r '.api_key // ""' config/config.json)"
  if [ -z "$api" ]; then
    bad "api_key 为空 = 不鉴权，立刻修"
  elif [ "${#api}" -lt 32 ]; then
    warn "api_key 偏短（${#api} 字符）"
  else
    ok "api_key 已设置"
  fi
else
  warn "没装 jq 或没有 config.json，跳过配置检查"
fi

# ---------- 汇总 ----------
echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过\033[0m\n'
else
  printf '\033[1;31m有需要处理的问题，见上\033[0m —— 处理流程：docs/05-runbook.md\n'
fi
exit "$FAIL"
