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

hdr "3. compose 不得 build、不得暴露公网"
if grep -qE '^[[:space:]]*build:' docker-compose.yml 2>/dev/null; then
  bad "compose 里有 build:（应直接用上游 GHCR 镜像）"
else
  ok "用上游镜像，不在本地构建"
fi
if grep -qE '(0\.0\.0\.0|\*):7864' docker-compose.yml 2>/dev/null; then
  bad "端口暴露到公网"
else
  ok "端口只绑回环"
fi
grep -q '127\.0\.0\.1:7864:7864' docker-compose.yml 2>/dev/null \
  && ok "端口映射正确" || bad "没找到 127.0.0.1:7864:7864"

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
if grep -qE '^TW2API_IMAGE=.*:latest$' .env.example 2>/dev/null; then
  bad ".env.example 仍是 latest"
elif grep -qE '^TW2API_IMAGE=' .env.example 2>/dev/null; then
  ok "版本已钉扎：$(grep -E '^TW2API_IMAGE=' .env.example | cut -d= -f2-)"
else
  bad ".env.example 缺少 TW2API_IMAGE"
fi

hdr "6. 凭证与运行态不得入库"
if tracked="$(git ls-files 2>/dev/null | grep -E '^(auths|data|backups)/' || true)"; [ -n "$tracked" ]; then
  bad "凭证/运行态被 git 跟踪："
  printf '%s\n' "$tracked" | sed 's/^/      /'
else
  ok "auths/ data/ backups/ 未被跟踪"
fi

hdr "7. 仓库内不得出现实现语言（只允许胶水层）"
ALLOWED_RE='\.(sh|jq|ya?ml|md|json|lock|example)$|(^|/)\.gitignore$|(^|/)\.gitattributes$|^scripts/hooks/[^/]+$'
violations="$(git ls-files 2>/dev/null | grep -vE "$ALLOWED_RE" || true)"
if [ -n "$violations" ]; then
  bad "出现非胶水文件（等于开始自研实现）："
  printf '%s\n' "$violations" | sed 's/^/      /'
else
  ok "只有 shell / jq / yaml / md / json"
fi

hdr "8. 外呼地址必须命中白名单"
ALLOWED_HOSTS='^(raw\.githubusercontent\.com|github\.com|api\.github\.com|ghcr\.io|tailscale\.com|get\.docker\.com|127\.0\.0\.1|localhost)$'
urls="$(git grep -hoE 'https?://[A-Za-z0-9._:-]+' -- scripts config 2>/dev/null \
        | grep -v "^${SELF}" | sed -E 's#^https?://##' | cut -d: -f1 | cut -d/ -f1 | sort -u || true)"
offenders="$(printf '%s\n' "$urls" | grep -vE "$ALLOWED_HOSTS" | grep -v '^$' || true)"
if [ -n "$offenders" ]; then
  bad "脚本里出现白名单外的外呼地址："
  printf '%s\n' "$offenders" | sed 's/^/      /'
else
  ok "外呼只有上游/镜像/组网/安装源"
fi

hdr "9. 部署后镜像必须钉 digest"
if [ -f .env ]; then
  IMG="$(grep -E '^TW2API_IMAGE=' .env | cut -d= -f2- || true)"
  case "$IMG" in
    *@sha256:*) ok "已钉 digest" ;;
    "")         bad ".env 里没有 TW2API_IMAGE" ;;
    *)          bad "镜像仍是 tag 形式（$IMG）——部署后必须改成 @sha256: 形式，tag 可被重指" ;;
  esac
else
  warn "没有 .env（未部署环境），跳过 digest 检查"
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
