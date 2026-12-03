#!/usr/bin/env bash
# 策略不变量校验。改完 config.json 或增减账号后跑一遍；也可以挂到 cron/CI。
# 这里的数字是策略，不是默认值 —— 改之前先改 docs/04-risk.md 的论证。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }

# macOS 的 stat 没有 -c（GNU 扩展），权限位要用 -f '%Lp'。不兼容就会把 600/700 误报成"未知"。
perm() {
  if stat -c '%a' "$1" >/dev/null 2>&1; then stat -c '%a' "$1"
  else stat -f '%Lp' "$1"
  fi
}

command -v jq >/dev/null 2>&1 || { echo "需要 jq：apt install jq" >&2; exit 1; }
[ -f config/config.json ] || { echo "缺少 config/config.json（先跑 scripts/install.sh）" >&2; exit 1; }

echo "策略校验"

# 1. 签到必须关
# 注意：不能用 `.x // "null"` —— jq 的 // 把 false 也当空值，会把"已关闭"误判成 null
ci="$(jq -r '.schedule.checkin_enabled | if . == null then "missing" else tostring end' config/config.json)"
if [ "$ci" = "false" ]; then ok "签到关闭"; else bad "checkin_enabled=$ci，必须为 false（依据 issue #190：BLOCKED 集中在签到链路）"; fi

# 2. 并发与熔断
mif="$(jq -r '.pool.max_in_flight // 0' config/config.json)"
if [ "$mif" -ge 1 ] && [ "$mif" -le 2 ]; then ok "max_in_flight=$mif"; else bad "max_in_flight=$mif，策略要求 1~2（降低行为密度）"; fi

bt="$(jq -r '.pool.breaker_threshold // 0' config/config.json)"
if [ "$bt" -ge 1 ] && [ "$bt" -le 2 ]; then ok "breaker_threshold=$bt"; else bad "breaker_threshold=$bt，策略要求 1~2（早停，别让整池一起撞）"; fi

bcm="$(jq -r '.pool.breaker_cooldown_max // ""' config/config.json)"
[ -n "$bcm" ] && ok "breaker_cooldown_max=$bcm" || warn "breaker_cooldown_max 未设置"

# 3. 监听地址必须只绑回环（上游默认 ":7864" = 全网卡）
listen="$(jq -r '.listen // ""' config/config.json)"
case "$listen" in
  127.0.0.1:*) ok "listen=$listen（仅回环）" ;;
  "")          bad "config 里没有 listen 字段" ;;
  *)           bad "listen=$listen —— 必须 127.0.0.1:<端口>（上游默认 :7864 会暴露到公网）" ;;
esac

# 4. api_key
api="$(jq -r '.api_key // ""' config/config.json)"
if [ -z "$api" ]; then bad "api_key 为空 = 无鉴权"
elif [ "${#api}" -lt 32 ]; then bad "api_key 太短（${#api}），至少 32 字符"
elif [ "$api" = "__API_KEY__" ]; then bad "api_key 还是模板占位符"
else ok "api_key 已设置（${#api} 字符）"; fi

# 5. 号池规模
n=0
[ -d auths ] && n="$(find auths -maxdepth 1 -type f -name '*.json' | wc -l | tr -d ' ')"
# 上限可配：默认 12（小池策略）；库存多时按需放开
MAX="${TRAE_POOL_MAX:-12}"
SOFT="${TRAE_POOL_SOFT:-10}"
if [ "$n" -le "$SOFT" ]; then ok "号数 $n / $SOFT"
elif [ "$n" -le "$MAX" ]; then warn "号数 $n 超过建议上限 $SOFT（硬上限 $MAX）"
else bad "号数 $n 超过硬上限 $MAX（要更多号：TRAE_POOL_MAX=... 并同步改 docs/04-risk.md）"; fi

# 6. 隐私模式必须开启（租户级设置，逐号校验记录）
if [ -d auths ] && [ "$(find auths -maxdepth 1 -name "*.json" | wc -l)" -gt 0 ]; then
  badP=0; unknownP=0
  for f in auths/*.json; do
    v="$(jq -r '.account.privacyMode // "missing"' "$f" 2>/dev/null)"
    case "$v" in
      true) ;;
      false) badP=$((badP+1)) ;;
      *) unknownP=$((unknownP+1)) ;;
    esac
  done
  [ "$badP" -eq 0 ] && ok "没有关闭隐私模式的号" || bad "有 $badP 个号隐私模式为 false（按项目要求必须开）"
  [ "$unknownP" -gt 0 ] && warn "$unknownP 个号的 auth 文件没记录隐私模式（老文件），重登一次即可补上" || true
else
  warn "池子为空，跳过隐私模式检查"
fi

# 7. 权限
if [ -d auths ]; then
  p="$(perm auths 2>/dev/null || echo '')"
  [ "$p" = "700" ] && ok "auths/ 权限 700" || warn "auths/ 权限是 ${p:-未知}，建议 700"
fi
if [ -f config/config.json ]; then
  p="$(perm config/config.json 2>/dev/null || echo '')"
  [ "$p" = "600" ] && ok "config.json 权限 600" || warn "config.json 权限是 ${p:-未知}，建议 600（里面有 api_key）"
fi

# 8. 凭证没进 git
# 注意：不能用 `git ls-files --error-unmatch a b c` 判——只要有一个路径未被跟踪就整体非零，
# 而"未被跟踪"恰恰是正确状态，这个写法会永远返回"通过"（假阴性）。
if git rev-parse --git-dir >/dev/null 2>&1; then
  tracked="$(git ls-files -- auths config/config.json data 2>/dev/null)"
  if [ -n "$tracked" ]; then
    bad "凭证目录被 git 跟踪了：$(printf '%s' "$tracked" | tr '\n' ' ')"
  else
    ok "凭证未进 git"
  fi
fi

echo
[ "$FAIL" -eq 0 ] && printf '\033[1;32m策略通过\033[0m\n' || printf '\033[1;31m策略不通过\033[0m\n'
exit "$FAIL"
