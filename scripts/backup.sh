#!/usr/bin/env bash
# 备份号池凭证 + 配置 + 运行态，保留最近 14 份。
# 建议 cron：0 4 * * *  /path/to/scripts/backup.sh >> /var/log/trae-pool-backup.log 2>&1
set -euo pipefail
cd "$(dirname "$0")/.."

KEEP=14
mkdir -p backups
chmod 700 backups 2>/dev/null || true

# 只打包存在的东西：全新仓库还没装过时 auths/ 不存在，不该直接失败
paths=(config/config.json)
[ -d auths ] && paths+=(auths)
[ -d data ]  && paths+=(data)
if [ ! -d auths ] && [ ! -f config/config.json ]; then
  echo "没有可备份的内容（auths/ 与 config/config.json 都不存在），跳过" >&2
  exit 0
fi

TS="$(date +%Y%m%d-%H%M%S)"
OUT="backups/trae-pool-${TS}.tar.gz"

# --exclude 必须写在操作数之前：GNU tar 容忍写在后面，但 BSD tar（macOS）会把它当文件名。
tar czf "$OUT" \
  --exclude='data/*.log' \
  --exclude='data/logs' \
  "${paths[@]}"

[ -s "$OUT" ] || { echo "备份失败：$OUT 为空" >&2; exit 1; }
chmod 600 "$OUT"
echo "已备份：$OUT ($(du -h "$OUT" | cut -f1))"

# 轮转：只保留最近 $KEEP 份
ls -1t backups/trae-pool-*.tar.gz 2>/dev/null | tail -n +$((KEEP+1)) | while read -r f; do
  rm -f -- "$f"
  echo "已清理旧备份：$f"
done

echo "当前备份数：$(ls -1 backups/trae-pool-*.tar.gz 2>/dev/null | wc -l | tr -d ' ') / $KEEP"
