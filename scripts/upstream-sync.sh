#!/usr/bin/env bash
# 上游契约同步检查。把上游当 SDK 的核心动作：
#   1. 我们覆盖的字段在上游还在不在（不在 = 上游改了 schema，install 会失败）
#   2. 上游新增了哪些字段（我们没设，但会随 example 带进来）
#   3. 我们的 docker-compose.yml 和上游的差在哪（差异必须是我们有意为之的 3 处）
#
# 退出码：0 契约未变 / 1 有破坏性变更
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

UPSTREAM_REPO="misakano7545/traework2api-panel"
[ -f .env ] || { echo "缺少 .env（先 cp .env.example .env）" >&2; exit 1; }
TAG="$(grep -E '^TW2API_TAG=' .env | head -1 | cut -d= -f2 | tr -d '"'\''' | tr -d ' ')"
TAG="${TAG:-latest}"

mkdir -p work/upstream
BASE="https://raw.githubusercontent.com/${UPSTREAM_REPO}/${TAG}"

echo "上游版本：$TAG"
for f in config.example.json docker-compose.yml; do
  if curl -fsSL --max-time 30 "$BASE/$f" -o "work/upstream/$f"; then
    echo "  已取 $f"
  else
    echo "  取不到 $f（tag 不存在或网络问题）" >&2
    exit 1
  fi
done

FAIL=0

echo
echo "── 1. 我们覆盖的字段是否仍存在"
PATHS=(
  "api_key"
  "schedule.checkin_enabled"
  "schedule.keepalive_enabled"
  "schedule.keepalive_hours"
  "schedule.balance_refresh_enabled"
  "schedule.balance_refresh_minutes"
  "pool.max_in_flight"
  "pool.breaker_threshold"
  "pool.breaker_cooldown"
  "pool.breaker_cooldown_max"
  "pool.degrade_threshold"
  "cooldown.soft_rate"
  "cooldown.soft_rate_max"
  "session_sticky.ttl"
)
for p in "${PATHS[@]}"; do
  if jq -e --arg p "$p" 'getpath($p | split(".")) != null' work/upstream/config.example.json >/dev/null 2>&1; then
    printf '  \033[1;32m✓\033[0m %s\n' "$p"
  else
    printf '  \033[1;31m✗\033[0m %s —— 上游已移除/改名，config/policy.jq 需要跟着改\n' "$p"
    FAIL=1
  fi
done

echo
echo "── 2. 上游新增的字段（会随 example 自动带进我们的 config）"
if [ -f config/config.json ]; then
  comm -23 \
    <(jq -r 'paths(scalars) | join(".")' work/upstream/config.example.json | sort) \
    <(jq -r 'paths(scalars) | join(".")' config/config.json | sort) \
    | sed 's/^/  新增: /'
else
  echo "  （还没有 config/config.json，跳过）"
fi

echo
echo "── 3. 我们和上游的 docker-compose 差异（应当只有 image / ports / logging）"
if [ -f docker-compose.yml ]; then
  diff -u work/upstream/docker-compose.yml docker-compose.yml || true
else
  echo "  （没有本地 docker-compose.yml）"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m契约未变\033[0m\n'
else
  printf '\033[1;31m有破坏性变更\033[0m：改 config/policy.jq 与文档后再升级\n'
fi
exit "$FAIL"
