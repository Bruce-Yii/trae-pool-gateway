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
say "哈希校验通过"
# 把"实际校验通过的哈希"落盘，reuse-guard 会用它对账
jq -n --arg sha "$GOT_SHA" --arg ver "$VERSION" --arg arch "$ARCH" \
      --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{sha256:$sha, version:$ver, arch:$arch, verifiedAt:$at}' > data/installed.json

say "解包到 app/"
tar xzf "$TMP/$PKG" -C app/
chmod +x app/tw2api
[ -x app/tw2api ] || die "解包后没有 app/tw2api"
STARTED_FROM="release"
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
  mv "$tmp" config/config.json
  chmod 600 config/config.json
}

if [ -s config/config.json ] && jq -e . config/config.json >/dev/null 2>&1; then
  say "config/config.json 已存在，保留（重建加 --force）"
  if [ "$FORCE" -eq 1 ]; then
    gen_config
    say "已按 --force 重新生成配置（旧 api_key 失效）"
  fi
else
  if [ -f config/config.json ]; then
    warn "config/config.json 为空或不是合法 JSON（上次安装中途失败留下的），重新生成"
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
  nohup ./app/tw2api -config "$INSTALL_DIR/config/config.json" > data/tw2api.log 2>&1 &
  echo $! > data/tw2api.pid
  STARTED_BY="nohup (pid $(cat data/tw2api.pid))"
fi
say "已启动：$STARTED_BY"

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
cat <<EOF

────────────────────────────────────────────
 下一步
────────────────────────────────────────────
 面板（仅本机/tailnet）：http://127.0.0.1:${PORT}/panel/
 网关本体            ：http://127.0.0.1:${PORT}/v1
 客户端入口(企业号)  ：http://127.0.0.1:${SHIM_PORT}/v1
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
