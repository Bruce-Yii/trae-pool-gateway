#!/usr/bin/env bash
# 只读健康检查。
#
# 分工原则（严格执行）：账号状态、积分、模型列表、用量、风控码、请求日志 —— 上游面板
# （http://127.0.0.1:7864/panel/）全都有，本脚本一律不重复实现，也不解析上游日志。
# 这里只查上游不管的三件事：
#   1. 进程/端口活着
#   2. 池子没超限（策略层）
#   3. 策略没被改坏
#   4. 企业网关注入壳（7865）活着 —— 企业号缓存依赖它
#
# 退出码：0 正常 / 1 有问题
set -uo pipefail
SYSTEMD_MARKER="${SYSTEMD_MARKER:-/run/systemd/system}"
cd "$(dirname "$0")/.." || exit 2
PORT="${TW2API_PORT:-7864}"
SHIM_PORT="${TW2API_SHIM_PORT:-7865}"
PANEL_PORT="${TW2API_PANEL_PORT:-7866}"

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

# install.sh 会把"这次装了什么"写进 data/install-mode.json：
#   wantShim=false（--no-shim，个人号池）→ 7865 没起是**预期**，只 warn
#   没有这个文件（老安装 / 手工部署）    → 按企业号池处理，7865 没起就是 bad
# 依据：客户端（DSH / 各种 OpenAI 兼容客户端）配的是 7865，企业号 7864 直接打会
# 200+event:error code=4001。7865 挂了 = 模型流量全断，不能只 warn 然后 exit 0。
# 反过来，--no-shim 的机器如果判 bad，每台个人号机器都会永久自检失败，
# 真实告警会被噪音淹没 —— 那是同一个错误的镜像面。
WANT_SHIM=""
if [ -f data/install-mode.json ]; then
  WANT_SHIM="$(jq -r 'if has("wantShim") then (.wantShim|tostring) else "" end' data/install-mode.json 2>/dev/null || echo "")"
fi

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
  # 三个端口全审。原来只审 PORT：7865（客户端真实入口）与 7866（面板 + /cost）
  # 即使绑到 0.0.0.0 也不会有人报。角色名写进输出，坏了知道坏的是哪一层。
  check_listen "$PORT" "网关" bad
  # 7865 的严重度取决于"这次装的是什么"：--no-shim 的机器没起是预期。
  # 绑定异常仍然在这里报（那跟装没装 shim 无关，是安全问题）；
  # "没监听"交给下面的注入壳段按 wantShim 分级，避免同一件事报两遍。
  check_listen "$SHIM_PORT" "注入壳" quiet
  # 7866 由 start-all.sh 拉起，install.sh 从不装它。没起时 /panel 与 /cost 走
  # 7865 的转发 → 502，模型不受影响。按 warn 判，但明确说出后果。
  if printf '%s\n' "$addrs" | grep -qE ":${PANEL_PORT}$"; then
    check_listen "$PANEL_PORT" "面板代理" warn
  else
    warn "面板代理 ${PANEL_PORT} 没在监听：/panel 与 /cost 会 502（模型链路不受影响）。
       拉起：bash scripts/start-all.sh"
  fi
fi

hdr "企业网关注入壳"
# 判据是 /healthz 通不通，不是"我 grep 到了监听"。
# 原来整段被 `if [ -n "$addrs" ]` 包住 —— macOS 上既没 ss 也没 lsof 时，
# 连"注入壳挂了"这句话都不会打印（实测标题下直接空白）。
if curl -fsS --max-time 5 "http://127.0.0.1:${SHIM_PORT}/healthz" >/dev/null 2>&1; then
  ok "注入壳 ${SHIM_PORT} 正常（企业号缓存走这里）"
elif printf '%s\n' "${addrs:-}" | grep -qE ":${SHIM_PORT}$"; then
  bad "${SHIM_PORT} 在监听但 /healthz 不通（注入壳假活：客户端会 502）"
elif [ "$WANT_SHIM" = "false" ]; then
  warn "注入壳 ${SHIM_PORT} 未运行（--no-shim 装的，预期如此；个人号直接用 ${PORT}）"
else
  # 这里是本次要修的核心：7865 挂了 = 客户端全断，必须是 bad。
  if [ -f data/install-mode.json ]; then
    bad "注入壳 ${SHIM_PORT} 未运行 —— 客户端配的就是这个端口，模型流量已全断。
       拉起：bash scripts/start-all.sh    日志：data/tenant-shim.log"
  else
    bad "注入壳 ${SHIM_PORT} 未运行 —— 没有 data/install-mode.json（老安装/手工部署），
       按企业号池处理：客户端配的 ${SHIM_PORT} 全断。拉起：bash scripts/start-all.sh"
  fi
fi
hdr "号池规模（策略层）"
if [ -d auths ]; then
  n="$(find auths -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')"
  MAX="${TRAE_POOL_MAX:-12}"
  SOFT="${TRAE_POOL_SOFT:-10}"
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
warn "账号/积分/模型/用量/风控码 → 看上游面板 http://127.0.0.1:7864/panel/ ，本脚本不代劳"

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过\033[0m\n'
else
  printf '\033[1;31m有需要处理的问题\033[0m —— 处理流程：docs/05-runbook.md\n'
fi
exit "$FAIL"
