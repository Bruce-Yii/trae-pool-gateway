#!/usr/bin/env bash
# 初始化并启动号池网关。
#
# 把上游当 SDK：
#   - 配置以上游发布的 config.example.json 为唯一真相，config/policy.jq 只打策略补丁
#   - 镜像拉下来后钉成 @sha256: 不可变引用（tag 可被重指，digest 不能）
#   - 启动前强制过 reuse-guard（复用纪律）+ pool-guard（策略）
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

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
$DC version >/dev/null 2>&1 || die "需要 docker compose v2"

# --- 环境文件 ---
[ -f .env ] || { cp .env.example .env; say "已生成 .env（来自 .env.example）"; }
IMAGE_REF="$(grep -E '^TW2API_IMAGE=' .env | cut -d= -f2-)"
[ -n "$IMAGE_REF" ] || die ".env 里没有 TW2API_IMAGE"
say "上游镜像引用：$IMAGE_REF"

# --- 目录 ---
mkdir -p auths data backups config
chmod 700 auths data backups 2>/dev/null || true

# --- 配置：上游 example + policy 补丁 ---
if [ -f config/config.json ] && [ "$FORCE" -ne 1 ]; then
  say "config/config.json 已存在，跳过生成（重建加 --force）"
else
  API_KEY="$(openssl rand -hex 24)"
  RAW_URL="https://raw.githubusercontent.com/${UPSTREAM_REPO}/${IMAGE_REF##*:}/config.example.json"
  say "拉取上游配置模板：$RAW_URL"
  curl -fsSL --max-time 30 "$RAW_URL" -o /tmp/tw2api.config.example.json \
    || die "拉不到上游配置模板，检查网络或 .env 的版本"
  jq --arg api_key "$API_KEY" -f config/policy.jq /tmp/tw2api.config.example.json > config/config.json \
    || die "策略补丁应用失败（上游 schema 变了？跑 scripts/upstream-sync.sh）"
  rm -f /tmp/tw2api.config.example.json
  chmod 600 config/config.json
  say "已生成 config/config.json（上游模板 + 策略补丁 + 随机 api_key）"
fi
chmod 600 config/config.json

# --- 拉镜像并钉 digest ---
say "拉取镜像"
$DC pull
if printf '%s' "$IMAGE_REF" | grep -q '@sha256:'; then
  say "已是 digest 形式，无需改动"
else
  DIGEST="$(docker inspect --format '{{index .RepoDigests 0}}' "$IMAGE_REF" 2>/dev/null | sed 's/.*@//')"
  if [ -n "$DIGEST" ] && [ "$DIGEST" != "<no value>" ]; then
    NEW_REF="${IMAGE_REF%%@*}@${DIGEST}"
    sed -E "s#^TW2API_IMAGE=.*#TW2API_IMAGE=${NEW_REF}#" .env > .env.tmp && mv .env.tmp .env
    say "已钉 digest：$DIGEST"
    IMAGE_REF="$NEW_REF"
  else
    warn "拿不到 digest，继续用 tag（不推荐：tag 可被上游重指）"
  fi
fi

# --- 硬闸：复用纪律 + 策略 ---
./scripts/reuse-guard.sh || die "复用纪律校验不通过，拒绝启动"
./scripts/pool-guard.sh  || die "策略校验不通过，拒绝启动"

# --- 启动 ---
say "启动容器"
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
      面板 → 添加账号 → OAuth 粘贴回调
      远程时用 SSH 隧道：ssh -L 7864:127.0.0.1:7864 <这台机器>

 3. 客户端配置：
      Base URL : https://<主机名>.ts.net/v1
      API Key  : ${KEY}

 4. 自检：
      ./scripts/healthcheck.sh

 镜像指纹（已写入 .env）：
      ${IMAGE_REF}

 面板地址（仅本机/tailnet）：http://127.0.0.1:7864/
────────────────────────────────────────────
EOF
