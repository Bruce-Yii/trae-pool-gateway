#!/usr/bin/env bash
# 仓库自检：shell 语法 + pool-guard 的通过与失败路径。
# 改完 scripts/ 或 config/ 先跑这个。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

fail=0
pass() { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; fail=1; }

echo "── 1. shell 语法"
for f in scripts/*.sh; do
  if bash -n "$f" 2>/dev/null; then pass "$f"; else bad "$f（语法错误）"; bash -n "$f"; fi
done

echo
echo "── 2. pool-guard 行为"
if ! command -v jq >/dev/null 2>&1; then
  echo "  SKIP：没有 jq（apt install jq）"
else
  cleanup() { rm -f config/config.json; rm -rf auths; }
  trap cleanup EXIT
  [ -d auths ] && { echo "  SKIP：上下文已有 auths/，不在别人环境里做破坏性测试"; exit "$fail"; }

  KEY="$(openssl rand -hex 24)"
  sed "s/__API_KEY__/${KEY}/" config/config.json.template > config/config.json
  chmod 600 config/config.json 2>/dev/null || true
  mkdir -p auths && chmod 700 auths 2>/dev/null || true
  printf '{"userId":"1"}\n' > auths/a.json

  if bash scripts/pool-guard.sh >/dev/null 2>&1; then pass "合规配置 → exit 0"; else bad "合规配置应通过，实际失败"; fi

  if jq '.schedule.checkin_enabled = true' config/config.json > /tmp/_pg.json && mv /tmp/_pg.json config/config.json; then
    if bash scripts/pool-guard.sh >/dev/null 2>&1; then bad "签到开启应失败，实际通过"; else pass "签到开启 → exit 1"; fi
  fi

  jq '.schedule.checkin_enabled = false' config/config.json > /tmp/_pg.json && mv /tmp/_pg.json config/config.json
  for i in $(seq 1 13); do printf '{"userId":"%s"}\n' "$i" > "auths/u$i.json"; done
  if bash scripts/pool-guard.sh >/dev/null 2>&1; then bad "号数 14 应失败，实际通过"; else pass "号数超限 → exit 1"; fi
fi

echo
[ "$fail" -eq 0 ] && printf '\033[1;32m自检通过\033[0m\n' || printf '\033[1;31m自检失败\033[0m\n'
exit "$fail"
