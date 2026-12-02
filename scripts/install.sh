#!/usr/bin/env bash
# 初始化并启动号池网关。可重复执行：已有 config/config.json 时默认不覆盖。
set -euo pipefail
cd "$(dirname "$0")/.."

FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# --- 依赖 ---
command -v docker >/dev/null 2>&1 || die "没装 docker。Debian/Ubuntu: curl -fsSL https://get.docker.com | sh"
if docker info >/dev/null 2>&1; then
  DC="docker compose"
else
  warn "当前用户没有 docker 权限，改用 sudo"
  DC="sudo docker compose"
  sudo docker info >/dev/null 2>&1 || die "sudo docker 也不可用，先修 docker 再跑本脚本"
fi
$DC version >/dev/null 2>&1 || die "docker compose v2 不可用（需要 'docker compose' 子命令）"

# --- 目录 ---
mkdir -p auths data backups config
chmod 700 auths data backups

# --- 配置 ---
if [ -f config/config.json ] && [ "$FORCE" -ne 1 ]; then
  say "config/config.json 已存在，跳过生成（要重建加 --force，会覆盖并让旧 api_key 失效）"
else
  [ -f config/config.json.template ] || die "缺少 config/config.json.template"
  API_KEY="$(openssl rand -hex 24)"
  sed "s/__API_KEY__/${API_KEY}/" config/config.json.template > config/config.json
  chmod 600 config/config.json
  say "已生成 config/config.json，api_key 已写入（长度 48）"
fi
chmod 600 config/config.json

[ -f .env ] || { cp .env.example .env; say "已生成 .env（默认 TW2API_TAG=latest，建议改成具体版本号）"; }

# --- 校验策略 ---
if command -v jq >/dev/null 2>&1; then
  ./scripts/pool-guard.sh || die "策略校验不通过，先修再启动"
else
  warn "没装 jq，跳过 pool-guard（建议 apt install jq）"
fi

# --- 启动 ---
say "拉取镜像并启动"
$DC pull
$DC up -d

say "等待 /healthz"
for i in $(seq 1 30); do
  if curl -fsS http://127.0.0.1:7864/healthz >/dev/null 2>&1; then
    say "服务已就绪"
    break
  fi
  [ "$i" -eq 30 ] && { $DC logs --tail=40; die "30 秒内 /healthz 未就绪"; }
  sleep 1
done

KEY="$(grep -o '"api_key"[[:space:]]*:[[:space:]]*"[^"]*"' config/config.json | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
cat <<EOF

────────────────────────────────────────────
 下一步
────────────────────────────────────────────
 1. 组网并暴露到 tailnet（不开公网端口）：
      sudo ./scripts/expose-tailnet.sh

 2. 加号（一个一个加，别批量）：
      浏览器打开面板 → 添加账号 → 复制回调地址粘贴回来
      或者用 Tailscale 从自己电脑 SSH 隧道进去操作：
      ssh -L 7864:127.0.0.1:7864 <这台机器>

 3. 客户端配置：
      Base URL : https://<主机名>.ts.net/v1
      API Key  : ${KEY}

 4. 自检：
      ./scripts/healthcheck.sh

 面板地址（仅本机/tailnet）：http://127.0.0.1:7864/
────────────────────────────────────────────
EOF
