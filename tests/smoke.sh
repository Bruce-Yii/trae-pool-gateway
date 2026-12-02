#!/usr/bin/env bash
# 仓库自检：shell 语法 + pool-guard 通过与失败路径 + backup 产物校验。
# 改完 scripts/ 或 config/ 先跑这个。
#
# 安全约束：检测到已有 auths/（真实凭证）时，跳过所有会产生/删除文件的用例，
# 只在别人的干净环境里做破坏性测试。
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
echo "── 2. 行为用例"
if [ -d auths ] && [ -n "$(ls -A auths 2>/dev/null)" ]; then
  echo "  SKIP：检测到真实凭证（auths/ 非空），不在生产环境做破坏性测试"
  echo
  [ "$fail" -eq 0 ] && printf '\033[1;32m自检通过（用例已跳过）\033[0m\n' || printf '\033[1;31m自检失败\033[0m\n'
  exit "$fail"
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "  SKIP：没有 jq（apt install jq）"
else
  HAD_BACKUPS=0; [ -d backups ] && HAD_BACKUPS=1
  cleanup() {
    rm -f config/config.json
    rm -rf auths data
    [ "$HAD_BACKUPS" -eq 0 ] && rm -rf backups
  }
  trap cleanup EXIT

  KEY="$(openssl rand -hex 24)"
  sed "s/__API_KEY__/${KEY}/" config/config.json.template > config/config.json
  chmod 600 config/config.json 2>/dev/null || true
  mkdir -p auths && chmod 700 auths 2>/dev/null || true
  printf '{"userId":"1"}\n' > auths/a.json

  if bash scripts/pool-guard.sh >/dev/null 2>&1; then pass "pool-guard 合规配置 → exit 0"; else bad "pool-guard 合规配置应通过"; fi

  jq '.schedule.checkin_enabled = true' config/config.json > /tmp/_pg.json && mv /tmp/_pg.json config/config.json
  if bash scripts/pool-guard.sh >/dev/null 2>&1; then bad "签到开启应失败"; else pass "pool-guard 签到开启 → exit 1"; fi

  jq '.schedule.checkin_enabled = false' config/config.json > /tmp/_pg.json && mv /tmp/_pg.json config/config.json
  for i in $(seq 1 13); do printf '{"userId":"%s"}\n' "$i" > "auths/u$i.json"; done
  if bash scripts/pool-guard.sh >/dev/null 2>&1; then bad "号数 14 应失败"; else pass "pool-guard 号数超限 → exit 1"; fi

  # 恢复成 1 个号再测备份
  find auths -name 'u*.json' -delete
  if bash scripts/backup.sh >/dev/null 2>&1; then
    OUT="$(ls -1t backups/trae-pool-*.tar.gz 2>/dev/null | head -1)"
    if [ -n "$OUT" ] && tar tzf "$OUT" 2>/dev/null | grep -q 'auths/a.json'; then
      pass "backup 产物可读且含 auths/a.json"
    else
      bad "backup 产物缺失或不含凭证"
    fi
  else
    bad "backup.sh 执行失败"
  fi
fi

echo
[ "$fail" -eq 0 ] && printf '\033[1;32m自检通过\033[0m\n' || printf '\033[1;31m自检失败\033[0m\n'
exit "$fail"
