#!/usr/bin/env bash
# 把本机 7864 暴露到 tailnet（HTTPS），不开放任何公网端口。
set -euo pipefail

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

command -v tailscale >/dev/null 2>&1 || die "没装 tailscale：curl -fsSL https://tailscale.com/install.sh | sh"
tailscale status >/dev/null 2>&1 || die "tailscale 未登录：sudo tailscale up"

# 确认服务只监听回环
if ss -ltn 2>/dev/null | grep -qE '(^|[[:space:]])(0\.0\.0\.0|\*|\[::\]):7864'; then
  die "7864 正在监听公网地址，先改 docker-compose.yml 的 ports 为 127.0.0.1:7864:7864"
fi

# tailscale serve 的参数在不同版本间变过，这里探测
if tailscale serve --bg http://127.0.0.1:7864 >/dev/null 2>&1; then
  :
elif tailscale serve --bg 7864 >/dev/null 2>&1; then
  :
else
  die "tailscale serve 失败，检查 'sudo tailscale serve --help' 的用法"
fi

say "已挂到 tailnet"
tailscale serve status || true

# 取本机 tailnet 域名。优先 jq（准确），没有 jq 时退回 sed（可能取到 peer 的域名，仅影响展示）。
if command -v jq >/dev/null 2>&1; then
  HOST="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
else
  HOST="$(tailscale status --json 2>/dev/null | sed -n 's/.*"DNSName":"\([^"]*\)".*/\1/p' | head -1 | sed 's/\.$//')"
fi
cat <<EOF

────────────────────────────────────────────
 访问地址（仅 tailnet 成员可达，公网不可达）

   面板:  https://${HOST:-<主机名>.ts.net}/
   API :  https://${HOST:-<主机名>.ts.net}/v1

 给同事发：让他们装 tailscale 客户端、加入同一个 tailnet，
 然后在客户端里填上面的 Base URL + 你发的 api_key。

 注意：不要执行 \`tailscale funnel\`，那会把服务暴露到公网。
────────────────────────────────────────────
EOF

warn "tailnet 内所有人默认都能访问该端口；如需按人限制，用 tailscale ACL 收紧到指定用户/设备。"
