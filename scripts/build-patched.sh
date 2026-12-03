#!/usr/bin/env bash
# 从源码构建带「失败请求不计费」补丁的上游二进制
#
# 为什么要打补丁：上游把失败请求的 token 也算进台账，导致金额偏高
# （实测 11125 号 +24.6%）。官方计费只算成功请求，所以必须改。
#
# 补丁位置：internal/usage/usage.go
#   1. bucket 结构体加 PTErr / CTErr 字段
#   2. Recorder.Add 里 token 累加包进 if ok 分支
#   3. 缓存命中只在成功时累加
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

UPSTREAM_REPO="misakano7545/traework2api-panel"
VERSION="$(grep -E '^TW2API_VERSION=' .env 2>/dev/null | head -1 | cut -d= -f2 | tr -d '"'\''' | tr -d ' ' || true)"
[ -n "$VERSION" ] || VERSION="v2026.11.25.1753"
[ "$VERSION" = "latest" ] && die "TW2API_VERSION 不能是 latest"

# Go 工具链探测（WSL 里 HOME 可能被解析成 Windows 路径，不要用 $HOME）
GO_BIN=""
for c in "$(command -v go 2>/dev/null || true)" /home/*/golang/bin/go /home/*/go-toolchain/go/bin/go /usr/local/go/bin/go; do
  [ -x "$c" ] && { GO_BIN="$c"; break; }
done
[ -n "$GO_BIN" ] || die "找不到 go。装法：wget https://go.dev/dl/go1.23.4.linux-amd64.tar.gz && tar -C \$HOME -xzf go.tgz"
say "Go: $("$GO_BIN" version)"

TMP="$(mktemp -d)"
# Go module cache 里的文件是只读的，直接 rm -rf 会 Permission denied。
# 先 chmod 再删；删不掉也不影响构建结果（/tmp 会被系统回收）。
cleanup() {
  chmod -R u+w "$TMP" 2>/dev/null || true
  rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

say "克隆上游源码（tag $VERSION）"
git clone --depth 1 --branch "$VERSION" \
  "https://github.com/${UPSTREAM_REPO}.git" "$TMP/src" 2>/dev/null \
  || die "clone 失败：tag $VERSION 不存在或网络不通"
say "commit: $(git -C "$TMP/src" rev-parse --short HEAD)"

say "应用补丁：失败请求不计费"
python3 - "$TMP/src/internal/usage/usage.go" <<'PY'
import io, sys

P = sys.argv[1]
s = io.open(P, encoding="utf-8").read()

# 1) bucket 加 PTErr/CTErr
old1 = '''	CH  int64 `json:"ch,omitempty"`
	CHN int64 `json:"chn,omitempty"`'''
new1 = '''	CH  int64 `json:"ch,omitempty"`
	CHN int64 `json:"chn,omitempty"`
	// PTErr/CTErr：失败请求消耗的 token（上游错误响应里偶尔也回 usage）。
	// 官方计费只算成功请求，混进来会让金额偏高（实测 11125 号 +24.6%）。
	PTErr int64 `json:"pe,omitempty"`
	CTErr int64 `json:"ce,omitempty"`'''
assert old1 in s, "bucket 锚点未匹配"
s = s.replace(old1, new1)

# 2) token 累加只在成功时
old2 = '''	if d.HasPromptTokens {
		b.PT += d.PromptTokens
	}
	if d.HasCompletion {
		b.CT += d.CompletionTokens
	}
	if d.HasTotal {
		b.TT += d.TotalTokens
	} else if d.HasPromptTokens || d.HasCompletion {
		// 上游没给 total：用 pt+ct 兜底，保证总量口径连续。
		b.TT += d.PromptTokens + d.CompletionTokens
	}'''
new2 = '''	// token 只统计成功请求。官方计费口径不含失败请求。
	if ok {
		if d.HasPromptTokens {
			b.PT += d.PromptTokens
		}
		if d.HasCompletion {
			b.CT += d.CompletionTokens
		}
		if d.HasTotal {
			b.TT += d.TotalTokens
		} else if d.HasPromptTokens || d.HasCompletion {
			b.TT += d.PromptTokens + d.CompletionTokens
		}
	} else {
		if d.HasPromptTokens {
			b.PTErr += d.PromptTokens
		}
		if d.HasCompletion {
			b.CTErr += d.CompletionTokens
		}
	}'''
assert old2 in s, "token 累加锚点未匹配"
s = s.replace(old2, new2)

# 3) 缓存命中只在成功时
old3 = '''	if d.HasCacheHit {
		b.CH += d.CacheHitTokens
		b.CHN++
	}'''
new3 = '''	if d.HasCacheHit && ok {
		b.CH += d.CacheHitTokens
		b.CHN++
	}'''
assert old3 in s, "缓存锚点未匹配"
s = s.replace(old3, new3)

io.open(P, "w", encoding="utf-8", newline="\n").write(s)
print("  补丁应用成功")
PY

say "编译"
mkdir -p app
( cd "$TMP/src" && GOTOOLCHAIN=local GOPATH="$TMP/gopath" "$GO_BIN" build -trimpath -ldflags="-s -w" -o "$OLDPWD/app/tw2api.new" ./cmd/server )
say "产物: $(ls -lh app/tw2api.new | awk '{print $5}')"

say "校验：补丁确实编进去了"
grep -q "PTErr" "$TMP/src/internal/usage/usage.go" && say "源码含 PTErr ✓"
./app/tw2api.new -h >/dev/null 2>&1 && say "二进制可执行 ✓"

say "替换（旧版备份为 app/tw2api.bak-<时间戳>）"
pkill -x tw2api 2>/dev/null || true
sleep 2
[ -f app/tw2api ] && cp app/tw2api "app/tw2api.bak-$(date +%Y%m%d-%H%M%S)"
mv app/tw2api.new app/tw2api
chmod +x app/tw2api

say "重启"
bash scripts/start-all.sh

say "完成。对账方法见 docs/12-billing.md"
