#!/usr/bin/env bash
# 复用守卫：把"不重造上游"做成可执行、可审计、不可静默绕过的检查。
#
# 十条规则，每条对应一种真实偷懒方式：
#   1 配置副本        → 抄一份 schema
#   2 协议端点        → 自己实现了协议调用
#   3 compose 公网    → 面板暴露或本地 build
#   4 自解析观测      → 重写上游面板的日志/用量
#   5 latest          → 假钉扎
#   6 凭证入库        → auths/data 进 git
#   7 实现语言        → 仓库里出现 .py/.go/.ts/.rs，等于开始自研
#   8 外呼白名单      → 脚本偷偷连别的服务
#   9 镜像 digest     → tag 可被重指，部署后必须钉 digest
#  10 守卫自校验      → 改守卫/策略必须显式重建 upstream.lock
#
# 退出码：0 合规 / 1 违规
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

FAIL=0
ok()  { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn(){ printf '  \033[1;33m!\033[0m %s\n' "$*"; }
hdr() { printf '\n\033[1m%s\033[0m\n' "$*"; }

SELF="scripts/reuse-guard.sh"

hdr "1. 不允许提交上游配置副本"
copies="$(git ls-files 2>/dev/null | grep -E '^config/.*\.json$' || true)"
if [ -n "$copies" ]; then
  bad "config/ 下出现 JSON 副本（运行时配置只能由 install.sh 生成）"
  printf '%s\n' "$copies" | sed 's/^/      /'
else
  ok "config/ 下没有 schema 副本"
fi
if git ls-files 2>/dev/null | grep -qE '\.template$'; then
  bad "仓库里还有 .template 配置副本"
else
  ok "没有 .template 配置副本"
fi

hdr "2. 不允许自研 Trae 协议层"
PATTERN='passport/web|ExchangeToken|authorization\?client_id|cloudide/api/v3|trae-api-cn|api\.trae\.cn'
hits="$(git grep -nE "$PATTERN" -- scripts config 2>/dev/null | grep -v "^${SELF}:" || true)"
if [ -n "$hits" ]; then
  bad "脚本/配置里出现 Trae 协议端点："
  printf '%s\n' "$hits" | sed 's/^/      /'
else
  ok "脚本不含协议端点"
fi

hdr "3. 部署单元必须是 systemd，且不引入第二套编排"
UNIT="deploy/trae-pool-gateway.service"
if [ -f "$UNIT" ]; then
  grep -qE '^ExecStart=.*app/tw2api.*-config' "$UNIT" && ok "ExecStart 指向上游二进制" || bad "ExecStart 没指向 app/tw2api"
  grep -qE '^Restart=always' "$UNIT" && ok "自动重启" || bad "缺 Restart=always"
  grep -qE '^ProtectSystem=strict' "$UNIT" && ok "文件系统保护" || warn "建议加 ProtectSystem=strict"
  grep -qE '0\.0\.0\.0' "$UNIT" && bad "unit 里有 0.0.0.0" || ok "unit 不含公网绑定"
else
  bad "缺少 $UNIT"
fi
if [ -f docker-compose.yml ]; then
  bad "出现 docker-compose.yml —— 已验证可用路径是二进制+systemd，不要维护两套部署"
else
  ok "没有第二套容器编排"
fi

hdr "4. 不自己解析上游的日志/用量/账号状态"
if grep -qE "grep -[a-zA-Z]* .*(429|403|BLOCKED)" scripts/healthcheck.sh 2>/dev/null; then
  bad "healthcheck.sh 还在解析日志风控码"
else
  ok "healthcheck 不解析上游日志"
fi
if grep -qE "jq .*(credit|balance|quota|usage)" scripts/healthcheck.sh 2>/dev/null; then
  bad "healthcheck.sh 在解析积分/用量"
else
  ok "healthcheck 不解析积分/用量"
fi

hdr "5. 上游版本必须钉扎"
if grep -qE '^TW2API_VERSION=latest' .env.example 2>/dev/null; then
  bad ".env.example 仍是 latest"
elif grep -qE '^TW2API_VERSION=' .env.example 2>/dev/null; then
  V="$(grep -E '^TW2API_VERSION=' .env.example | cut -d= -f2)"
  ok "版本已钉扎：$V"
  if [ -f upstream.lock ]; then
    # 守卫只用 coreutils：不依赖 jq（Windows Git Bash 上通常没有 jq）
    locktag="$(sed -n 's/.*"tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
    [ "$locktag" = "$V" ] && ok "与锁里的版本一致" || bad "版本与 upstream.lock 不一致（锁=$locktag 仓库=$V）"
  fi
else
  bad ".env.example 缺少 TW2API_VERSION"
fi

hdr "6. 凭证与运行态不得入库"
if tracked="$(git ls-files 2>/dev/null | grep -E '^(auths|data|backups|app)/' || true)"; [ -n "$tracked" ]; then
  bad "凭证/运行态被 git 跟踪："
  printf '%s\n' "$tracked" | sed 's/^/      /'
else
  ok "auths/ data/ backups/ 未被跟踪"
fi

hdr "7. 仓库内不得出现实现语言（只允许胶水层）"
ALLOWED_RE='\.(sh|py|jq|ya?ml|md|json|lock|example|service)$|(^|/)\.gitignore$|(^|/)\.gitattributes$|^scripts/hooks/[^/]+$'
violations="$(git ls-files 2>/dev/null | grep -vE "$ALLOWED_RE" || true)"
if [ -n "$violations" ]; then
  bad "出现非胶水文件（等于开始自研实现）："
  printf '%s\n' "$violations" | sed 's/^/      /'
else
  ok "只有 shell / jq / yaml / md / json"
fi

hdr "8. 外呼地址必须命中白名单"
# go.dev：下载 Go 工具链（scripts/build-patched.sh 从源码构建用）。
# 论证见 docs/04-risk.md「为什么允许 go.dev」：上游二进制默认把失败请求的 token
# 也算进台账（金额偏高 +24.6%），必须在源码层修，而修就要 Go 工具链。
ALLOWED_HOSTS='^(raw\.githubusercontent\.com|github\.com|api\.github\.com|ghcr\.io|tailscale\.com|get\.docker\.com|127\.0\.0\.1|localhost|console\.enterprise\.trae\.cn|www\.apple\.com|go\.dev)$'
urls="$(git grep -hoE 'https?://[A-Za-z0-9._:-]+' -- scripts config 2>/dev/null \
        | grep -v "^${SELF}" | sed -E 's#^https?://##' | cut -d: -f1 | cut -d/ -f1 | sort -u || true)"
offenders="$(printf '%s\n' "$urls" | grep -vE "$ALLOWED_HOSTS" | grep -v '^$' || true)"
if [ -n "$offenders" ]; then
  bad "脚本里出现白名单外的外呼地址："
  printf '%s\n' "$offenders" | sed 's/^/      /'
else
  ok "外呼只有上游/镜像/组网/安装源"
fi

hdr "9. 二进制哈希必须钉在锁里，且安装结果与锁一致"
# 只用 coreutils：sed 提取，不依赖 jq
lock_hash() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" upstream.lock | head -1; }
if [ ! -f upstream.lock ]; then
  bad "缺少 upstream.lock"
else
  miss=""
  for k in linux-amd64 linux-arm64; do
    [ -n "$(lock_hash "$k")" ] || miss="$miss $k"
  done
  [ -z "$miss" ] && ok "锁里有 amd64/arm64 二进制哈希" || bad "锁里缺哈希：$miss"

  # install.sh 把"实际校验通过的哈希"写进 data/installed.json（gitignored）
  if [ -f data/installed.json ] && [ -x app/tw2api ]; then
    case "$(uname -m)" in
      x86_64|amd64) K=linux-amd64 ;;
      aarch64|arm64) K=linux-arm64 ;;
      *) K="" ;;
    esac
    if [ -n "$K" ]; then
      want="$(lock_hash "$K")"
      got="$(sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' data/installed.json | head -1)"
      [ "$want" = "$got" ] && ok "已安装二进制与锁一致" || bad "已安装二进制哈希与锁不一致（重装）"
    fi
  else
    warn "尚未安装 app/tw2api，跳过安装态校验"
  fi
fi

hdr "10. 守卫与策略未被静默改动"
if [ ! -f upstream.lock ]; then
  bad "缺少 upstream.lock（跑 scripts/upstream-sync.sh --write 生成）"
elif ! command -v sha256sum >/dev/null 2>&1; then
  warn "没有 sha256sum，跳过自校验"
else
  want_guard="$(sed -n 's/.*"guardSha256":[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
  want_policy="$(sed -n 's/.*"policySha256":[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
  got_guard="$(sha256sum "$SELF" | cut -d' ' -f1)"
  got_policy="$(sha256sum config/policy.jq | cut -d' ' -f1)"
  if [ -n "$want_guard" ] && [ "$want_guard" = "$got_guard" ]; then
    ok "守卫未被改动"
  else
    bad "守卫文件与 upstream.lock 不一致 —— 改守卫必须跑 scripts/upstream-sync.sh --write 并说明理由"
  fi
  if [ -n "$want_policy" ] && [ "$want_policy" = "$got_policy" ]; then
    ok "策略补丁未被改动"
  else
    bad "config/policy.jq 与 upstream.lock 不一致 —— 改策略必须重建锁"
  fi
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m复用纪律通过\033[0m\n'
else
  printf '\033[1;31m复用纪律不通过\033[0m —— 修掉 ✗，不要绕过\n'
fi
exit "$FAIL"
