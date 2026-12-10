#!/usr/bin/env bash
# 从 src/ 构建网关二进制。
#
# ## 为什么不再「clone 上游 + 打补丁」
#
# 2026-12-10 用户原话：
#   「脑子进水了？代码在电脑本地，用过就是自己的项目了？他更新跟我们有什么关系」
#
# 对。之前的设计是：每次构建都从 GitHub clone 上游 tag、应用 178 处文本替换补丁、
# 再编译。理由是「不 fork 上游，保持可重现」。
#
# 但这个理由在补丁数超过 100 之后彻底失效：
#   - 178 处补丁里 82 处打在同一个 app.js 上，锚点互相干扰
#     （实测：改 R56 打乱 R15 锚点；R56 的 money 变量和 R16 重名导致整个面板崩）
#   - 上游更新我们**根本不需要跟**——这是自己的项目，不是上游的分支
#   - 每次构建都 clone 一遍，网络抖动就构建不了（2026-12-10 实测 upstream-sync 因此失败）
#
# 所以：**src/ 就是我们的源码**，直接改、直接编译。上游只在那一次（2026-12-04）用过。
#
# ## 用法
#
#   bash scripts/build.sh              # 构建 linux 版 → app/tw2api.new
#   bash scripts/build.sh --windows    # 构建 windows 版 → app/tw2api.exe.new
#   bash scripts/build.sh --check      # 只编译检查，不产出
#
# ## 和旧 build-patched.sh 的关系
#
# build-patched.sh 保留（它是把上游源码 + 178 补丁还原成 src/ 的**历史记录**，
# 万一要重新生成 src/ 时用得上），但**日常构建不再用它**。
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }

SRC="src"
[ -d "$SRC/cmd/server" ] || die "找不到 $SRC/cmd/server —— src/ 应该是完整源码"

# Go 工具链（WSL 里 HOME 可能被解析成 Windows 路径，不要用 $HOME）
GO_BIN=""
for c in "$(command -v go 2>/dev/null || true)" /home/*/golang/bin/go /home/*/go-toolchain/go/bin/go /usr/local/go/bin/go; do
  [ -x "$c" ] && { GO_BIN="$c"; break; }
done
[ -n "$GO_BIN" ] || die "找不到 go"
say "Go: $("$GO_BIN" version | awk '{print $3}')"

MODE="${1:-linux}"
mkdir -p app

# 编译前的完整性检查：几个关键补丁点还在（防止有人误删源码里的关键逻辑）
say "检查关键逻辑在位"
check_src() {
  local file="$1" pattern="$2" what="$3"
  grep -q "$pattern" "$SRC/$file" || die "缺少「$what」（$SRC/$file 里找不到 $pattern）"
  printf '  ✓ %s\n' "$what"
}
check_src "internal/usage/usage.go" "PTErr" "失败请求单独记账（R3x）"
check_src "internal/usage/pricing.go" "EstimateYuan" "元计价（R38）"
check_src "internal/panel/panel.go" "quota_yuan" "面板额度字段"
check_src "internal/panel/app.js" "credits_yuan" "面板元显示"
check_src "internal/upstream/continue.go" "soloCutCaps" "截断续写"
check_src "internal/server/handler.go" "maxBodyBytes" "请求体上限"

case "$MODE" in
  --check)
    say "编译检查（不产出）"
    ( cd "$SRC" && GOTOOLCHAIN=local "$GO_BIN" build ./... ) || die "编译失败"
    say "通过"
    exit 0
    ;;
  --windows)
    say "编译 Windows 版"
    ( cd "$SRC" && GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=windows GOARCH=amd64 \
        "$GO_BIN" build -trimpath -ldflags="-s -w" -o "$OLDPWD/app/tw2api.exe.new" ./cmd/server ) \
      || die "编译失败"
    if command -v file >/dev/null 2>&1; then
      file app/tw2api.exe.new | grep -q "PE32+" && say "PE32+ 可执行 ✓" || die "不是 Windows PE"
    fi
    say "产物: $(ls -lh app/tw2api.exe.new | awk '{print $5}')"
    say "部署: 停网关 → mv app/tw2api.exe.new app/tw2api.exe → 起网关"
    ;;
  linux|"")
    say "编译 Linux 版"
    ( cd "$SRC" && GOTOOLCHAIN=local "$GO_BIN" build -trimpath -ldflags="-s -w" \
        -o "$OLDPWD/app/tw2api.new" ./cmd/server ) || die "编译失败"
    say "产物: $(ls -lh app/tw2api.new | awk '{print $5}')"
    ;;
  *)
    die "用法：$0 [--windows|--check]"
    ;;
esac
