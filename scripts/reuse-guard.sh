#!/usr/bin/env bash
# 复用守卫：把"不重造上游"从口号变成可执行检查。
#
# 这个脚本的每条规则都对应一次真实的偷懒方式：
#   - 抄一份配置模板          → 规则 1
#   - 自己实现协议调用         → 规则 2
#   - 自己写 compose 暴露公网   → 规则 3
#   - 自己解析上游日志/用量     → 规则 4
#   - 用 latest 假装钉扎       → 规则 5
#   - 把凭证/副本塞进仓库      → 规则 6
#
# 退出码：0 合规 / 1 有违规
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

FAIL=0
ok()  { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
hdr() { printf '\n\033[1m%s\033[0m\n' "$*"; }

hdr "1. 不允许提交上游配置副本"
# 运行时配置由 scripts/install.sh 现场从上游生成；tests/fixtures 是测试夹具，豁免
copies="$(git ls-files 2>/dev/null | grep -E '^config/.*\.json$' || true)"
if [ -n "$copies" ]; then
  bad "config/ 下出现 JSON 副本（应只由 install.sh 生成，且 gitignored）："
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
# 协议端点只应出现在上游镜像里；我们的脚本一旦出现这些字符串，说明在绕过 SDK 自己调上游
PATTERN='passport/web|ExchangeToken|authorization\?client_id|cloudide/api/v3|trae-api-cn|api\.trae\.cn'
# 排除守卫自身：模式串就写在本文件里，不排除会永久自匹配
hits="$(git grep -nE "$PATTERN" -- scripts config 2>/dev/null | grep -v '^scripts/reuse-guard\.sh:' || true)"
if [ -n "$hits" ]; then
  bad "脚本/配置里出现 Trae 协议端点："
  printf '%s\n' "$hits" | sed 's/^/      /'
else
  ok "脚本不含协议端点（协议由上游实现）"
fi

hdr "3. compose 不得 build、不得暴露公网"
if grep -qE '^[[:space:]]*build:' docker-compose.yml 2>/dev/null; then
  bad "docker-compose.yml 里有 build:（应直接用上游 GHCR 镜像）"
else
  ok "用上游镜像，不在本地构建"
fi
if grep -qE '(0\.0\.0\.0|\*):7864' docker-compose.yml 2>/dev/null; then
  bad "端口暴露到公网（必须绑 127.0.0.1）"
else
  ok "端口只绑回环"
fi
grep -q '127\.0\.0\.1:7864:7864' docker-compose.yml 2>/dev/null \
  && ok "端口映射正确" || bad "没找到 127.0.0.1:7864:7864"

hdr "4. 不自己解析上游的日志/用量/账号状态"
if grep -qE "grep -[a-zA-Z]* .*(429|403|BLOCKED)" scripts/healthcheck.sh 2>/dev/null; then
  bad "healthcheck.sh 还在解析日志风控码——这类观测归上游面板"
else
  ok "healthcheck 不解析上游日志"
fi
if grep -qE "jq .*(credit|balance|quota|usage)" scripts/healthcheck.sh 2>/dev/null; then
  bad "healthcheck.sh 在解析积分/用量——归上游面板"
else
  ok "healthcheck 不解析积分/用量"
fi

hdr "5. 上游版本必须钉扎"
if grep -qE '^TW2API_TAG=latest' .env.example 2>/dev/null; then
  bad ".env.example 仍是 latest"
elif grep -qE '^TW2API_TAG=v?[0-9]' .env.example 2>/dev/null; then
  ok "版本已钉扎：$(grep -E '^TW2API_TAG=' .env.example | cut -d= -f2)"
else
  bad ".env.example 缺少钉扎的 TW2API_TAG"
fi
if [ -f .env ] && grep -qE '^TW2API_TAG=latest' .env 2>/dev/null; then
  bad "运行时 .env 仍是 latest（部署后必须钉扎）"
fi

hdr "6. 凭证与运行态不得入库"
if tracked="$(git ls-files 2>/dev/null | grep -E '^(auths|data|backups)/' || true)"; [ -n "$tracked" ]; then
  bad "凭证/运行态被 git 跟踪："
  printf '%s\n' "$tracked" | sed 's/^/      /'
else
  ok "auths/ data/ backups/ 未被跟踪"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m复用纪律通过\033[0m\n'
else
  printf '\033[1;31m复用纪律不通过\033[0m —— 修掉上面标 ✗ 的项，不要绕过\n'
fi
exit "$FAIL"
