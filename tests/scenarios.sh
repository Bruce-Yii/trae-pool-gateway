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
  for p in "${SERVICE_PIDS[@]:-}"; do kill "$p" 2>/dev/null || true; done
  pkill -f "traescene\..*/config/config.json" 2>/dev/null || true   # 只杀沙箱里的进程
  if [ "$KEEP" -eq 0 ]; then
    for d in "${SANDBOXES[@]:-}"; do rm -rf "$d"; done
  else
    printf '\n保留沙箱：\n'; printf '  %s\n' "${SANDBOXES[@]:-}"
  fi
}
trap cleanup_all EXIT

new_sandbox() {
  local d
  d="$(mktemp -d /tmp/traescene.XXXXXX)"
  cp -a "$REPO_ROOT/." "$d/"
  rm -rf "$d/auths" "$d/data" "$d/app" "$d/backups" "$d/.env" "$d/config/config.json"
  chmod +x "$d"/scripts/*.sh "$d"/scripts/hooks/* "$d"/tests/*.sh 2>/dev/null || true
  SANDBOXES+=("$d")
  printf '%s' "$d"
}

kill_service() {
  # 只杀沙箱内的进程：-x tw2api 会连生产实例一起杀掉（2026-12-03 实际事故）
  pkill -f "traescene\..*/config/config.json" 2>/dev/null || true
  sleep 0.5
}

http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" 2>/dev/null || true; }
post_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 -X POST "$1" 2>/dev/null || true; }

# 公共环境：缩短等待，避免沙箱太慢
export HEALTH_WAIT_SECONDS=8

# ---------------------------------------------------------------- S1
hdr "S1 全新安装（无 systemd 权限 → nohup 降级）"
SB="$(new_sandbox)"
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
SB4="$(new_sandbox)"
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
SB5="$(new_sandbox)"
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
SB6="$(new_sandbox)"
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
SB7="$(new_sandbox)"
mkdir -p "$SB7/auths"
printf '{"userId":"demo"}\n' > "$SB7/auths/demo.json"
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
SB9="$(new_sandbox)"
(cd "$SB9" && bash scripts/install.sh --no-shim >/dev/null 2>&1) || true
kill_service
jq '.listen = "0.0.0.0:" + ($ENV.TW2API_PORT // "7899")' "$SB9/config/config.json" > "$SB9/tmp.json" && mv "$SB9/tmp.json" "$SB9/config/config.json"
out="$(cd "$SB9" && bash scripts/pool-guard.sh 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '必须 127.0.0.1'; then
  ok "pool-guard 拒绝全网卡监听"
else
  no "S9 失败 rc=$rc"
fi

# ---------------------------------------------------------------- 汇总
echo
printf '\033[1m场景结果：%d 通过 / %d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '失败项：\n'; printf '  - %s\n' "${FAILED_NAMES[@]}"
  exit 1
fi
exit 0
