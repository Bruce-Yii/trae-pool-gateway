#!/usr/bin/env bash
# 上游契约与锁文件管理。
#
#   ./scripts/upstream-sync.sh           # 网络检查：字段在不在、配置差异（升级前跑）
#   ./scripts/upstream-sync.sh --write   # 重建 upstream.lock（改守卫/策略/版本后跑）
#   ./scripts/upstream-sync.sh --check   # 离线校验：锁是否与仓库一致（CI 跑）
#
# 锁把「二进制哈希 + 字段清单 + 守卫哈希 + 策略哈希 + 版本」绑成一组，
# 任何一处改动都必须显式重建锁，并在 diff 里留痕。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

MODE="${1:-contract}"
case "$MODE" in
  --write|--check|contract) ;;
  *) echo "用法：$0 [--write|--check]" >&2; exit 2 ;;
esac

UPSTREAM_REPO="misakano7545/traework2api-panel"
LOCK="upstream.lock"

[ -f .env.example ] || { echo "缺少 .env.example" >&2; exit 1; }
VERSION="$(grep -E '^TW2API_VERSION=' .env.example | cut -d= -f2 | tr -d '"'\''' | tr -d ' ')"
echo "上游版本：$VERSION"

# 我们覆盖的字段清单 —— 必须与 config/policy.jq 保持一致
PATHS=(
  "api_key"
  "listen"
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
  # 这两个是「缓存能否命中」的总开关，漏了它们锁就管不住最关键的两个字段。
  # agent_host 改回消费端 = 缓存全废、单价贵 8 倍；host_discovery=true 会自动改回去。
  "upstream.agent_host"
  "upstream.host_discovery"
)

# macOS 没有 sha256sum（只有 shasum）。锁里存的是 sha256，两边必须能算，否则 Mac 上改完
# policy.jq / 守卫就没法按 AGENTS.md 第 10 条重建锁。
sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# ---------------- --write ----------------
if [ "$MODE" = "--write" ]; then
  mkdir -p work/upstream
  BASE="https://raw.githubusercontent.com/${UPSTREAM_REPO}/${VERSION}"
  REL="https://github.com/${UPSTREAM_REPO}/releases/download/${VERSION}"
  echo "拉取上游 config.example.json 与 checksums.txt"
  curl -fsSL --max-time 30 "$BASE/config.example.json" -o work/upstream/config.example.json \
    || { echo "拉不到配置模板" >&2; exit 1; }
  curl -fsSL --max-time 30 "$REL/checksums.txt" -o work/upstream/checksums.txt \
    || { echo "拉不到 checksums.txt（release 不存在？）" >&2; exit 1; }

  missing=0
  for p in "${PATHS[@]}"; do
    if ! jq -e --arg p "$p" 'getpath($p | split(".")) != null' work/upstream/config.example.json >/dev/null 2>&1; then
      printf '  \033[1;31m✗\033[0m 上游缺字段：%s\n' "$p"
      missing=1
    fi
  done
  [ "$missing" -eq 0 ] || { echo "字段缺失，先修 policy.jq" >&2; exit 1; }

  amd="$(grep -E "linux-amd64\.tar\.gz$" work/upstream/checksums.txt | awk '{print $1}')"
  arm="$(grep -E "linux-arm64\.tar\.gz$" work/upstream/checksums.txt | awk '{print $1}')"
  [ -n "$amd" ] && [ -n "$arm" ] || { echo "checksums.txt 里没有 linux 二进制哈希" >&2; exit 1; }

  FIELDS_JSON="$(printf '%s\n' "${PATHS[@]}" | jq -R . | jq -s .)"
  GEN="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  # 保留 sourceBuild：--write 只负责刷新「上游契约 + 守卫/策略哈希」，
  # 不能顺手抹掉「我们放宽了什么」的声明。抹掉 = 放宽证据消失 = 没人知道跑的不是官方产物。
  # 这个 bug 已经发生过两次（2026-12-04 两次 --write 各抹一次），修好必须提交。
  PRESERVED_SB="$(jq -c '.sourceBuild // null' "$LOCK" 2>/dev/null || echo null)"
  if [ "$PRESERVED_SB" != "null" ]; then
    echo "保留既有 sourceBuild 声明（$(printf '%s' "$PRESERVED_SB" | jq -r '.patches | length') 条补丁）"
    if [ -x app/tw2api ]; then
      CUR="$(sha app/tw2api)"
      OLD="$(printf '%s' "$PRESERVED_SB" | jq -r '.builtSha256 // ""')"
      if [ "$CUR" != "$OLD" ]; then
        echo "二进制已变，更新 sourceBuild.builtSha256：${OLD:0:16}... -> ${CUR:0:16}..."
        PRESERVED_SB="$(printf '%s' "$PRESERVED_SB" | jq -c --arg s "$CUR" '.builtSha256 = $s')"
      fi
    fi
# ── 修 upstream-sync.sh：patches 列表从 build-patched.sh 自动提取，不再手工维护
#
# 问题：--write 只「保留」既有 sourceBuild.patches，从不重新生成。
# 结果：加了 100 处补丁后，锁里还是早期那 13 条 —— 守卫检查哈希但不检查清单，
# 这是盲区（用户把仓库交给别人时，别人看到 13 条会以为只改了 13 处）。
#
# 修法：每次 --write 都从 build-patched.sh 提取所有 sub() 的标签，重写 patches。
if [ -f scripts/build-patched.sh ]; then
  CURP="$(sha scripts/build-patched.sh)"
  PRESERVED_SB="$(printf '%s' "$PRESERVED_SB" | jq -c --arg s "$CURP" '.patchScriptSha256 = $s')"
  # 从 build-patched.sh 提取每条 sub() 的标签（最后一个参数），重建 patches 列表。
  # 标签形如 `sub("internal/panel/app.js", '''...''', '''...''', "R28a sCheckin 判空")`
  # 用 python 提取比 grep 稳（锚点里可能含引号和换行）。
  PATCHES_JSON="$(python3 - scripts/build-patched.sh <<'PYEOF'
import io, json, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
# 匹配 sub("文件", ... , "标签")  —— 标签是最后一个字符串参数
pat = re.compile(r'sub\(\s*"([^"]+)"\s*,(.*?),\s*"([^"]+)"\s*\)', re.S)
out = []
for m in pat.finditer(src):
    f, _body, label = m.group(1), m.group(2), m.group(3)
    out.append(f + ": " + label)
print(json.dumps(out, ensure_ascii=False))
PYEOF
)"
  if [ -n "$PATCHES_JSON" ] && [ "$PATCHES_JSON" != "[]" ]; then
    N="$(printf '%s' "$PATCHES_JSON" | jq 'length')"
    echo "从 build-patched.sh 提取到 $N 条补丁，重建 patches 列表"
    PRESERVED_SB="$(printf '%s' "$PRESERVED_SB" | jq -c --argjson p "$PATCHES_JSON" '.patches = $p')"
  fi
fi
  fi

  jq -n \
    --arg upstream "$UPSTREAM_REPO" \
    --arg tag "$VERSION" \
    --arg amd "$amd" --arg arm "$arm" \
    --argjson fields "$FIELDS_JSON" \
    --arg guard "$(sha scripts/reuse-guard.sh)" \
    --arg policy "$(sha config/policy.jq)" \
    --arg gen "$GEN" \
    --argjson sb "$PRESERVED_SB" \
    '{
      upstream: $upstream,
      tag: $tag,
      release: { "linux-amd64": $amd, "linux-arm64": $arm },
      policyFields: $fields,
      guardSha256: $guard,
      policySha256: $policy,
      generatedAt: $gen
    } + (if $sb == null then {} else {sourceBuild: $sb} end)' > "$LOCK"

  echo "已写 $LOCK"
  jq -c '{tag, release, generatedAt, hasSourceBuild: (has("sourceBuild"))}' "$LOCK"
  exit 0
fi

# ---------------- --check（离线） ----------------
if [ "$MODE" = "--check" ]; then
  FAIL=0
  echo "校验锁文件（离线）"
  [ -f "$LOCK" ] || { echo "缺少 $LOCK，跑 --write" >&2; exit 1; }

  lock_tag="$(jq -r '.tag' "$LOCK")"
  [ "$lock_tag" = "$VERSION" ] && echo "  ✓ 版本一致：$VERSION" || { echo "  ✗ 版本不一致：锁=$lock_tag 仓库=$VERSION"; FAIL=1; }

  [ "$(jq -r '.guardSha256' "$LOCK")" = "$(sha scripts/reuse-guard.sh)" ] \
    && echo "  ✓ 守卫哈希一致" || { echo "  ✗ 守卫被改动（跑 --write 并说明理由）"; FAIL=1; }
  [ "$(jq -r '.policySha256' "$LOCK")" = "$(sha config/policy.jq)" ] \
    && echo "  ✓ 策略哈希一致" || { echo "  ✗ 策略被改动（跑 --write 并说明理由）"; FAIL=1; }

  for k in linux-amd64 linux-arm64; do
    h="$(jq -r --arg k "$k" '.release[$k] // empty' "$LOCK")"
    [ -n "$h" ] && echo "  ✓ lock 含 $k 哈希" || { echo "  ✗ lock 缺 $k 哈希"; FAIL=1; }
  done

  want="$(jq -r '.policyFields | sort | join(",")' "$LOCK")"
  got="$(printf '%s\n' "${PATHS[@]}" | sort | paste -sd, -)"
  [ "$want" = "$got" ] && echo "  ✓ 字段清单一致" || { echo "  ✗ 字段清单与锁不一致"; FAIL=1; }

  exit "$FAIL"
fi

# ---------------- 默认：网络契约检查 ----------------
mkdir -p work/upstream
BASE="https://raw.githubusercontent.com/${UPSTREAM_REPO}/${VERSION}"
curl -fsSL --max-time 30 "$BASE/config.example.json" -o work/upstream/config.example.json \
  || { echo "取不到 config.example.json" >&2; exit 1; }
echo "  已取 config.example.json"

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
echo "── 3. 已安装二进制是否与 lock 一致"
if [ -x app/tw2api ]; then
  case "$(uname -m)" in
    x86_64|amd64) K=linux-amd64 ;;
    aarch64|arm64) K=linux-arm64 ;;
    *) K="" ;;
  esac
  if [ -n "$K" ]; then
    echo "  已安装：$(app/tw2api -h 2>&1 | head -1 || true)"
    echo "  提示：二进制哈希在安装时由 install.sh 校验，这里不做二次校验"
  fi
else
  echo "  （未安装 app/tw2api）"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m契约未变\033[0m\n'
else
  printf '\033[1;31m有破坏性变更\033[0m：先改 policy.jq 再升级\n'
fi
exit "$FAIL"
