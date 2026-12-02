#!/usr/bin/env bash
# 初始化并启动号池网关。
#
# 把上游当 SDK：配置以上游发布的 config.example.json 为唯一真相，
# 用 config/policy.jq 打策略补丁；本脚本不维护配置 schema 副本。
set -euo pipefail
cd "$(dirname "$0")/.."

FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

UPSTREAM_REPO="misakano7545/traework2api-panel"

# --- 依赖 ---
for c in docker curl jq openssl; do
  command -v "$c" >/dev/null 2>&1 || die "缺少 $c"
done
if docker info >/dev/null 2>&1; then
  DC="docker compose"
else
  warn "当前用户没有 docker 权限，改用 sudo"
  DC="sudo docker compose"
  sudo docker info >/dev/null 2>&1 || die "sudo docker 也不可用"
fi
$DC version >/dev/null 2>&1 || die "需要 docker compose v2（'docker compose' 子命令）"

# --- 版本钉扎 ---
[ -f .env ] || cp .env.example .env
TAG="$(grep -E '^TW2API_TAG=' .env | head -1 | cut -d= -f2 | tr -d '"'\''' | tr -d ' ')"
TAG="${TAG:-latest}"
if [ "$TAG" = "latest" ]; then
  warn "TW2API_TAG=latest，上游随时可能变。建议在 .env 钉到具体 release（见 UPSTREAM.md）"
fi
say "上游版本：$TAG"

# --- 目录 ---
mkdir -p auths data backups config
chmod 700 auths data backups 2>/dev/null || true

# --- 配置（上游 example + policy 补丁） ---
if [ -f config/config.json ] && [ "$FORCE" -ne 1 ]; then
  say "config/config.json 已存在，跳过生成（重建加 --force，会让旧 api_key 失效）"
else
  API_KEY="$(openssl rand -hex 24)"
  RAW_URL="https://raw.githubusercontent.com/${UPSTREAM_REPO}/${TAG}/config.example.json"
  say "拉取上游配置模板：$RAW_URL"
  curl -fsSL --max-time 30 "$RAW_URL" -o /tmp/tw2api.config.example.json \
    || die "拉不到上游配置模板。检查网络，或把 .env 的 TW2API_TAG 改成一个存在的 release"
  jq --arg api_key "$API_KEY" -f config/policy.jq /tmp/tw2api.config.example.json > config/config.json \
    || die "策略补丁应用失败（多半是上游 schema 变了，跑 scripts/upstream-sync.sh 看差异）"
  rm -f /tmp/tw2api.config.example.json
  chmod 600 config/config.json
  say "已生成 config/config.json（上游模板 + 策略补丁 + 随机 api_key）"
fi
chmod 600 config/config.json

# --- 策略与复用纪律校验（不通过不启动） ---
./scripts/reuse-guard.sh || die "复用纪律校验不通过，先修（见上方 ✗ 项）"
./scripts/pool-guard.sh  || die "策略校验不通过，先修再启动"

# --- 启动 ---
say "拉取镜像并启动（$TAG）"
$DC pull
$DC up -d

say "等待 /healthz"
for i in $(seq 1 30); do
  if curl -fsS --max-time 2 http://127.0.0.1:7864/healthz >/dev/null 2>&1; then
    say "服务已就绪"
    break
  fi
  [ "$i" -eq 30 ] && { $DC logs --tail=40; die "30 秒内 /healthz 未就绪"; }
  sleep 1
done

KEY="$(jq -r '.api_key' config/config.json)"
cat <<EOF

────────────────────────────────────────────
 下一步
────────────────────────────────────────────
 1. 组网并暴露到 tailnet（不开公网端口）：
      sudo ./scripts/expose-tailnet.sh
    只在笔记本本机验证的话可以跳过这步。

 2. 加号（一个一个加，别批量）：
      浏览器打开面板 → 添加账号 → OAuth 粘贴回调
      远程时用 SSH 隧道：ssh -L 7864:127.0.0.1:7864 <这台机器>

 3. 客户端配置：
      Base URL : https://<主机名>.ts.net/v1
      API Key  : ${KEY}

 4. 自检：
      ./scripts/healthcheck.sh

 面板地址（仅本机/tailnet）：http://127.0.0.1:7864/
────────────────────────────────────────────
EOF
