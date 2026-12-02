#!/usr/bin/env bash
# 防火墙加固：封掉公网入站，只放行 SSH 和 tailscale0。
# 顺序很重要：先放行 SSH，再开 deny，否则会把自己锁在外面。
set -euo pipefail

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# 1) 审计：7864 是否被发布到公网
say "检查 7864 监听地址"
if ss -ltn 2>/dev/null | grep -E ':(7864)[[:space:]]' | grep -qE '(0\.0\.0\.0|\*|\[::\])'; then
  die "7864 监听在公网地址！先改 docker-compose.yml：ports 用 127.0.0.1:7864:7864"
fi
ss -ltn 2>/dev/null | grep -E ':7864' || warn "没看到 7864 在监听，服务可能没起"

# 2) ufw
if command -v ufw >/dev/null 2>&1; then
  say "配置 ufw"
  ufw allow OpenSSH
  ufw allow in on tailscale0
  ufw default deny incoming
  ufw default allow outgoing
  ufw --force enable
  ufw status verbose
  cat <<'EOF'

 说明：
 - tailscale0 全放行 = tailnet 内任意成员可访问本机所有端口。
   要按人/按设备收窄，去 tailnet ACL 配，别在这里写死。
 - 云服务器上如果还有安全组，记得同步把入站只留 SSH。
EOF
else
  warn "没装 ufw。Debian/Ubuntu: apt install ufw"
  warn "其它系统请自行等价放行：SSH + tailscale0，其余入站全拒"
fi

# 3) 复核
say "复核：对外监听端口"
ss -ltn 2>/dev/null | awk 'NR>1{print $4}' | sort -u
