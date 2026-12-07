#!/usr/bin/env bash
# 只读健康检查。
#
# 分工原则（严格执行）：账号状态、模型列表、用量、风控码、请求日志 —— 上游面板
# （http://127.0.0.1:7864/panel/）全都有，本脚本一律不重复实现，也不解析上游日志。
# 这里只查上游不管的三件事：
#   1. 进程/端口活着
#   2. 池子没超限（策略层）
#   3. 策略没被改坏
#
# 用法：bash scripts/healthcheck.sh [--models]
#   --models  额外跑「模型身份自检」（scripts/model-identity-check.py）
#             **默认不跑**：它发的是真实请求，会扣额度。
#             只测 config.json 里 model_suspects 列的已知可疑模型，
#             不是全部 48 个 —— 那是 48 次真实调用。
#
# 退出码：0 正常 / 1 有问题
set -uo pipefail
SYSTEMD_MARKER="${SYSTEMD_MARKER:-/run/systemd/system}"
cd "$(dirname "$0")/.." || exit 2
PORT="${TW2API_PORT:-7864}"
# 2026-12-04：7865/7866 已废弃，只剩 7864 一个端口。

# 自检开关：只有显式 --models 才跑。**不接受**环境变量隐式打开——
# 这个脚本会被 install.sh / pre-push / cron 调用，隐式打开等于"日常自检偷偷花钱"。
CHECK_MODELS=0
for arg in "$@"; do
  case "$arg" in
    --models) CHECK_MODELS=1 ;;
    -h|--help)
      # 只打到「退出码」那一行为止：原来写死 `2,18p`，脚本头一改就把
      # `set -uo pipefail` 也打出来当"帮助"了。按内容截断，行号变了也不会错。
      awk 'NR==1{next} /^set -/{exit} {sub(/^# ?/, ""); print}' "$0"
      exit 0 ;;
    *)
      printf '未知参数：%s（只支持 --models）\n' "$arg" >&2
      exit 2 ;;
  esac
done

FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$*"; }

# 平台兼容：ss 是 Linux 专有，macOS 用 lsof；stat -c 是 GNU 扩展，macOS 是 stat -f。
# 两个分支都只取**本地地址列**（ss 的 $4 / lsof 的 $9），远端列不进来：
# ss 的远端列永远是 0.0.0.0:*，整行 grep 会把每一行都判成"绑了公网"（harden.sh 就踩过）。
listeners() {
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | awk 'NR>1 {print $4}'
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $9}'
  fi
}
file_mtime() {
  if stat -c %Y "$1" >/dev/null 2>&1; then stat -c %Y "$1"
  else stat -f %m "$1"
  fi
}

# 端口绑定审计：判据是「本地地址必须精确等于 127.0.0.1:<port>」。
# 原来只审 7864：7865 是客户端真实入口、7866 挂着面板与 /cost，绑到 0.0.0.0 或
# 具体网卡 IP 都不会有人报。这里一次审三个，并且对"监听在别处"和"根本没监听"分开说。
#   $1 = 端口  $2 = 角色名  $3 = 没监听时的严重度（bad|warn|quiet）
#   quiet = "没监听"这件事由别的段负责报（注入壳段要按 wantShim 分级，不能在这里重复报）
check_listen() {
  local port="$1" role="$2" sev="$3"
  local hit
  # 锚点：冒号 + 端口 + 行尾。不加锚点的话 :17864 也会命中 :7864。
  hit="$(printf '%s\n' "$addrs" | grep -E ":${port}$" || true)"
  if [ -z "$hit" ]; then
    [ "$sev" = "quiet" ] || "$sev" "${role} ${port} 没在监听"
    return
  fi
  if printf '%s\n' "$hit" | grep -qvE "^127\.0\.0\.1:${port}$"; then
    bad "${role} ${port} 绑定地址异常：$(printf '%s' "$hit" | tr '\n' ' ')（必须只有 127.0.0.1:${port}）"
  else
    ok "${role} ${port} 监听 127.0.0.1（仅回环）"
  fi
}


hdr "服务"
if curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1; then
  ok "/healthz 正常"
else
  bad "/healthz 不通"
fi

ALIVE=0
if command -v systemctl >/dev/null 2>&1 && [ -d "$SYSTEMD_MARKER" ]; then
  state="$(systemctl is-active trae-pool-gateway 2>/dev/null || true)"
  if [ "$state" = "active" ]; then
    ok "systemd active"
    ALIVE=1
  fi
fi
# macOS：launchd 托管。没有 systemctl、也没有 data/tw2api.pid（plist 直接跑二进制），
# 不认 launchd 就会在健康的机器上报"进程没在跑"。
if [ "$ALIVE" -eq 0 ] && [ "$(uname -s 2>/dev/null)" = "Darwin" ] && command -v launchctl >/dev/null 2>&1; then
  if launchctl print "gui/$(id -u)/com.trae.pool-gateway" 2>/dev/null | grep -q 'state = running'; then
    ok "launchd running（com.trae.pool-gateway）"
    ALIVE=1
  fi
fi
if [ "$ALIVE" -eq 0 ]; then
  if [ -f data/tw2api.pid ] && kill -0 "$(cat data/tw2api.pid)" 2>/dev/null; then
    ok "进程在跑（nohup pid $(cat data/tw2api.pid)）"
    ALIVE=1
    warn "nohup 模式：由 scripts/start-all.sh 负责拉起（本机开机自启用 Startup 里的 VBS 指向它）"
  else
    # 兜底：pid 文件可能被误删（如 2026-12-04 的事故），但进程还活着。
    # 判据必须是「本目录的 app/tw2api 在跑」，不能只按进程名——同名进程可能是别处的。
    live_pid="$(pgrep -f "app/tw2api -config .*$(pwd)/config/config.json" 2>/dev/null | head -1)"
    if [ -n "$live_pid" ]; then
      ok "进程在跑（pid $live_pid，pid 文件缺失但进程存活）"
      warn "data/tw2api.pid 不存在或已失效 —— 跑 scripts/start-all.sh 可补上"
      ALIVE=1
    else
      bad "进程没在跑（systemd/launchd 都未激活，无 pid 文件，pgrep 也没找到本目录的 app/tw2api）"
    fi
  fi
fi

addrs="$(listeners || true)"
if [ -z "$addrs" ]; then
  warn "既没有 ss 也没有 lsof，跳过监听地址检查（listen 仍由 pool-guard 校验）"
else
  # 只审 7864。2026-12-04 起 7865/7866 已废弃（功能编进二进制）。
  check_listen "$PORT" "网关" bad
fi

hdr "号池规模（策略层）"
if [ -d auths ]; then
  n="$(find auths -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')"
  # 默认值必须和 pool-guard.sh 一致，否则日常自检会永远红着。
  # 2026-12-05 实测：pool-guard 已改成 20/20（docs/04-risk.md 有论证），
  # 这里还是 12/10 → 20 个号时报「超过硬上限」，而 pool-guard 报「通过」，
  # 两个脚本对同一件事给出相反结论，人只会信那个不吓人的，等于把告警关掉。
  # 2026-12-05 晚：pool-guard 放宽到 40（额度快用完要加号），这里同步。
  MAX="${TRAE_POOL_MAX:-60}"
  SOFT="${TRAE_POOL_SOFT:-60}"
  if [ "$n" -eq 0 ]; then
    warn "池子是空的（正常：刚装完还没加号；按 docs/03-accounts.md 一个一个加）"
  elif [ "$n" -gt "$MAX" ]; then
    bad "号数 $n 超过硬上限 $MAX（要更多号：TRAE_POOL_MAX=... 并在 docs/04-risk.md 留论证）"
  elif [ "$n" -gt "$SOFT" ]; then
    warn "号数 $n 超过建议上限 $SOFT"
  else
    ok "在用 $n / $SOFT 个号"
  fi
else
  bad "auths/ 目录不存在"
fi

hdr "策略"
if bash scripts/pool-guard.sh >/tmp/_pg.out 2>&1; then
  ok "pool-guard 通过"
else
  bad "pool-guard 不通过："
  sed 's/^/    /' /tmp/_pg.out
fi
rm -f /tmp/_pg.out

# 备份：查"备份是否真的在跑"，不是"脚本是否存在"。
# 2026-12-03 踩过：backup.sh 写好但从没被调度，backups/ 里唯一一份是 smoke 测试夹具，
# 10 个真实号零备份。只看文件存在会假通过——测试产物也会让文件存在。
# 见 docs/REFLECTIONS.md 反思 07。
hdr "备份"
if [ -d auths ] && [ -n "$(ls -A auths 2>/dev/null)" ]; then
  latest="$(ls -1t backups/trae-pool-*.tar.gz 2>/dev/null | head -1)"
  if [ -z "$latest" ]; then
    bad "没有任何备份（池子有号但 backups/ 为空）"
  else
    n="$(tar tzf "$latest" 2>/dev/null | grep -c 'auths/trae-.*\.json')"
    age_h=$(( ( $(date +%s) - $(file_mtime "$latest" 2>/dev/null || echo 0) ) / 3600 ))
    if [ "$n" -eq 0 ]; then
      bad "最新备份不含真实凭证（可能是测试产物）：$(basename "$latest")"
    elif [ "$age_h" -gt 48 ]; then
      bad "最新备份已 ${age_h}h 未更新（调度没在跑？）：$(basename "$latest")"
    else
      ok "最新备份 ${age_h}h 前，含 $n 个凭证"
    fi
  fi
else
  warn "池子为空，跳过备份检查"
fi

echo
warn "账号/模型/用量/风控码 → 看上游面板 http://127.0.0.1:7864/panel/ ，本脚本不代劳"

# 模型身份自检（可选，--models 才跑）
#
# 为什么默认不跑：它发**真实请求**，扣额度。日常自检必须是免费的，
# 否则"跑一下自检"就成了要犹豫的事，最后没人跑。
#
# 为什么只测可疑模型：全部 48 个模型 × 1 次 = 48 次真实调用，约 0.05 元。
# 而这条检查的目的只有一个 —— 确认**已知可疑**的那几个还在不在错路由。
# 全量自检是 scripts/model-identity-check.py 手动做的事，不是日常自检该做的。
if [ "$CHECK_MODELS" -eq 1 ]; then
  hdr "模型身份自检（--models）"
  if [ ! -f scripts/model-identity-check.py ]; then
    warn "没有 scripts/model-identity-check.py，跳过"
  elif ! command -v python3 >/dev/null 2>&1; then
    warn "没有 python3，跳过模型身份自检"
  else
    # 目标来自 config.json 的 model_suspects（策略层字段，见 config/policy.jq）。
    # 这里**不写死**模型名：清单改了配置就生效，不用回来改脚本。
    ms="$(jq -r 'if .model_suspects == null then "" else (.model_suspects | keys | join(",")) end' config/config.json 2>/dev/null)"
    if [ -z "$ms" ]; then
      warn "config.json 里没有 model_suspects（跑 scripts/apply-policy.sh 补回），跳过"
    else
      # 补 cn: 前缀：配置里写的是裸名（glm-5.4），接口要的是 cn:glm-5.4。
      # 只测基名不测 -max：-max 与基名同路由（实测 glm-5.4-max 同样答豆包），
      # 多测一个变体只是多花一次钱。
      list=""
      for m in $(printf '%s' "$ms" | tr ',' ' '); do
        list="${list:+$list,}cn:$m"
      done
      info="测 $list（每个 1 次，会扣额度）"
      printf '  \033[1;33m…\033[0m %s\n' "$info"
      # 退出码语义（与 model-identity-check.py 一致）：
      #   0 = 全部匹配   1 = 有不匹配/请求失败   2 = 用法或环境错误
      # 三种都只报 warn 不进 FAIL：**可疑模型错路由不是"服务坏了"**。
      # 服务本身健康、只是某个模型名不可信，混进 FAIL 会让"全部通过"失去意义。
      if out="$(python3 scripts/model-identity-check.py --models "$list" 2>&1)"; then
        printf '%s\n' "$out" | sed 's/^/    /'
        ok "可疑模型身份自检：无新增不匹配"
      else
        rc=$?
        printf '%s\n' "$out" | sed 's/^/    /'
        if [ "$rc" -eq 2 ]; then
          warn "模型身份自检跑不起来（rc=2，多半是服务不通或 api_key 不对）"
        else
          warn "模型身份自检发现不匹配（rc=$rc）—— 已知结论见 config.json 的 model_suspects"
        fi
      fi
    fi
  fi
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过\033[0m\n'
else
  printf '\033[1;31m有需要处理的问题\033[0m —— 处理流程：docs/05-runbook.md\n'
fi
exit "$FAIL"
