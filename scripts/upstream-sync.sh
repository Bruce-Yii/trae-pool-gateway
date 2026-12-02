#!/usr/bin/env bash
# 上游契约与锁文件管理。
#
#   ./scripts/upstream-sync.sh           # 网络检查：字段在不在、compose 差在哪（升级前跑）
#   ./scripts/upstream-sync.sh --write   # 重建 upstream.lock（改了守卫/策略/版本后跑）
#   ./scripts/upstream-sync.sh --check   # 离线校验：锁是否与仓库一致（CI 跑）
#
# 为什么要锁：守卫和策略补丁如果能在没人知道的情况下被改，"不重造上游"就只是口号。
# 锁把"守卫文件 + 策略文件 + 字段清单 + 版本"绑成一个可校验的组合，
# 任何一处改动都必须显式重建锁，并在 diff 里留下痕迹。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

MODE="${1:-check-contract}"
case "$MODE" in
  --write|--check|check-contract) ;;
  *) echo "用法：$0 [--write|--check]" >&2; exit 2 ;;
esac

UPSTREAM_REPO="misakano7545/traework2api-panel"
LOCK="upstream.lock"

[ -f .env.example ] || { echo "缺少 .env.example" >&2; exit 1; }
IMAGE="$(grep -E '^TW2API_IMAGE=' .env.example | cut -d= -f2-)"
TAG="${IMAGE##*:}"
TAG="${TAG%%@*}"
echo "上游版本：$TAG"

# 我们覆盖的字段清单 —— 必须与 config/policy.jq 保持一致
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

sha() { sha256sum "$1" | cut -d' ' -f1; }

# ---------------- --write ----------------
if [ "$MODE" = "--write" ]; then
  mkdir -p work/upstream
  BASE="https://raw.githubusercontent.com/${UPSTREAM_REPO}/${TAG}"
  echo "拉取上游 config.example.json"
  curl -fsSL --max-time 30 "$BASE/config.example.json" -o work/upstream/config.example.json \
    || { echo "拉不到上游模板，tag 可能不存在" >&2; exit 1; }

  missing=0
  for p in "${PATHS[@]}"; do
    if ! jq -e --arg p "$p" 'getpath($p | split(".")) != null' work/upstream/config.example.json >/dev/null 2>&1; then
      printf '  \033[1;31m✗\033[0m 上游缺字段：%s\n' "$p"
      missing=1
    fi
  done
  [ "$missing" -eq 0 ] || { echo "字段缺失，先修 policy.jq" >&2; exit 1; }

  FIELDS_JSON="$(printf '%s\n' "${PATHS[@]}" | jq -R . | jq -s .)"
  GEN="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  jq -n \
    --arg upstream "$UPSTREAM_REPO" \
    --arg tag "$TAG" \
    --arg image "$IMAGE" \
    --argjson fields "$FIELDS_JSON" \
    --arg guard "$(sha scripts/reuse-guard.sh)" \
    --arg policy "$(sha config/policy.jq)" \
    --arg gen "$GEN" \
    '{
      upstream: $upstream,
      tag: $tag,
      image: $image,
      policyFields: $fields,
      guardSha256: $guard,
      policySha256: $policy,
      generatedAt: $gen
    }' > "$LOCK"

  echo "已写 $LOCK"
  jq -c '{tag, guardSha256, policySha256, generatedAt}' "$LOCK"
  exit 0
fi

# ---------------- --check（离线） ----------------
if [ "$MODE" = "--check" ]; then
  FAIL=0
  echo "校验锁文件（离线）"
  [ -f "$LOCK" ] || { echo "缺少 $LOCK，跑 --write" >&2; exit 1; }

  lock_tag="$(jq -r '.tag' "$LOCK")"
  [ "$lock_tag" = "$TAG" ] && echo "  ✓ 版本一致：$TAG" || { echo "  ✗ 版本不一致：锁=$lock_tag 仓库=$TAG"; FAIL=1; }

  [ "$(jq -r '.guardSha256' "$LOCK")" = "$(sha scripts/reuse-guard.sh)" ] \
    && echo "  ✓ 守卫哈希一致" || { echo "  ✗ 守卫被改动（跑 --write 并说明理由）"; FAIL=1; }
  [ "$(jq -r '.policySha256' "$LOCK")" = "$(sha config/policy.jq)" ] \
    && echo "  ✓ 策略哈希一致" || { echo "  ✗ 策略被改动（跑 --write 并说明理由）"; FAIL=1; }

  want="$(jq -r '.policyFields | sort | join(",")' "$LOCK")"
  got="$(printf '%s\n' "${PATHS[@]}" | sort | paste -sd, -)"
  [ "$want" = "$got" ] && echo "  ✓ 字段清单一致" || { echo "  ✗ 字段清单与锁不一致"; FAIL=1; }

  exit "$FAIL"
fi

# ---------------- 默认：网络契约检查 ----------------
mkdir -p work/upstream
BASE="https://raw.githubusercontent.com/${UPSTREAM_REPO}/${TAG}"
for f in config.example.json docker-compose.yml; do
  curl -fsSL --max-time 30 "$BASE/$f" -o "work/upstream/$f" \
    || { echo "取不到 $f（tag 或网络问题）" >&2; exit 1; }
  echo "  已取 $f"
done

FAIL=0
echo
echo "── 1. 上游字段是否仍在"
for p in "${PATHS[@]}"; do
  if jq -e --arg p "$p" 'getpath($p | split(".")) != null' work/upstream/config.example.json >/dev/null 2>&1; then
    printf '  \033[1;32m✓\033[0m %s\n' "$p"
  else
    printf '  \033[1;31m✗\033[0m %s —— 上游已移除/改名\n' "$p"
    FAIL=1
  fi
done

echo
echo "── 2. 上游新增字段（会随 example 自动带进我们的 config）"
if [ -f config/config.json ]; then
  comm -23 \
    <(jq -r 'paths(scalars) | join(".")' work/upstream/config.example.json | sort) \
    <(jq -r 'paths(scalars) | join(".")' config/config.json | sort) \
    | sed 's/^/  新增: /'
else
  echo "  （还没有 config/config.json，跳过）"
fi

echo
echo "── 3. 与上游 docker-compose 的差异（应当只有 image/ports/container_name/logging）"
diff -u work/upstream/docker-compose.yml docker-compose.yml || true

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m契约未变\033[0m\n'
else
  printf '\033[1;31m有破坏性变更\033[0m：先改 policy.jq 再升级\n'
fi
exit "$FAIL"
