#!/usr/bin/env bash
# 防火墙加固：封掉公网入站，只放行 SSH 和 tailscale0。
# 顺序很重要：先放行 SSH，再开 deny，否则会把自己锁在外面。
set -euo pipefail

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# 1) 审计：7864 是否被发布到公网
say "检查 7864 监听地址"
# macOS 没有 ss/ufw：这里做的每一件事都只对 Linux 有意义，别给出误导性的"服务可能没起"。
if [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
  say "macOS：防火墙在 系统设置 → 网络 → 防火墙；本脚本只处理 Linux（ss/ufw），跳过"
  exit 0
fi
# 只看 Local Address 列。`ss -ltn` 的 Peer Address 列恒为 `0.0.0.0:*`，
# 整行 grep `0.0.0.0` 必然命中 → 在正确绑 127.0.0.1 的机器上也会误报。
# 锚点写法与 expose-tailnet.sh 保持一致。
if ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -qE '^(0\.0\.0\.0|\*|\[::\]):7864$'; then
  die "7864 监听在公网地址！改 config 的 listen 为 127.0.0.1:7864，或用防火墙挡 7864"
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
