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
#
# ⚠ 这个清单只收 **config.example.json 里真的存在** 的字段：--write 会逐个核对，
#   缺一个就 die。所以 policy.jq 里另外两种写法的字段**故意不在这里**：
#
#   setx    → 本仓自有字段（model_suspects），网关不消费，只有本仓脚本读。
#   setreal → 上游真实消费、但 example 里没列出的字段（logging.request_archive_*，
#             见 cmd/server/config.go:132-137 的结构体）。它们**进不了**这个清单，
#             因为 example 里没有 → 加进来会让 --write 直接失败。
#
#   代价说清楚：这两族字段不在锁的 policyFields 里，也就没有「上游改名就报错」的保护。
#   升级上游后手工核一次：
#     grep -c 'RequestArchiveEnabled' work/upstream-src/cmd/server/config.go   # 期望 ≥ 2
#   变成 0 就说明字段改名了，policy.jq 那块已静默失效。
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
  # 同 checksums.txt：拉不到就复用本地缓存（网络问题时不让 --write 完全不可用）。
  # config.example.json 只用来核对「上游还有没有这些字段」，本地缓存是同一 VERSION
  # 的产物时等价。
  if ! curl -fsSL --max-time 30 "$BASE/config.example.json" -o work/upstream/config.example.json.new 2>/dev/null; then
    if [ -s work/upstream/config.example.json ]; then
      echo "  config.example.json 拉取失败，复用本地缓存" >&2
      rm -f work/upstream/config.example.json.new
    else
      echo "拉不到配置模板且本地无缓存" >&2
      rm -f work/upstream/config.example.json.new
      exit 1
    fi
  else
    mv work/upstream/config.example.json.new work/upstream/config.example.json
  fi
  # 拉不到时**复用本地缓存**（若版本匹配）。2026-12-10 实测：
  # raw.githubusercontent.com 通，但 release-assets.githubusercontent.com 被网络挡，
  # 而本地缓存的 checksums.txt 正是同一个 VERSION —— 硬失败会让 --write 在
  # 一个纯网络问题上完全不可用，而它的目的只是刷新哈希。
  # 版本不匹配才真失败（那是「缓存过期」，不能用）。
  if ! curl -fsSL --max-time 30 "$REL/checksums.txt" -o work/upstream/checksums.txt.new 2>/dev/null; then
    if [ -s work/upstream/checksums.txt ] && grep -q "$VERSION" work/upstream/checksums.txt; then
      echo "  checksums.txt 拉取失败，复用本地缓存（版本匹配 $VERSION）" >&2
      rm -f work/upstream/checksums.txt.new
    else
      echo "拉不到 checksums.txt 且本地无匹配缓存（release 不存在或网络不通）" >&2
      rm -f work/upstream/checksums.txt.new
      exit 1
    fi
  else
    mv work/upstream/checksums.txt.new work/upstream/checksums.txt
  fi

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
  # 先把「锁里原本记的二进制哈希」留一份。下面第 103-110 行会就地刷新 builtSha256，
  # 之后再读 .builtSha256 拿到的是**新值**，拿它判断「二进制有没有变」永远相等 ——
  # 我第一版就是这么写的，结果「二进制已重建」也被判成 stale（沙箱实测复现）。
  ORIG_BUILT="$(printf '%s' "$PRESERVED_SB" | jq -r '.builtSha256 // ""')"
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
  # ── 2026-12-05 修：--write 会写出**自相矛盾的锁**（已实测复现）
  #
  # 原逻辑：patchScriptSha256 每次都刷成当前脚本哈希、patches 也重建，
  # 但 builtSha256 只在「二进制哈希变了」时才更新。于是「改了 build-patched.sh
  # 却没重建二进制」这个最常见的工作状态会被写成：
  #
  #   patchScriptSha256 = 新脚本      ← 说"补丁来自这个脚本"
  #   patches           = 126 条      ← 说"含 126 条补丁"
  #   builtSha256       = 旧二进制    ← 实际只编了 124 条
  #
  # 锁本身不报错，守卫第 9 条也只比哈希、不看这个组合，所以**谎报不会被发现**。
  # 实测（2026-12-05）：磁盘二进制 strings 里找不到 `__costMeta` / `maxWhy`，
  # 证明它确实不含 T2a/T2b/S5d 这几条 —— 锁若写 126 条就是假话。
  #
  # 修法：显式记下「这个二进制是用哪个版本的脚本编的」，两者不一致就打 binaryStale，
  # 并在 stderr 大声提示。宁可让锁难看，也不让它说假话。
  # 修法：把「这个二进制由哪个版本的补丁脚本编出」记成**独立字段**
  # builtFromPatchScriptSha256，陈旧性只由它和当前脚本比。
  #
  # ⚠ 别用「patchScriptSha256 变了没有」来判断：--write 每次都把它刷成当前脚本，
  #   所以跑第二次时它已经等于当前脚本，"stale" 就会被擦掉 —— 而二进制其实还没重建。
  #   沙箱实测复现过这个二次擦除。判据只能是「磁盘二进制哈希变了没有」+ 持久字段。
  ORIG_BUILT_FROM="$(printf '%s' "$PRESERVED_SB" | jq -r '.builtFromPatchScriptSha256 // ""')"
  OLD_PATCH_SHA="$(printf '%s' "$PRESERVED_SB" | jq -r '.patchScriptSha256 // ""')"
  # 「二进制有没有变」必须拿**改之前**的哈希比（ORIG_BUILT），不能用 .builtSha256 ——
  # 那个字段在上面已经被刷成当前磁盘哈希了。
  BIN_CHANGED=1
  if [ -x app/tw2api ] && [ -n "$ORIG_BUILT" ]; then
    [ "$(sha app/tw2api)" = "$ORIG_BUILT" ] && BIN_CHANGED=0
  fi
  if [ "$BIN_CHANGED" = "1" ]; then
    # 二进制变了 = 刚重建过 → 由当前脚本编出。
    # ⚠ 显式用 $CURP：`.patchScriptSha256` 在下面才被刷成 $CURP，此时还是旧值。
    BUILT_FROM="$CURP"
  elif [ -n "$ORIG_BUILT_FROM" ]; then
    # 二进制没变 → 沿用**上一次记下的来源**，不要用当前脚本覆盖。
    BUILT_FROM="$ORIG_BUILT_FROM"
  else
    # 老锁没有这个字段：二进制没变，编出它的只可能是锁里记的那个脚本。
    BUILT_FROM="${OLD_PATCH_SHA:-$CURP}"
  fi
  PRESERVED_SB="$(printf '%s' "$PRESERVED_SB" | jq -c --arg s "$BUILT_FROM" \
    '.builtFromPatchScriptSha256 = $s')"
  if [ "$BUILT_FROM" != "$CURP" ]; then
    PRESERVED_SB="$(printf '%s' "$PRESERVED_SB" | jq -c '.binaryStale = true')"
    printf '\033[1;33m[!]\033[0m 补丁脚本已改，但 app/tw2api 没有重建 —— 锁会标记 binaryStale=true。\n' >&2
    printf '    patches 清单描述的是**当前脚本**，不是磁盘上这个二进制。\n' >&2
    printf '    要让两者一致：bash scripts/build-patched.sh（会重启网关，先确认可以中断）。\n' >&2
  else
    PRESERVED_SB="$(printf '%s' "$PRESERVED_SB" | jq -c 'del(.binaryStale)')"
  fi
  PRESERVED_SB="$(printf '%s' "$PRESERVED_SB" | jq -c --arg s "$CURP" '.patchScriptSha256 = $s')"
  # 从 build-patched.sh 提取每条 sub() 的标签（最后一个参数），重建 patches 列表。
  # 标签形如 `sub("internal/panel/app.js", '''...''', '''...''', "R28a sCheckin 判空")`
  # 用 python 提取比 grep 稳（锚点里可能含引号和换行）。
  #
  # ⚠ 2026-12-05 修：原正则 `sub\("([^"]+)",(.*?),\s*"([^"]+)"\s*\)` 非贪婪，
  # 会被**补丁正文里**的 `, "xxx")` 骗到。实测 T2a 的正文有
  #   strings.HasSuffix(lowReq, "__max") {
  # 于是标签被提取成 `__max`，锁里就少了一条真标签、多了一条假标签。
  # 加 `[ \t]*$`（要求标签在行尾）后恢复正常 —— 本文件里每条 sub() 的标签都独占行尾。
  PATCHES_JSON="$(python3 - scripts/build-patched.sh <<'PYEOF'
import io, json, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
# 标签必须落在行尾，避免被补丁正文里的 `, "…")` 抢占（见上面的注释）。
pat = re.compile(r'sub\(\s*"([^"]+)"\s*,(.*?),\s*"([^"]+)"\s*\)[ \t]*$', re.S | re.M)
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
