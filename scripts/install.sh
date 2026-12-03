#!/usr/bin/env bash
# 安装并启动号池网关（上游 release 二进制 + systemd）。
#
# 为什么用二进制而不是容器镜像：上游的 GHCR 包匿名拉不到（manifest unknown，已实测），
# 而 GitHub Release 提供了带 checksums.txt 的 linux/arm64 二进制。用官方发布的产物，
# 并且逐字节校验哈希（哈希钉在 upstream.lock，不依赖下载时的网络结果）。
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

UPSTREAM_REPO="misakano7545/traework2api-panel"

# 可测试性：场景测试会重定向这些路径，生产环境用默认值
UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
PORT="${TW2API_PORT:-7864}"          # 网关端口（参数化：场景测试用独立端口）
SHIM_PORT="${TW2API_SHIM_PORT:-7865}" # 注入壳端口
PANEL_PORT="${TW2API_PANEL_PORT:-7866}" # 面板代理端口（/panel 积分→元 + /cost 看板）
WANT_SHIM=1                           # --no-shim 跳过（个人号不需要）
FORCE=0
for a in "$@"; do
  [ "$a" = "--no-shim" ] && WANT_SHIM=0
  [ "$a" = "--force" ] && FORCE=1
done
SYSTEMD_MARKER="${SYSTEMD_MARKER:-/run/systemd/system}"
HEALTH_WAIT="${HEALTH_WAIT_SECONDS:-30}"

# ---------- 依赖 ----------
for c in curl jq openssl tar; do
  command -v "$c" >/dev/null 2>&1 || die "缺少 $c（macOS: brew install $c）"
done
if command -v sha256sum >/dev/null 2>&1; then
  SHA256="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  SHA256="shasum -a 256"   # macOS 自带，没有 sha256sum
else
  die "缺少 sha256 工具（sha256sum 或 shasum）"
fi

# ---------- 平台与架构 ----------
OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "不支持的架构：$(uname -m)（只支持 amd64 / arm64）" ;;
esac
case "$OS" in
  linux|darwin) ;;
  *) die "不支持的系统：$OS（支持 linux / darwin）" ;;
esac

# macOS 的 launchd 服务装在当前用户的 ~/Library/LaunchAgents，域是 gui/$UID（只对登录用户存在）。
# 用 sudo 跑会写成 root 的 gui/0（不存在）+ plist 落在 /var/root，报错完全看不出根因。
if [ "$OS" = "darwin" ] && [ "$(id -u)" -eq 0 ]; then
  die "macOS 不要用 sudo 跑：launchd 是用户级服务，装在 ~/Library/LaunchAgents。
     改用自己的账号执行：./scripts/install.sh"
fi

# ---------- 版本与哈希（来自 lock，不信任下载结果） ----------
[ -f .env ] || { cp .env.example .env; say "已生成 .env"; }
VERSION="$(grep -E '^TW2API_VERSION=' .env | head -1 | cut -d= -f2 | tr -d '"'\''' | tr -d ' ')"
[ -n "$VERSION" ] || die ".env 里没有 TW2API_VERSION"
[ "$VERSION" = "latest" ] && die "TW2API_VERSION 不能是 latest"
[ -f upstream.lock ] || die "缺少 upstream.lock"
say "上游版本：$VERSION  架构：$ARCH"
if [ "$OS" = "linux" ]; then
  WANT_SHA="$(jq -r --arg k "linux-$ARCH" '.release[$k] // empty' upstream.lock)"
  [ -n "$WANT_SHA" ] || die "upstream.lock 里没有 linux-$ARCH 的哈希，先跑 scripts/upstream-sync.sh --write"
  say "期望哈希：$WANT_SHA"
else
  # macOS 没有官方产物可校验：安装物的可信度来自「源码构建自钉死的 tag」，
  # 由 reuse-guard 第 9 条的 darwin 分支核对（build 源 + 磁盘二进制自洽）。
  WANT_SHA=""
  say "macOS：不走 release 哈希（上游未发 darwin 包，安装物由源码构建决定）"
fi

# ---------- 目录 ----------
mkdir -p auths data config backups app
chmod 700 auths data backups 2>/dev/null || true

# ---------- 取二进制 ----------
if [ "$OS" = "darwin" ]; then
  # 上游只发 linux/windows 包，macOS 走源码编译（纯 Go，无 cgo）
  say "macOS：从源码构建（上游未发 darwin 包）"
  bash scripts/build-from-source.sh || die "源码构建失败"
  STARTED_FROM="source-build"
else
PKG="traework2api-panel-${VERSION}-linux-${ARCH}.tar.gz"
BASE="https://github.com/${UPSTREAM_REPO}/releases/download/${VERSION}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
say "下载 $PKG"
curl -fsSL --max-time 180 -o "$TMP/$PKG" "$BASE/$PKG" \
  || die "下载失败：$BASE/$PKG（版本不存在或网络不通）"

GOT_SHA="$($SHA256 "$TMP/$PKG" | cut -d' ' -f1)"
if [ "$GOT_SHA" != "$WANT_SHA" ]; then
  rm -f "$TMP/$PKG"
  die "哈希不匹配！
     期望（upstream.lock）：$WANT_SHA
     实际（下载得到）   ：$GOT_SHA
     上游可能重发了这个 release：核对后跑 scripts/upstream-sync.sh --write 更新锁"
fi
say "哈希校验通过（安装包 $GOT_SHA）"
# STARTED_FROM 必须在**写 installed.json 之前**就定下来：它要写进 source 字段。
# 原来只在 darwin 分支赋值、在 release 分支末尾（写完之后）才赋值，于是 release 路径上
# 第 128 行 `--arg from "$STARTED_FROM"` 触发 `set -u` 的 unbound variable，
# install.sh 每次都在解包后当场退出 —— 后面所有分支（含 nohup 降级、注入壳、
# install-mode.json、收尾打印）一次都没被执行过。
STARTED_FROM="release"

say "解包到 app/"
tar xzf "$TMP/$PKG" -C app/ || die "解包失败（磁盘满？）：$TMP/$PKG"
chmod +x app/tw2api 2>/dev/null || true
[ -x app/tw2api ] || die "解包后没有可执行的 app/tw2api"

# 关键顺序：先落盘、再对**磁盘上的二进制**现算哈希、校验通过，最后才写 installed.json。
# 原来这三步的顺序是反的（先写 installed.json，再解包），后果是：
#   - 解包失败 / 磁盘满 / chmod 失败时，installed.json 已经记着"新哈希"，
#     而 app/tw2api 还是旧文件；
#   - reuse-guard 第 9 条拿 installed.json 去比磁盘二进制 → 反而**校验通过**（假绿）。
# installed.json 记的必须是"现在磁盘上这个二进制"的哈希，不是"我下载时算的哈希"。
ACTUAL_SHA="$($SHA256 app/tw2api | cut -d' ' -f1)"
[ -n "$ACTUAL_SHA" ] || die "算不出 app/tw2api 的 sha256"
jq -n --arg sha "$ACTUAL_SHA" --arg ver "$VERSION" --arg arch "$ARCH" \
      --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg from "$STARTED_FROM" \
      --arg archive "$GOT_SHA" \
      '{sha256:$sha, version:$ver, arch:$arch, source:$from, archiveSha256:$archive, verifiedAt:$at}' \
  > data/installed.json || die "写 data/installed.json 失败"
say "已安装二进制哈希：$ACTUAL_SHA"
fi

# ---------- 配置：上游 example + 策略补丁 ----------
# 输入固定是 app/config.example.json：上游 schema 的唯一真相。
#   Linux  ：release tar 包自带（app/ 是解包目录）
#   macOS  ：scripts/build-from-source.sh 从源码树搬出来
# 缺了就是安装流程坏了，要在这里当场说清楚，不能等 jq 报 "Could not open file" 再留下一个
# 0 字节的 config.json —— 那个文件会被下一次运行当成"配置已存在"保留下来，坏得更隐蔽。
EXAMPLE="app/config.example.json"
if [ ! -s "$EXAMPLE" ]; then
  die "缺少 $EXAMPLE（上游配置模板）
     Linux：release 包解包不完整，重跑 scripts/install.sh
     macOS：源码构建没带出模板，重跑 scripts/build-from-source.sh"
fi

gen_config() {
  local tmp="config/.config.json.$$"
  [ -f "$EXAMPLE" ] || die "缺少 $EXAMPLE"
  API_KEY="$(openssl rand -hex 24)"
  # 先写临时文件再原子替换：jq 中途失败不会留下半截文件，也不会破坏已有配置
  jq --arg api_key "$API_KEY" --arg port "$PORT" -f config/policy.jq "$EXAMPLE" > "$tmp" \
    || { rm -f "$tmp"; die "策略补丁失败（上游 schema 变了？跑 scripts/upstream-sync.sh）"; }
  # 空产物也算失败：jq 有时能"成功"退出但写出 0 字节（管道被截断、磁盘满），
  # 那种文件一旦落到 config/config.json，下一次运行就会把它当成"配置已存在"。
  [ -s "$tmp" ] && jq -e . "$tmp" >/dev/null 2>&1 \
    || { rm -f "$tmp"; die "策略补丁产物为空或不是合法 JSON，已丢弃（未覆盖 config/config.json）"; }
  # 覆盖前留底：--force 的语义是"换新 Key"，不是"删旧 Key"。
  # 原实现直接覆盖，一旦新 Key 没用上（客户端还配着旧的），旧 Key 就再也找不回来了。
  if [ -f config/config.json ]; then
    local bak="config/config.json.bak-$(date +%Y%m%d-%H%M%S)"
    cp -p config/config.json "$bak" 2>/dev/null && say "旧配置已备份：$bak" || warn "旧配置备份失败（继续）"
  fi
  mv "$tmp" config/config.json
  chmod 600 config/config.json 2>/dev/null || true
  # DrvFs / 9p 上 chmod 是静默失效的（返回 0 但权限不变），这里复核一次并明说。
  local mode
  mode="$(stat -c '%a' config/config.json 2>/dev/null || stat -f '%Lp' config/config.json 2>/dev/null || echo '')"
  case "$mode" in
    600) ;;
    "") warn "无法读取 config/config.json 权限位（stat 不可用）" ;;
    *)  warn "config/config.json 权限是 $mode 而不是 600 —— 多半是 DrvFs/9p 挂载（WSL 下的 /mnt/*），
       chmod 在那里静默失效，真实保护靠 Windows ACL。要真正 600：把仓库放到 WSL 原生文件系统（如 ~/）" ;;
  esac
}

# 判据：文件存在 **且** 非空 **且** 是合法 JSON **且** 有非空 api_key。
# 只判 `-f` 会被 0 字节残留永久挡住（原缺陷）；只判 JSON 合法会保留一个 api_key 为空
# 的配置，那种配置等于不鉴权，pool-guard 会拒，但会拒在"已经把它当成好的"之后。
config_ok() {
  [ -s config/config.json ] || return 1
  jq -e . config/config.json >/dev/null 2>&1 || return 1
  [ -n "$(jq -r '.api_key // ""' config/config.json 2>/dev/null)" ]
}

if config_ok; then
  say "config/config.json 已存在，保留（重建加 --force）"
  if [ "$FORCE" -eq 1 ]; then
    gen_config
    say "已按 --force 重新生成配置（旧 api_key 失效，旧文件已备份）"
  fi
else
  if [ -e config/config.json ]; then
    if [ ! -s config/config.json ]; then
      warn "config/config.json 是 0 字节（上次安装中途失败留下的），重新生成"
    elif ! jq -e . config/config.json >/dev/null 2>&1; then
      warn "config/config.json 不是合法 JSON（上次安装中途失败留下的），重新生成"
    else
      warn "config/config.json 的 api_key 为空（等于不鉴权），重新生成"
    fi
    # 坏文件改名留证，而不是让下一次运行继续把它当成"已存在"
    BADCFG="config/config.json.broken-$(date +%Y%m%d-%H%M%S)"
    mv config/config.json "$BADCFG" 2>/dev/null && warn "坏配置已保留为：$BADCFG（不是删除）"
  fi
  gen_config
  say "已生成 config/config.json"
fi

# ---------- 硬闸 ----------
bash scripts/reuse-guard.sh || die "复用纪律校验不通过，拒绝启动"
bash scripts/pool-guard.sh  || die "策略校验不通过，拒绝启动"

# ---------- 启动 ----------
INSTALL_DIR="$(pwd)"
case "$INSTALL_DIR" in
  /tmp/*) warn "安装目录在 /tmp 下：重启会丢，且不适合长期运行。正式环境请放到 /opt 或家目录" ;;
esac
RUN_USER="${SUDO_USER:-$(id -un)}"
RUN_GROUP="$(id -gn "$RUN_USER" 2>/dev/null || id -gn)"

# 判定能否装系统服务：有 systemd + 有 root 或免密 sudo
SUDO=""
CAN_SYSTEMD=0
if [ "$OS" = "darwin" ]; then
  :   # macOS 走 launchd，不探测 systemd
elif command -v systemctl >/dev/null 2>&1 && [ -d "$SYSTEMD_MARKER" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    CAN_SYSTEMD=1
  elif [ "$UNIT_DIR" != "/etc/systemd/system" ]; then
    CAN_SYSTEMD=1   # 场景测试重定向了 unit 目录，无需 root
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    CAN_SYSTEMD=1; SUDO="sudo"
  else
    warn "本机有 systemd，但当前用户没有免密 sudo，无法安装系统服务"
  fi
else
  warn "本机没有 systemd（容器 / WSL 未开 systemd？）"
fi

if [ "$OS" = "darwin" ]; then
  say "安装 launchd 服务（macOS）"
  PLIST_DIR="$HOME/Library/LaunchAgents"
  mkdir -p "$PLIST_DIR"
  sed -e "s#__DIR__#${INSTALL_DIR}#g" -e "s#__USER__#${RUN_USER}#g" \
      deploy/com.trae.pool-gateway.plist.example > "$PLIST_DIR/com.trae.pool-gateway.plist"
  launchctl bootout "gui/$(id -u)/com.trae.pool-gateway" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST_DIR/com.trae.pool-gateway.plist" \
    || die "launchctl bootstrap 失败（plist: ~/Library/LaunchAgents/com.trae.pool-gateway.plist）
     常见原因：① 在 SSH / 非桌面会话里跑（gui/$(id -u) 域不存在，报 Bootstrap failed: 5）
               ② plist 不是合法 XML：python3 -c 'import plistlib;plistlib.load(open(\"$PLIST_DIR/com.trae.pool-gateway.plist\",\"rb\"))'
               ③ 旧服务还占着 Label：launchctl bootout gui/$(id -u)/com.trae.pool-gateway 后重试"
  launchctl enable "gui/$(id -u)/com.trae.pool-gateway" 2>/dev/null || true
  STARTED_BY="launchd (com.trae.pool-gateway)"

  if [ "$WANT_SHIM" -eq 1 ]; then
    # plist 里必须写绝对路径。macOS 的 /usr/bin/python3 是 Xcode CLT 的入口，CLT 没装时不存在，
    # 那就装上一个 KeepAlive 空转的服务（bootstrap 不报错、进程起不来），所以先探测。
    SHIM_PY="$(command -v python3 2>/dev/null || true)"
    if [ -z "$SHIM_PY" ]; then
      warn "没有 python3，跳过注入壳（个人号不需要；企业号请 brew install python3 后重跑 install.sh）"
      WANT_SHIM=0
    fi
  fi
  if [ "$WANT_SHIM" -eq 1 ]; then
    say "安装注入壳 launchd 服务（企业网关 session_id 必需）"
    cat <<PLIST > "$PLIST_DIR/com.trae.tenant-shim.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.trae.tenant-shim</string>
  <key>ProgramArguments</key>
  <array>
    <string>${SHIM_PY}</string>
    <string>${INSTALL_DIR}/scripts/tenant-shim.py</string>
  </array>
  <key>WorkingDirectory</key><string>${INSTALL_DIR}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>TW2API_PORT</key><string>${PORT}</string>
    <key>TW2API_SHIM_PORT</key><string>${SHIM_PORT}</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>${INSTALL_DIR}/data/tenant-shim.log</string>
  <key>StandardErrorPath</key><string>${INSTALL_DIR}/data/tenant-shim.log</string>
</dict>
</plist>
PLIST
    launchctl bootout "gui/$(id -u)/com.trae.tenant-shim" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST_DIR/com.trae.tenant-shim.plist" 2>/dev/null \
      || warn "注入壳 launchctl bootstrap 失败（个人号可忽略）"
    STARTED_BY="$STARTED_BY + com.trae.tenant-shim"
  fi
elif [ "$CAN_SYSTEMD" -eq 1 ]; then
  say "安装 systemd 服务"
  sed -e "s#__DIR__#${INSTALL_DIR}#g" \
      -e "s#__USER__#${RUN_USER}#g" \
      -e "s#__GROUP__#${RUN_GROUP}#g" \
      deploy/trae-pool-gateway.service \
    | $SUDO tee "$UNIT_DIR/trae-pool-gateway.service" >/dev/null
  $SUDO chown -R "$RUN_USER:$RUN_GROUP" auths data config backups app 2>/dev/null || true
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now trae-pool-gateway
  STARTED_BY="systemd"

  if [ "$WANT_SHIM" -eq 1 ]; then
    if ! command -v python3 >/dev/null 2>&1; then
      warn "没有 python3，跳过注入壳（个人号不需要；企业号必须装 python3 后重跑）"
    else
      say "安装注入壳 systemd 服务（企业网关 session_id 必需）"
      cat <<UNIT | $SUDO tee "$UNIT_DIR/trae-tenant-shim.service" >/dev/null
[Unit]
Description=Trae enterprise gateway session_id shim
After=trae-pool-gateway.service
Requires=trae-pool-gateway.service

[Service]
Type=simple
User=${RUN_USER}
WorkingDirectory=${INSTALL_DIR}
Environment=TW2API_PORT=${PORT}
Environment=TW2API_SHIM_PORT=${SHIM_PORT}
ExecStart=/usr/bin/env python3 ${INSTALL_DIR}/scripts/tenant-shim.py
Restart=always
RestartSec=5
StandardOutput=append:${INSTALL_DIR}/data/tenant-shim.log
StandardError=append:${INSTALL_DIR}/data/tenant-shim.log

[Install]
WantedBy=multi-user.target
UNIT
      $SUDO systemctl daemon-reload
      $SUDO systemctl enable --now trae-tenant-shim
      STARTED_BY="$STARTED_BY + trae-tenant-shim"
    fi
  fi
else
  warn "降级为 nohup 前台进程：仅用于验证，重启不自动恢复、不随开机启动"
  warn "要正式常驻，请用 root 或免密 sudo 重新执行：sudo ./scripts/install.sh"
  chown -R "$RUN_USER:$RUN_GROUP" auths data config backups app 2>/dev/null || true
  if [ -f data/tw2api.pid ] && kill -0 "$(cat data/tw2api.pid)" 2>/dev/null; then
    kill "$(cat data/tw2api.pid)" || true
    sleep 1
  fi
  # 绝对路径是刻意的：场景矩阵靠 cmdline 里的沙箱路径（/tmp/traescene.*）精确杀进程，
  # 用相对路径的话沙箱里的进程根本匹配不上，会残留到测试结束之后。
  setsid nohup "$INSTALL_DIR/app/tw2api" -config "$INSTALL_DIR/config/config.json" \
    > "$INSTALL_DIR/data/tw2api.log" 2>&1 < /dev/null &
  echo $! > data/tw2api.pid
  STARTED_BY="nohup (pid $(cat data/tw2api.pid))"

  # 注入壳：企业号客户端实际连的是 7865，降级分支原来**完全没起它**，
  # 但收尾照旧打印"客户端入口 7865" —— 用户照那个地址配客户端，连接被拒，
  # 而 docs/11 的排障表会把人引向"WSL localhost 转发失效"，方向全错。
  # 现在降级分支也起注入壳；起不来就明确说"只有 7864 可用"。
  SHIM_UP=0
  if [ "$WANT_SHIM" -eq 1 ]; then
    if ! command -v python3 >/dev/null 2>&1; then
      warn "没有 python3，跳过注入壳：本次只有 7864 可用（企业号会 4001）"
      WANT_SHIM=0
    else
      if [ -f data/tenant-shim.pid ] && kill -0 "$(cat data/tenant-shim.pid)" 2>/dev/null; then
        kill "$(cat data/tenant-shim.pid)" || true
        sleep 1
      fi
      TW2API_PORT="$PORT" TW2API_SHIM_PORT="$SHIM_PORT" \
        setsid nohup python3 "$INSTALL_DIR/scripts/tenant-shim.py" \
        >> "$INSTALL_DIR/data/tenant-shim.log" 2>&1 < /dev/null &
      echo $! > data/tenant-shim.pid
      STARTED_BY="$STARTED_BY + tenant-shim(pid $(cat data/tenant-shim.pid))"
    fi
  fi
fi
say "已启动：$STARTED_BY"

# 把"这次装了什么"落盘，给 healthcheck 判轻重用：
#   wantShim=0（--no-shim，个人号）→ 7865 没起是**预期**，healthcheck 只 warn；
#   没有这个文件（老安装 / 手工部署）→ 按企业号池处理，7865 没起就是 bad。
# 不写这个文件，--no-shim 的机器会永久自检失败，等于把一条真实告警变成噪音。
jq -n --arg mode "$STARTED_BY" --argjson wantShim "$WANT_SHIM" \
      --arg port "$PORT" --arg shim "$SHIM_PORT" --arg panel "$PANEL_PORT" \
      --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{startedBy:$mode, wantShim:($wantShim==1), ports:{gateway:$port, shim:$shim, panel:$panel}, installedAt:$at}' \
  > data/install-mode.json 2>/dev/null || warn "写 data/install-mode.json 失败（healthcheck 会按企业号池判 7865）"

# ---------- 等就绪 ----------
say "等待 /healthz"
for i in $(seq 1 "$HEALTH_WAIT"); do
  if curl -fsS --max-time 2 "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1; then
    say "服务已就绪"
    break
  fi
  [ "$i" -eq "$HEALTH_WAIT" ] && {
    if [ "$STARTED_BY" = "systemd" ]; then journalctl -u trae-pool-gateway -n 40 --no-pager
    else tail -40 data/tw2api.log; fi
    die "${HEALTH_WAIT} 秒内 /healthz 未就绪"
  }
  sleep 1
done

KEY="$(jq -r '.api_key' config/config.json)"

# 注入壳是否真的起来了：判据是 /healthz，不是"我调过启动命令"。
# 打印段原来无条件写"客户端入口 7865"，而 nohup 降级分支根本不启注入壳 ——
# 承诺一个没在监听的端口，用户只能自己去撞。
SHIM_OK=0
if [ "$WANT_SHIM" -eq 1 ]; then
  for _i in $(seq 1 10); do
    if curl -fsS --max-time 2 "http://127.0.0.1:${SHIM_PORT}/healthz" >/dev/null 2>&1; then
      SHIM_OK=1; break
    fi
    sleep 1
  done
fi
if [ "$WANT_SHIM" -eq 1 ] && [ "$SHIM_OK" -eq 0 ]; then
  warn "注入壳 ${SHIM_PORT} 未就绪（日志：data/tenant-shim.log）—— 本次只有 ${PORT} 可用，企业号会 4001"
fi

if [ "$SHIM_OK" -eq 1 ]; then
  ENTRY_LINE="客户端入口(企业号)  ：http://127.0.0.1:${SHIM_PORT}/v1"
else
  ENTRY_LINE="客户端入口          ：http://127.0.0.1:${PORT}/v1   ← 只有这个可用，${SHIM_PORT} 没起"
fi

cat <<EOF

────────────────────────────────────────────
 下一步
────────────────────────────────────────────
 面板（仅本机/tailnet）：http://127.0.0.1:${PORT}/panel/
 网关本体            ：http://127.0.0.1:${PORT}/v1
 ${ENTRY_LINE}
 API Key             ：${KEY}

 1. 暴露到 tailnet（不开公网端口）：
      sudo ./scripts/expose-tailnet.sh

 2. 加号：浏览器开面板 → 添加账号 → OAuth 粘贴回调（一个一个加）

 3. 自检：
      ./scripts/healthcheck.sh

 安装目录：${INSTALL_DIR}
 二进制  ：app/tw2api（$VERSION，sha256 已校验）
 服务   ：$STARTED_BY
────────────────────────────────────────────
EOF
