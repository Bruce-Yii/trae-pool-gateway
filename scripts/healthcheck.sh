#!/usr/bin/env bash
# 只读健康检查。
#
# 分工原则（严格执行）：账号状态、积分、模型列表、用量、风控码、请求日志 —— 上游面板
# （http://127.0.0.1:7864/panel/）全都有，本脚本一律不重复实现，也不解析上游日志。
# 这里只查上游不管的三件事：
#   1. 进程/端口活着
#   2. 池子没超限（策略层）
#   3. 策略没被改坏
#
# 退出码：0 正常 / 1 有问题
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
  bad "/healthz 不通"
fi

ALIVE=0
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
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
    warn "nohup 模式：重启不恢复、不开机自启，正式使用请用 sudo 重装为 systemd"
  else
    bad "进程没在跑（systemd inactive 且无活的 pid 文件）"
  fi
fi

if command -v ss >/dev/null 2>&1; then
  ss -ltn 2>/dev/null | grep -q '127\.0\.0\.1:7864' && ok "监听 127.0.0.1:7864" || bad "没监听 127.0.0.1:7864"
  if ss -ltn 2>/dev/null | grep -E ':7864' | grep -qE '0\.0\.0\.0|\*|\[::\]'; then
    bad "7864 暴露到全网卡！改 config/policy.jq 的 listen 后重装"
  fi
fi

hdr "号池规模（策略层）"
if [ -d auths ]; then
  n="$(find auths -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$n" -eq 0 ]; then
    warn "池子是空的（正常：刚装完还没加号；按 docs/03-accounts.md 一个一个加）"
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
warn "账号/积分/模型/用量/风控码 → 看上游面板 http://127.0.0.1:7864/panel/ ，本脚本不代劳"

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过\033[0m\n'
else
  printf '\033[1;31m有需要处理的问题\033[0m —— 处理流程：docs/05-runbook.md\n'
fi
exit "$FAIL"
