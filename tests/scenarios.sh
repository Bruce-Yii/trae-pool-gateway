#!/usr/bin/env bash
# 场景矩阵：把 install.sh / healthcheck.sh 的每条分支都跑一遍。
#
# 存在理由：第一版只跑了"顺利安装"这一条分支，其余分支（无权限、哈希不匹配、
# 端口被占、重装、systemd、停服后自检）都是用户现场撞出来的。这个脚本把
# "用户帮我发现 bug"改成"机器一次跑完全部分支"。
#
# 用法：bash tests/scenarios.sh [--keep]
# 退出码：0 全部通过 / 1 有失败
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# 用独立端口段，绝不碰生产 7864；每个场景一个端口
SCEN_BASE_PORT="${SCEN_BASE_PORT:-7899}"
export TW2API_PORT="$SCEN_BASE_PORT"
# 注入壳 / 面板代理也必须挪开：生产上 7865/7866 正在跑，沙箱里去 bind 会 EADDRINUSE，
# 于是"注入壳起没起"这类断言会因为端口被生产占着而永远测不出东西（或者更糟：
# 沙箱的 healthcheck 检到了**生产**的 7865，绿得毫无意义）。
export TW2API_SHIM_PORT="${SCEN_SHIM_PORT:-7898}"
export TW2API_PANEL_PORT="${SCEN_PANEL_PORT:-7897}"

# ---------- systemd 隔离（全局兜底）----------
# S9 原来 SYSTEMD_MARKER / SYSTEMD_UNIT_DIR 两个都没传 → install.sh 走真实探测，
# UNIT_DIR 默认 /etc/systemd/system。在"有 systemd + 免密 sudo"的服务器上
# （docs/02a 就是这么让人装的）跑场景矩阵，会真的 tee 一个指向
# /tmp/traescene.XXXXXX 的 unit 进去，再 systemctl enable --now ——
# 生产网关被换成沙箱里的二进制，沙箱一删服务就起不来。
# 端口早就隔离了，unit 目录没有；这里统一隔离，S4 显式覆盖成自己的沙箱目录。
ISOLATED_UNIT_ROOT="$(mktemp -d /tmp/traescene-units.XXXXXX)"
export SYSTEMD_UNIT_DIR="$ISOLATED_UNIT_ROOT"
export SYSTEMD_MARKER=/nonexistent

# 沙箱是用 tar 复制的，没有 .git。reuse-guard 遇到「没有 .git」默认是**硬失败**
# （因为 tar 分发 / checkout 出错时 10 条规则会全部静默通过，那是最危险的假阳性）。
# 但沙箱本来就该没有 .git，所以要显式声明身份——这是「我知道我在跑副本」，
# 不是「我为了让检查通过而关掉守卫」。
export REUSE_GUARD_SANDBOX=1

# 真实 unit 目录的"指纹"，跑完要断言它没被动过。
REAL_UNIT="/etc/systemd/system/trae-pool-gateway.service"
unit_fingerprint() {
  if [ -e "$REAL_UNIT" ]; then
    printf '%s %s' "$(stat -c '%Y' "$REAL_UNIT" 2>/dev/null || stat -f '%m' "$REAL_UNIT" 2>/dev/null || echo '?')" \
      "$(sha256sum "$REAL_UNIT" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$REAL_UNIT" 2>/dev/null | cut -d' ' -f1 || echo '?')"
  else
    printf 'absent'
  fi
}
REAL_UNIT_BEFORE="$(unit_fingerprint)"

KEEP=0
[ "${1:-}" = "--keep" ] && KEEP=1

PASS=0
FAIL=0
FAILED_NAMES=()
SANDBOXES=()
SERVICE_PIDS=()

bg() { printf '  \033[1;33m…\033[0m %s\n' "$*"; }
ok() { printf '  \033[1;32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
no() { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); FAILED_NAMES+=("$*"); }
hdr(){ printf '\n\033[1m%s\033[0m\n' "$*"; }

cleanup_all() {
  local rc=$?
  for p in "${SERVICE_PIDS[@]:-}"; do kill "$p" 2>/dev/null || true; done
  pkill -f "traescene\..*/config/config.json" 2>/dev/null || true   # 只杀沙箱里的进程
  pkill -f "traescene\..*/scripts/(tenant-shim|panel-proxy)\.py" 2>/dev/null || true
  if [ "$KEEP" -eq 0 ]; then
    local n=0
    for d in "${SANDBOXES[@]:-}"; do
      [ -n "$d" ] && [ -d "$d" ] || continue
      rm -rf "$d" && n=$((n+1))
    done
    # 兜底：任何没登记进数组的沙箱（比如场景中途崩在 new_sandbox 之后）也清掉。
    # 不清的话"跑一次留 6 个 34MB 副本"会以另一种形式复发。
    local stray
    stray="$(ls -d /tmp/traescene.* 2>/dev/null | grep -v '^/tmp/traescene-units\.' || true)"
    if [ -n "$stray" ]; then
      printf '%s\n' "$stray" | xargs -r rm -rf
      n=$((n + $(printf '%s\n' "$stray" | wc -l)))
    fi
    rm -rf "$ISOLATED_UNIT_ROOT" 2>/dev/null || true
    # 明确说出清了多少个 —— 原来这里什么都不打印，"清理彻底"从来没被验证过。
    printf '\n已清理 %d 个沙箱（%s）\n' "$n" "$( [ "$n" -eq 0 ] && echo '没有残留' || echo '/tmp 已恢复' )"
  else
    printf '\n保留沙箱（--keep）：\n'; printf '  %s\n' "${SANDBOXES[@]:-}"
    printf '  systemd 隔离目录：%s\n' "$ISOLATED_UNIT_ROOT"
  fi
  exit "$rc"
}
trap cleanup_all EXIT

# 关键：**不要**用 $(...) 调用。命令替换会开子 shell，函数里对 SANDBOXES 的
# 追加只改子 shell 的副本，父 shell 里那个数组永远是空的 → cleanup_all 遍历空数组，
# 沙箱一个都不删。原实现就是 `SB="$(new_sandbox)"`，实测每跑一次留 6 个 34MB 副本。
# 现在把结果放进全局变量 SB，调用方写 `new_sandbox; SB="$_SB"`。
new_sandbox() {
  local d
  d="$(mktemp -d /tmp/traescene.XXXXXX)"
  # 排除 work/（3.9MB 的上游源码与工作区产物，沙箱里用不到）和运行态目录，
  # 否则每个沙箱都多背 19MB —— 这是"6 个 34MB 副本"里的大头。
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --exclude=/work --exclude=/app --exclude=/auths --exclude=/data \
          --exclude=/backups --exclude=/.env --exclude=/config/config.json \
          "$REPO_ROOT/" "$d/"
  else
    # 没有 rsync 时的退路：整拷再删（行为和原来的 cp -a 一致，只是慢一点）
    cp -a "$REPO_ROOT/." "$d/"
    rm -rf "$d/work" "$d/app" "$d/auths" "$d/data" "$d/backups" "$d/.env" "$d/config/config.json"
  fi
  chmod +x "$d"/scripts/*.sh "$d"/scripts/hooks/* "$d"/tests/*.sh 2>/dev/null || true
  SANDBOXES+=("$d")
  _SB="$d"
}

kill_service() {
  # 只杀沙箱内的进程：-x tw2api 会连生产实例一起杀掉（2026-12-03 实际事故）
  pkill -f "traescene\..*/config/config.json" 2>/dev/null || true
  # 注入壳 / 面板代理的 cmdline 里没有 config/config.json（是 scripts/*.py），
  # 原来只匹配网关那一条，于是 S10 起的沙箱注入壳活到了 S11/S12，
  # 让"注入壳挂了"这条断言测到的是**上一个沙箱**的 7898 —— 假绿。
  pkill -f "traescene\..*/scripts/tenant-shim\.py" 2>/dev/null || true
  pkill -f "traescene\..*/scripts/panel-proxy\.py" 2>/dev/null || true
  sleep 0.5
}

# 断言"沙箱端口真的空着"。不带这个检查的话，前面场景残留的进程会让
# "端口没监听"这类断言永远测不出东西（上一条注释描述的就是这种假绿）。
port_free() {
  local p="$1" i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -qE ":${p}$" || return 0
    sleep 0.5
  done
  return 1
}

http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" 2>/dev/null || true; }
post_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 -X POST "$1" 2>/dev/null || true; }

# 公共环境：缩短等待，避免沙箱太慢
export HEALTH_WAIT_SECONDS=8

# ---------------------------------------------------------------- S1
hdr "S1 全新安装（无 systemd 权限 → nohup 降级）"
new_sandbox; SB="$_SB"
kill_service
( cd "$SB" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim ) > "$SB/install.log" 2>&1; rc=$?; out="$(cat "$SB/install.log" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$(http_code http://127.0.0.1:${TW2API_PORT}/healthz)" = "200" ] \
   && [ "$(http_code http://127.0.0.1:${TW2API_PORT}/panel/)" = "200" ] \
   && [ "$(post_code http://127.0.0.1:${TW2API_PORT}/v1/chat/completions)" = "401" ]; then
  ok "安装成功，healthz/panel 200，无 Key 401"
else
  no "S1 失败 rc=$rc：$(printf '%s' "$out" | tail -5 | tr '\n' ' ')"
fi
KEY1="$(cd "$SB" && jq -r '.api_key' config/config.json 2>/dev/null)"
kill_service

# ---------------------------------------------------------------- S2
hdr "S2 重装（配置已存在，应保留 api_key）"
( cd "$SB" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim ) > "$SB/install.log" 2>&1; rc=$?; out="$(cat "$SB/install.log" 2>/dev/null)"
KEY2="$(cd "$SB" && jq -r '.api_key' config/config.json 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ -n "$KEY1" ] && [ "$KEY1" = "$KEY2" ]; then
  ok "重装幂等，api_key 未变"
else
  no "S2 失败 rc=$rc（key 变化或安装失败）"
fi
kill_service

# ---------------------------------------------------------------- S3
hdr "S3 重装 --force（应换新 api_key）"
( cd "$SB" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim --force ) > "$SB/install.log" 2>&1; rc=$?; out="$(cat "$SB/install.log" 2>/dev/null)"
KEY3="$(cd "$SB" && jq -r '.api_key' config/config.json 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ -n "$KEY3" ] && [ "$KEY3" != "$KEY2" ]; then
  ok "--force 重生成配置，api_key 已更新"
else
  no "S3 失败 rc=$rc"
fi
kill_service

# ---------------------------------------------------------------- S4
hdr "S4 systemd 分支（重定向 unit 目录 + 假 systemctl）"
new_sandbox; SB4="$_SB"
mkdir -p "$SB4/fakebin" "$SB4/units" "$SB4/run-systemd"
# 假 systemctl：不只是记录，还要真的按 unit 的 ExecStart 把进程拉起来，
# 否则 systemd 分支的健康等待永远失败，场景就测不出东西。
cat > "$SB4/fakebin/systemctl" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_SYSTEMCTL_LOG}"
PIDFILE="${FAKE_SYSTEMCTL_LOG}.pid"
unit() { printf '%s/%s.service' "${SYSTEMD_UNIT_DIR}" "$1"; }
start_unit() {
  local u; u="$(unit "$1")"
  local exec_line wd
  exec_line="$(grep -E '^ExecStart=' "$u" | head -1 | cut -d= -f2-)"
  wd="$(grep -E '^WorkingDirectory=' "$u" | head -1 | cut -d= -f2-)"
  ( cd "$wd" && nohup $exec_line </dev/null >>"${FAKE_SYSTEMCTL_LOG}.log" 2>&1 & echo $! > "$PIDFILE" )
}
case "$1" in
  daemon-reload) exit 0 ;;
  enable)  shift; [ "${1:-}" = "--now" ] && shift; start_unit "${1:-trae-pool-gateway}"; exit 0 ;;
  start)   shift; start_unit "${1:-trae-pool-gateway}"; exit 0 ;;
  stop)    [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null; exit 0 ;;
  is-active) [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null && echo active || echo inactive; exit 0 ;;
  *) exit 0 ;;
esac
EOS
chmod +x "$SB4/fakebin/systemctl"
# 注意：这里必须用文件重定向而不是 $(...)。假 systemctl 会在内部拉起后台进程，
# 命令替换的管道会被后台进程占住，导致整个场景永久挂起（已踩过）。
(
  cd "$SB4" && PATH="$SB4/fakebin:$PATH" \
  SYSTEMD_MARKER="$SB4/run-systemd" SYSTEMD_UNIT_DIR="$SB4/units" \
  FAKE_SYSTEMCTL_LOG="$SB4/systemctl.log" \
  HEALTH_WAIT_SECONDS=8 \
  bash scripts/install.sh --no-shim
) > "$SB4/install.log" 2>&1
rc=$?
out="$(cat "$SB4/install.log" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ -f "$SB4/units/trae-pool-gateway.service" ] \
   && grep -q 'ExecStart=.*app/tw2api.*-config' "$SB4/units/trae-pool-gateway.service" \
   && grep -q 'enable --now trae-pool-gateway' "$SB4/systemctl.log" 2>/dev/null; then
  ok "生成 unit 并调用 systemctl enable --now"
else
  no "S4 失败 rc=$rc：$(printf '%s' "$out" | tail -4 | tr '\n' ' ')"
fi
kill_service

# ---------------------------------------------------------------- S5
hdr "S5 二进制哈希不匹配（必须拒绝安装）"
new_sandbox; SB5="$_SB"
sed -i 's/"linux-amd64": "[a-f0-9]*"/"linux-amd64": "0000000000000000000000000000000000000000000000000000000000000000"/' "$SB5/upstream.lock"
( cd "$SB5" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim ) > "$SB5/install.log" 2>&1; rc=$?; out="$(cat "$SB5/install.log" 2>/dev/null)"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '哈希不匹配'; then
  ok "拒绝安装并给出哈希对比"
else
  no "S5 失败 rc=$rc（应拒绝却继续）"
fi
kill_service

# ---------------------------------------------------------------- S6
hdr "S6 端口被占用（应在等待超时后失败并留下可读日志）"
new_sandbox; SB6="$_SB"
python3 -c 'import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(("127.0.0.1", int(__import__("os").environ.get("TW2API_PORT", "7899")))); s.listen(1); time.sleep(60)' &
BLOCKER=$!
sleep 1
( cd "$SB6" && SYSTEMD_MARKER=/nonexistent HEALTH_WAIT_SECONDS=4 bash scripts/install.sh --no-shim ) > "$SB6/install.log" 2>&1; rc=$?; out="$(cat "$SB6/install.log" 2>/dev/null)"
kill "$BLOCKER" 2>/dev/null || true
if [ "$rc" -ne 0 ]; then
  ok "端口占用时安装失败（rc=$rc），未静默成功"
else
  no "S6 失败：端口被占却安装成功"
fi
kill_service

# ---------------------------------------------------------------- S7
hdr "S7 已有机号时重装（auths/ 不能被清掉）"
new_sandbox; SB7="$_SB"
mkdir -p "$SB7/auths"
# 夹具要带上 privacyMode=true —— pool-guard 现在把「缺失」判 bad 而不是 warn
# （缺失无法证明隐私模式开着，比照关掉处理）。旧夹具只有 userId，
# 2026-12-04 收紧校验后 S7 因此失败，属于夹具没跟上语义变化。
printf '{"account":{"uid":"demo","privacyMode":true},"userId":"demo"}\n' > "$SB7/auths/demo.json"
( cd "$SB7" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim ) > "$SB7/install.log" 2>&1; rc=$?; out="$(cat "$SB7/install.log" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ -f "$SB7/auths/demo.json" ]; then
  ok "重装保留 auths/"
else
  no "S7 失败 rc=$rc（凭证被清或安装失败）"
fi
kill_service

# ---------------------------------------------------------------- S8
hdr "S8 服务停止后 healthcheck 必须报错"
kill_service
out="$(cd "$SB" && bash scripts/healthcheck.sh 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '进程没在跑'; then
  ok "停服后自检失败并指出进程没在跑"
else
  no "S8 失败 rc=$rc（停服却通过）"
fi

# ---------------------------------------------------------------- S9
hdr "S9 listen 改成全网卡时 pool-guard 必须拒绝"
new_sandbox; SB9="$_SB"
# systemd 隔离：S9 测的是 pool-guard，完全不需要装服务。原来这里 SYSTEMD_MARKER
# 和 SYSTEMD_UNIT_DIR 两个都没传 → install.sh 走真实探测、UNIT_DIR 取
# /etc/systemd/system。在"有 systemd + 免密 sudo"的服务器上（docs/02a 的推荐装法）
# 会真的写进去一个指向 /tmp/traescene.XXXXXX 的 unit 再 enable --now，
# 把生产网关换成沙箱二进制。这里显式再钉一遍，不依赖脚本顶部的全局兜底。
(
  cd "$SB9" && SYSTEMD_MARKER=/nonexistent SYSTEMD_UNIT_DIR="$SB9/units" \
  bash scripts/install.sh --no-shim
) > "$SB9/install.log" 2>&1 || true
kill_service
if [ -f "$SB9/config/config.json" ]; then
  jq '.listen = "0.0.0.0:" + ($ENV.TW2API_PORT // "7899")' "$SB9/config/config.json" > "$SB9/tmp.json" \
    && mv "$SB9/tmp.json" "$SB9/config/config.json"
  out="$(cd "$SB9" && bash scripts/pool-guard.sh 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '必须 127.0.0.1'; then
    ok "pool-guard 拒绝全网卡监听"
  else
    no "S9 失败 rc=$rc"
  fi
else
  no "S9 失败：沙箱安装没产出 config/config.json"
fi

# ---------------------------------------------------------------- S10
hdr "S10 nohup 降级分支必须真的起注入壳，并打印真实可用的入口"
new_sandbox; SB10="$_SB"
# 不带 --no-shim：这是企业号池的主路径（docs/02b 说 WSL 里 install.sh 会自动降级成 nohup）。
# 原缺陷：降级分支只起网关、不起注入壳，却无条件打印"客户端入口 7865"。
# 用户照那个地址配客户端 → 连接被拒 → 排障表把人引向"WSL localhost 转发失效"，方向全错。
kill_service
( cd "$SB10" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh ) > "$SB10/install.log" 2>&1; rc=$?
SHIM_LISTEN="$(ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -E ":${TW2API_SHIM_PORT}$" || true)"
SHIM_HZ="$(http_code "http://127.0.0.1:${TW2API_SHIM_PORT}/healthz")"
MODE_JSON="$(jq -r 'if has("wantShim") then (.wantShim|tostring) else "missing" end' "$SB10/data/install-mode.json" 2>/dev/null || echo 'missing')"
if [ "$rc" -eq 0 ] && [ -n "$SHIM_LISTEN" ] && [ "$SHIM_HZ" = "200" ] && [ "$MODE_JSON" = "true" ]; then
  ok "nohup 分支起了注入壳（${TW2API_SHIM_PORT} 监听 + /healthz 200），install-mode.json wantShim=true"
else
  no "S10 失败 rc=$rc shim_listen='${SHIM_LISTEN}' healthz=$SHIM_HZ wantShim=$MODE_JSON"
fi
# 打印必须诚实：注入壳在跑 → 入口行指向注入壳端口；没在跑 → 必须明说只有网关端口可用。
ENTRY="$(grep -E '客户端入口' "$SB10/install.log" | tail -1)"
if printf '%s' "$ENTRY" | grep -q "${TW2API_SHIM_PORT}/v1"; then
  ok "打印的客户端入口指向注入壳 ${TW2API_SHIM_PORT}（与实际监听一致）"
else
  no "S10 打印与监听不一致：$(printf '%s' "$ENTRY" | tr -d '\033' | sed 's/\[[0-9;]*m//g')"
fi
kill_service

# ---------------------------------------------------------------- S11
hdr "S11 注入壳挂了 → healthcheck 必须 rc=1（企业号池，无 install-mode.json）"
new_sandbox; SB11="$_SB"
# 用 --no-shim 装（不起 7865），再删掉 install-mode.json 冒充"老安装"：
# 这时没有"预期没起"的依据，必须按企业号池判 bad。
( cd "$SB11" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim ) > "$SB11/install.log" 2>&1 || true
rm -f "$SB11/data/install-mode.json"
kill_service
if ! port_free "$TW2API_SHIM_PORT"; then
  no "S11 前置失败：${TW2API_SHIM_PORT} 还被占着（前面场景的进程没清干净，这条测不准）"
else
  out="$(cd "$SB11" && bash scripts/healthcheck.sh 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "注入壳 ${TW2API_SHIM_PORT} 未运行"; then
    ok "注入壳挂掉 → rc=$rc 且明确指出注入壳未运行"
  else
    no "S11 失败 rc=$rc（注入壳挂了却判健康：$(printf '%s' "$out" | grep -E '注入壳|全部通过' | head -2 | tr '\n' ' ')）"
  fi
fi
kill_service

# ---------------------------------------------------------------- S12
hdr "S12 注入壳 --no-shim 装的 → healthcheck 只 warn 不判 bad（预期没起）"
new_sandbox; SB12="$_SB"
( cd "$SB12" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim ) > "$SB12/install.log" 2>&1 || true
# install-mode.json 应当存在且 wantShim=false（install.sh 会写）
# 注意不能用 `.wantShim // "missing"` —— jq 的 `//` 把 false 也当空值，
# 会把"明确写了 false"误读成 missing（pool-guard.sh 里记过同一个坑）。
want="$(jq -r 'if has("wantShim") then (.wantShim|tostring) else "missing" end' "$SB12/data/install-mode.json" 2>/dev/null || echo 'missing')"
kill_service
if ! port_free "$TW2API_SHIM_PORT"; then
  no "S12 前置失败：${TW2API_SHIM_PORT} 还被占着，这条测不准"
else
  out="$(cd "$SB12" && bash scripts/healthcheck.sh 2>&1)"
  # 注意匹配具体那一行，不要只 grep "注入壳" —— 段落标题「企业网关注入壳」也含这三个字，
  # 只 grep 那三个字会抓到标题，断言永远看不出真实结论。
  shim_line="$(printf '%s' "$out" | grep -E "注入壳 ${TW2API_SHIM_PORT} 未运行" | head -1)"
  if [ "$want" = "false" ] && printf '%s' "$shim_line" | grep -q '预期如此'; then
    ok "wantShim=false → 注入壳缺失只 warn（不把预期故障报成告警）"
  else
    no "S12 失败 wantShim=$want：$(printf '%s' "$shim_line" | tr -d '\033' | sed 's/\[[0-9;]*m//g')"
  fi
fi
kill_service

# ---------------------------------------------------------------- S13
hdr "S13 healthcheck 必须审 7865/7866 的绑定地址，而不只是 7864"
new_sandbox; SB13="$_SB"
( cd "$SB13" && SYSTEMD_MARKER=/nonexistent bash scripts/install.sh --no-shim ) > "$SB13/install.log" 2>&1 || true
kill_service
mkdir -p "$SB13/fakebin"
# stub ss：本地地址列里 7898/7897 绑在 0.0.0.0（远端列故意也写 0.0.0.0:*，
# 整行 grep 的实现会因此误判 7864 —— harden.sh 就是这么错的）。
cat > "$SB13/fakebin/ss" <<EOS
#!/usr/bin/env bash
printf 'State Recv-Q Send-Q Local-Address:Port Peer-Address:Port\n'
printf 'LISTEN 0 4096 127.0.0.1:${TW2API_PORT} 0.0.0.0:*\n'
printf 'LISTEN 0 256 0.0.0.0:${TW2API_SHIM_PORT} 0.0.0.0:*\n'
printf 'LISTEN 0 256 0.0.0.0:${TW2API_PANEL_PORT} 0.0.0.0:*\n'
EOS
chmod +x "$SB13/fakebin/ss"
out="$(cd "$SB13" && PATH="$SB13/fakebin:$PATH" bash scripts/healthcheck.sh 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] \
   && printf '%s' "$out" | grep -q "注入壳 ${TW2API_SHIM_PORT} 绑定地址异常" \
   && printf '%s' "$out" | grep -q "面板代理 ${TW2API_PANEL_PORT} 绑定地址异常"; then
  ok "7865/7866 绑 0.0.0.0 被判定为绑定地址异常（rc=$rc）"
else
  no "S13 失败 rc=$rc（7865/7866 绑公网没被发现）"
fi
# 反向：远端列是 0.0.0.0:* 不能把回环的 7864 判成公网（harden.sh 的误判形态）
if printf '%s' "$out" | grep -q "网关 ${TW2API_PORT} 监听 127.0.0.1"; then
  ok "远端列 0.0.0.0:* 未污染本地地址判定（只看 Local Address 列）"
else
  no "S13 反向失败：回环的网关端口被误判"
fi

# ---------------------------------------------------------------- S14
hdr "S14 backup.sh 缺关键文件时拒绝出包，且不留含凭证的残包"
new_sandbox; SB14="$_SB"
mkdir -p "$SB14/auths" "$SB14/data"
printf '{"userId":"440287232"}\n' > "$SB14/auths/trae-440287232.json"
printf 'log\n' > "$SB14/data/tw2api.log"
# config/config.json 故意缺失：这是"最需要备份"的时刻（Key 轮换 / 误删）
out="$(cd "$SB14" && bash scripts/backup.sh 2>&1)"; rc=$?
leftovers="$(ls -1 "$SB14"/backups/trae-pool-*.tar.gz 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" -ne 0 ] && [ "$leftovers" -eq 0 ] && printf '%s' "$out" | grep -q '拒绝备份'; then
  ok "缺 config.json → 拒绝出包（rc=$rc），backups/ 里 0 个残包"
else
  no "S14 失败 rc=$rc leftovers=$leftovers（留下了含凭证的残包）"
fi
# 正向：完整时出包，权限必须 600
printf '{"api_key":"k","listen":"127.0.0.1:%s"}\n' "$TW2API_PORT" > "$SB14/config/config.json"
( cd "$SB14" && bash scripts/backup.sh ) >/dev/null 2>&1; rc=$?
pkg="$(ls -1t "$SB14"/backups/trae-pool-*.tar.gz 2>/dev/null | head -1)"
mode="$(stat -c '%a' "$pkg" 2>/dev/null || stat -f '%Lp' "$pkg" 2>/dev/null || echo '')"
if [ "$rc" -eq 0 ] && [ -n "$pkg" ] && [ "$mode" = "600" ] \
   && tar tzf "$pkg" 2>/dev/null | grep -q 'auths/trae-440287232.json'; then
  ok "完整时出包成功，权限 600，含真实凭证"
else
  no "S14 正向失败 rc=$rc mode=$mode"
fi

# ---------------------------------------------------------------- S15
hdr "S15 场景矩阵没碰真实 systemd unit 目录"
REAL_UNIT_AFTER="$(unit_fingerprint)"
if [ "$REAL_UNIT_BEFORE" = "$REAL_UNIT_AFTER" ]; then
  ok "真实 unit（$REAL_UNIT）跑前跑后一致：$REAL_UNIT_AFTER"
else
  no "S15 失败：真实 unit 被改动 before=$REAL_UNIT_BEFORE after=$REAL_UNIT_AFTER"
fi

# ---------------------------------------------------------------- 汇总
echo
printf '\033[1m场景结果：%d 通过 / %d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '失败项：\n'; printf '  - %s\n' "${FAILED_NAMES[@]}"
  exit 1
fi
exit 0
