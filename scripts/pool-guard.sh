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

# 2b. 策略里其余字段：不校验 = 改了没人拦。
# 2026-12-04 审计实测：把 agent_host 改回消费端 + host_discovery=true + ttl=1s，
# pool-guard 仍 rc=0 —— 缓存能不能命中全看这几个字段，必须逐条盯。
check_eq() {  # $1=字段路径 $2=期望值 $3=说明
  local got
  got="$(jq -r "$1 | if . == null then \"__MISSING__\" else tostring end" config/config.json 2>/dev/null)"
  if [ "$got" = "$2" ]; then ok "$3 = $got"
  elif [ "$got" = "__MISSING__" ]; then bad "$3 缺失（期望 $2）—— 上游默认值不等于我们的策略"
  else bad "$3 = $got，策略要求 $2（$4）"
  fi
}

check_eq '.schedule.keepalive_enabled' 'false' 'keepalive_enabled' \
  '企业号 refreshToken 绑设备，保活必 401，累计 3 次 session_dead 就把号 disabled'
check_eq '.schedule.balance_refresh_enabled' 'true' 'balance_refresh_enabled' '关了就看不到余额变化'
check_eq '.upstream.agent_host' 'https://console.enterprise.trae.cn' 'agent_host' \
  '这是缓存能否命中的总开关，改回消费端 = 缓存全废、单价贵 8 倍'
check_eq '.upstream.host_discovery' 'false' 'host_discovery' '开了会自动改回消费端，把 agent_host 钉死白费'
check_eq '.session_sticky.ttl' '1h' 'session_sticky.ttl' \
  '太短会跳号导致前缀缓存失效；20m 对长对话偏短，1h 是实测折中'
check_eq '.pool.breaker_cooldown' '30m' 'pool.breaker_cooldown' '太短 = 坏号很快回池继续撞'
check_eq '.pool.degrade_threshold' '3' 'pool.degrade_threshold' '降权阈值'
check_eq '.cooldown.soft_rate' '60s' 'cooldown.soft_rate' '软冷却起始'
check_eq '.cooldown.soft_rate_max' '2h' 'cooldown.soft_rate_max' '软冷却上限'

# keepalive_hours / balance_refresh_minutes 是数组/数值，单独看存在性
kh="$(jq -r '.schedule.keepalive_hours | if . == null then "__MISSING__" else (tostring) end' config/config.json)"
[ "$kh" = "__MISSING__" ] && warn "keepalive_hours 缺失（keepalive 已关，不影响）" || ok "keepalive_hours=$kh"

brm="$(jq -r '.schedule.balance_refresh_minutes // 0' config/config.json)"
if [ "$brm" -ge 5 ] && [ "$brm" -le 30 ]; then ok "balance_refresh_minutes=$brm"
else bad "balance_refresh_minutes=$brm，策略要求 5~30（太密会打上游，太疏看不到变化）"; fi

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
# 上限可配：默认 40（2026-12-05 从 20 放宽，论证见 docs/04-risk.md
# 「2026-12-05 放宽：池子上限 20 → 40」：额度快用完必须加号，冻结库存 510/550 仍占 92.7%）；
# 库存多时按需放开
MAX="${TRAE_POOL_MAX:-100}"
SOFT="${TRAE_POOL_SOFT:-100}"
if [ "$n" -le "$SOFT" ]; then ok "号数 $n / $SOFT"
elif [ "$n" -le "$MAX" ]; then warn "号数 $n 超过建议上限 $SOFT（硬上限 $MAX）"
else bad "号数 $n 超过硬上限 $MAX（要更多号：TRAE_POOL_MAX=... 并同步改 docs/04-risk.md）"; fi

# 6. 隐私模式必须开启（租户级设置，逐号校验记录）
if [ -d auths ] && [ "$(find auths -maxdepth 1 -name "*.json" | wc -l)" -gt 0 ]; then
  badP=0; unknownP=0
  for f in auths/*.json; do
    # 不能用 `.account.privacyMode // "missing"` —— jq 的 // 把 false 当空值，
    # 于是 false 和 missing 都变成 "missing"，"关闭隐私模式"被降级成"没记录"的 warn。
    # 2026-12-04 审计实测：privacyMode=false 和删掉该字段都判绿。必须显式三态。
    v="$(jq -r '.account.privacyMode | if . == null then "missing" elif . == true then "true" elif . == false then "false" else "weird" end' "$f" 2>/dev/null)"
    case "$v" in
      true) ;;
      false) badP=$((badP+1)) ;;
      *) unknownP=$((unknownP+1)) ;;
    esac
  done
  # 三态都算问题：false = 明确关闭，missing/weird = 记录缺失（无法证明开着）
  [ "$badP" -eq 0 ] && ok "没有关闭隐私模式的号" || bad "有 $badP 个号隐私模式为 false（按项目要求必须开）"
  [ "$unknownP" -gt 0 ] && bad "$unknownP 个号的 auth 文件没记录 privacyMode —— 无法证明隐私模式开着，重登一次补上" || true
else
  warn "池子为空，跳过隐私模式检查"
fi

# 6b. 账号可读性：nickname / email 必须非空
#
# 2026-12-05 事故：导入 20 个号后只验证了「能调通」，后 10 个号的 nickname 是空串，
# 面板显示 440290048 而不是 11138 —— 用户拿着 TRAE 后台的邮箱根本找不到对应号。
# 「有 uid 就够了」是错的：uid 是机器标识，人对不上。
# 这条检查把「导入脚本静默写空」挡在提交前。
if [ -d auths ] && [ "$(find auths -maxdepth 1 -name "*.json" | wc -l)" -gt 0 ]; then
  noNick=""; noMail=""; noUid=""
  for f in auths/*.json; do
    n="$(jq -r '.account.nickname // "" | tostring | gsub("^\\s+|\\s+$"; "")' "$f" 2>/dev/null)"
    e="$(jq -r '.account.email // "" | tostring' "$f" 2>/dev/null)"
    u="$(jq -r '.account.uid // "" | tostring' "$f" 2>/dev/null)"
    [ -z "$n" ] && noNick="$noNick $(basename "$f")"
    [ -z "$e" ] && noMail="$noMail $(basename "$f")"
    [ -z "$u" ] && noUid="$noUid $(basename "$f")"
  done
  [ -z "$noNick" ] && ok "所有号都有 nickname（面板可读）" \
    || bad "以下号缺 nickname，面板会只显示 uid，人认不出是哪个邮箱：$noNick"
  [ -z "$noMail" ] && ok "所有号都有 email" \
    || bad "以下号缺 email：$noMail"
  [ -z "$noUid" ] && ok "所有号都有 uid" \
    || bad "以下号缺 uid：$noUid"
fi

# 7. 权限
#
# drvfs（WSL 挂载的 Windows 盘）上 POSIX 权限位是**合成的假象**：`chmod 700` 之后
# `stat -c %a` 仍报 777，因为真实权限由 Windows ACL 决定，drvfs 只是把它映射成一个
# 固定值。所以这里必须先判文件系统类型，否则在 Windows 盘部署时会永远 warn，
# 而那条 warn 什么都修不了 —— 一个永远修不掉的告警等于没有告警。
#
# 判据：`stat -f -c %T` 报 drvfs / 9p 就是挂载的 Windows 盘（Linux 原生是 ext4/xfs）。
# 这类部署的真实权限看 Windows ACL（`icacls`），不在本脚本能力范围内。
fs_type() {
  if stat -f -c '%T' "$1" >/dev/null 2>&1; then stat -f -c '%T' "$1"
  elif stat -f "$1" >/dev/null 2>&1; then stat -f "$1" | head -1
  else echo unknown; fi
}
is_windows_mount() {
  case "$(fs_type "$1")" in
    # drvfs 是 WSL1 的挂载类型；WSL2 走 9p 协议，`stat -f -c %T` 报 v9fs、`df -T` 报 9p。
    # 实测本机 D:\ 挂载：stat -f -c %T → v9fs，df -T → 9p，findmnt → 9p。
    drvfs|v9fs|9p|msdosfs|ntfs|ntfs3|cifs) return 0 ;;
    *) return 1 ;;
  esac
}
if [ -d auths ] && is_windows_mount auths; then
  ok "auths/ 在 Windows 挂载盘上，POSIX 权限位不适用（真实权限看 Windows ACL）"
elif [ -d auths ]; then
  p="$(perm auths 2>/dev/null || echo '')"
  [ "$p" = "700" ] && ok "auths/ 权限 700" || warn "auths/ 权限是 ${p:-未知}，建议 700"
fi
if [ -f config/config.json ] && is_windows_mount config/config.json; then
  ok "config.json 在 Windows 挂载盘上，POSIX 权限位不适用（真实权限看 Windows ACL）"
elif [ -f config/config.json ]; then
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

# 9. 可疑模型清单：区分「已修复（留监控）」与「仍不可靠」→ warn / ok
#
# 语义：这份清单是**持续监控目标**，不是黑名单。`status` 字段决定怎么报：
#   status=fixed  → ok（已修复，留在清单里只为防 TRAE 再改路由）
#   status 缺失 / 其他 → warn「已知不可靠，仍可被调用」
#
# 为什么修好的也留在清单里：`healthcheck.sh --models` 靠它决定自检目标，
# 清空就等于放弃对这两个模型的监控 —— 而 TRAE 随时可能再改路由。
#
# 关于「models 白名单」：**本项目没有这个字段**。
#   app/tw2api 的 Config 结构体（work/upstream-src/cmd/server/config.go）里没有 models /
#   allow_models 之类的键，模型可用性完全由 TRAE 官方返回的列表决定。
#   所以这里**不能**去查一个不存在的白名单 —— 那会写成「永远通过」的假检查。
#   能查的只有两件真事：
#     ① model_suspects 记录本身是否完整（面板保存配置会把整段丢掉，见 policy.jq 注释）
#     ② 若有上游模型目录快照（work/model-catalog.json，由 model-identity-check.py 落盘），
#        该模型是否仍在其中 = 客户端还能不能选到它
suspects="$(jq -r 'if .model_suspects == null then "__MISSING__" else (.model_suspects | keys | join(",")) end' config/config.json 2>/dev/null)"
if [ "$suspects" = "__MISSING__" ]; then
  # 缺失是**配置漂移**，不是「没有可疑模型」。面板保存一次配置就会抹掉它，
  # 所以这里报 warn 而不是静默通过 —— 否则「清单丢了」和「清单是空的」看起来一样。
  warn "config.json 里没有 model_suspects（面板保存配置会丢掉它）—— 跑 scripts/apply-policy.sh 补回"
else
  for m in $(printf '%s' "$suspects" | tr ',' ' '); do
    actual="$(jq -r --arg m "$m" '.model_suspects[$m].actual // "" | tostring' config/config.json)"
    reason="$(jq -r --arg m "$m" '.model_suspects[$m].reason // "" | tostring' config/config.json)"
    det="$(jq -r --arg m "$m" '.model_suspects[$m].detected_at // "" | tostring' config/config.json)"
    status="$(jq -r --arg m "$m" '.model_suspects[$m].status // "" | tostring' config/config.json)"
    # reason 空 = 只有结论没有依据。本项目的规矩是结论必须带依据（AGENTS.md「文档口径」）。
    if [ -z "$reason" ]; then
      bad "可疑模型 $m 没有 reason —— 结论必须带依据，否则别人没法复核"
      continue
    fi
    if [ "$status" = "fixed" ]; then
      ok "$m 已修复，留监控（actual=${actual:-未记}，fixed_at=$(jq -r --arg m "$m" '.model_suspects[$m].fixed_at // "未记"' config/config.json)）"
    else
      warn "$m 已知不可靠，仍可被调用（detected_at=${det:-未记}，actual=${actual:-未记}）：$reason"
    fi
  done
fi

# 9b. 上游模型目录快照对照（有快照才查；没有就明说没查，不假装查过）
#
# 「客户端还能选到它」这件事的严重度取决于 status：
#   status=fixed → 这是**期望状态**（修好了当然要能用），报 ok
#   否则         → 才是真问题：已知不可靠却仍可选，报 warn
if [ "$suspects" != "__MISSING__" ] && [ -f work/model-catalog.json ]; then
  for m in $(printf '%s' "$suspects" | tr ',' ' '); do
    # 目录里的 id 形如 cn:glm-5.4 / cn:glm-5.4-max，剥地区前缀后按基名或 -max 变体匹配
    hit="$(jq -r --arg m "$m" '
      [.data[]?.id // empty
       | ltrimstr("cn:") | ltrimstr("intl:")
       | select(. == $m or . == ($m + "-max"))]
      | join(", ")' work/model-catalog.json 2>/dev/null)"
    if [ -n "$hit" ]; then
      st="$(jq -r --arg m "$m" '.model_suspects[$m].status // "" | tostring' config/config.json)"
      if [ "$st" = "fixed" ]; then
        ok "模型目录里有 $m（$hit）—— 已修复，客户端可正常选用"
      else
        warn "模型目录快照里仍有 $m（$hit）—— 已知不可靠却仍可选"
      fi
    fi
  done
fi

echo
[ "$FAIL" -eq 0 ] && printf '\033[1;32m策略通过\033[0m\n' || printf '\033[1;31m策略不通过\033[0m\n'
exit "$FAIL"
