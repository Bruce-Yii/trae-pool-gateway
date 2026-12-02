#!/usr/bin/env bash
# 备份号池凭证 + 配置 + 运行态，保留最近 14 份。
# 建议 cron：0 4 * * *  /path/to/scripts/backup.sh >> /var/log/trae-pool-backup.log 2>&1
set -euo pipefail
cd "$(dirname "$0")/.."

KEEP=14
mkdir -p backups
chmod 700 backups

TS="$(date +%Y%m%d-%H%M%S)"
OUT="backups/trae-pool-${TS}.tar.gz"

# 只打包必要的东西；data/ 里可能有日志，排除大文件
tar czf "$OUT" \
  auths \
  config/config.json \
  data \
  --exclude='data/*.log' \
  --exclude='data/logs' 2>/dev/null || tar czf "$OUT" auths config/config.json data

chmod 600 "$OUT"
echo "已备份：$OUT ($(du -h "$OUT" | cut -f1))"

# 轮转
ls -1t backups/trae-pool-*.tar.gz 2>/dev/null | tail -n +$((KEEP+1)) | while read -r f; do
  rm -f -- "$f"
  echo "已清理旧备份：$f"
done

echo "当前备份数：$(ls -1 backups/trae-pool-*.tar.gz 2>/dev/null | wc -l | tr -d ' ') / $KEEP"
