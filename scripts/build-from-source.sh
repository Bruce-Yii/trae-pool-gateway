#!/usr/bin/env bash
# 从源码构建上游二进制（macOS / 上游未发预编译包的平台）。
#
# 为什么需要：上游 release 只发 linux-amd64 / linux-arm64 / windows-amd64，
# 没有 darwin。但上游是纯 Go（无 cgo、无平台特判文件），源码可直接编译——
# 2026-12-03 实测交叉编译 darwin/arm64 与 darwin/amd64 均成功。
#
# 纪律：不用「随便 clone 一个 main」，而是钉到 .env 里的 TW2API_VERSION，
# 并记录实际 commit SHA 到 data/installed.json，可事后核对。
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

UPSTREAM_REPO="misakano7545/traework2api-panel"
[ -f .env ] || { cp .env.example .env; say "已生成 .env"; }
VERSION="$(grep -E '^TW2API_VERSION=' .env | head -1 | cut -d= -f2 | tr -d '"'\''' | tr -d ' ')"
[ -n "$VERSION" ] || die ".env 里没有 TW2API_VERSION"
[ "$VERSION" = "latest" ] && die "TW2API_VERSION 不能是 latest（必须钉到 tag）"

command -v git >/dev/null 2>&1 || die "缺少 git"
command -v go  >/dev/null 2>&1 || die "缺少 go：macOS 装法见 docs/02c-deploy-mac.md（brew install go）"

GOVER="$(go version | awk '{print $3}')"
say "Go $GOVER  目标版本 $VERSION"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

say "拉取上游源码（tag $VERSION）"
git clone --depth 1 --branch "$VERSION" \
  "https://github.com/${UPSTREAM_REPO}.git" "$TMP/src" 2>/dev/null \
  || die "clone 失败：tag $VERSION 不存在或网络不通"

COMMIT="$(git -C "$TMP/src" rev-parse HEAD)"
say "commit: $COMMIT"

# 上游 go.mod 可能要求比本机更新的 Go：用工具链自动下载
say "编译中（首次会下载依赖与工具链，可能几分钟）"
(
  cd "$TMP/src"
  export CGO_ENABLED=0
  go build -trimpath -ldflags "-s -w" -o "$TMP/tw2api" ./cmd/server
) || die "编译失败（看上面报错；Go 版本过低时先 brew upgrade go）"

mkdir -p app data
install -m 755 "$TMP/tw2api" app/tw2api
[ -x app/tw2api ] || die "app/tw2api 不可执行"

# 上游 config.example.json 是配置 schema 的唯一真相（AGENTS.md 第 6 条：不复制 schema，
# 自己抄一份必然漂移）。Linux 路径由 release tar 包自带这个文件；源码构建路径没有 tar 包，
# 必须从源码树里搬一份出来，否则 install.sh 的 policy.jq 补丁没有输入
# —— 结果就是 `jq: error: Could not open file app/config.example.json` 加一个 0 字节的
# config/config.json，安装 100% 失败且没人知道为什么。
[ -f "$TMP/src/config.example.json" ] \
  || die "上游源码里没有 config.example.json（模板位置变了：先跑 scripts/upstream-sync.sh 核对，不要猜）"
install -m 644 "$TMP/src/config.example.json" app/config.example.json
say "已带出 config.example.json（$(wc -c < app/config.example.json | tr -d ' ') 字节，来自 $VERSION）"

BINSHA="$(shasum -a 256 app/tw2api 2>/dev/null | cut -d' ' -f1 || sha256sum app/tw2api | cut -d' ' -f1)"
jq -n --arg ver "$VERSION" --arg commit "$COMMIT" --arg sha "$BINSHA" \
      --arg os "$(uname -s | tr '[:upper:]' '[:lower:]')" --arg arch "$(uname -m)" \
      --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{source:"git", version:$ver, commit:$commit, sha256:$sha, os:$os, arch:$arch, builtAt:$at}' \
  > data/installed.json

say "已构建 app/tw2api"
jq -c . data/installed.json
