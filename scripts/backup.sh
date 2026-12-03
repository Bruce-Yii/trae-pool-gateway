#!/usr/bin/env bash
# 备份号池凭证 + 配置 + 运行态，保留最近 14 份。
# 建议 cron：0 4 * * *  /path/to/scripts/backup.sh >> /var/log/trae-pool-backup.log 2>&1
set -euo pipefail
cd "$(dirname "$0")/.."

KEEP=14
mkdir -p backups
chmod 700 backups 2>/dev/null || true

# 关键文件 = 备份的意义所在：config/config.json（api_key）与 auths/（凭证）。
# 原来 paths 无条件含 config/config.json，缺它时 tar 报 "Cannot stat" 返回 2，
# 但**前面的 auths/ 已经写进包里了** —— 于是留下一个含 10 个真实 JWT、
# 权限 644（chmod 在 tar 之后，还没执行到）、没有轮转的半成品。
# 而"config 丢了"恰恰是最需要备份的时刻（Key 轮换 / 误删），这时最不能出错。
if [ ! -f config/config.json ] || [ ! -d auths ]; then
  if [ ! -e config/config.json ] && [ ! -d auths ] && [ ! -d data ]; then
    # 全新仓库，还没 install 过：没东西可备份，不算失败
    echo "没有可备份的内容（auths/ 与 config/config.json 都不存在），跳过" >&2
    exit 0
  fi
  # 只有一半存在 = 状态不一致。不出一份"看起来成功"的残包，
  # 因为残包会让人以为有备份（healthcheck 的备份检查也会被它骗过）。
  {
    echo "拒绝备份：关键文件缺失，不生成残缺备份包"
    [ -f config/config.json ] || echo "  缺 config/config.json（里面有 api_key；先跑 scripts/install.sh）"
    [ -d auths ]             || echo "  缺 auths/（凭证目录；还没有加号？先按 docs/03-accounts.md 加号）"
    echo "  现有内容：$(ls -d auths data config 2>/dev/null | tr '\n' ' ')"
  } >&2
  exit 1
fi

paths=(config/config.json auths)
[ -d data ] && paths+=(data)

TS="$(date +%Y%m%d-%H%M%S)"
OUT="backups/trae-pool-${TS}.tar.gz"
# 先写 .part，成功才改名。这样任何失败路径都不会在 backups/ 里留下一个
# 能被 healthcheck / ls 当成"备份"的半成品文件。
TMP_OUT="${OUT}.part"

# umask 077：让 tar **从第一个字节起**就以 600 创建文件。
# 只在 tar 之后 chmod 是不够的——tar 失败提前退出时，文件停在默认 umask 的 644。
umask 077
# --exclude 必须写在操作数之前：GNU tar 容忍写在后面，但 BSD tar（macOS）会把它当文件名。
if ! tar czf "$TMP_OUT" \
    --exclude='data/*.log' \
    --exclude='data/logs' \
    "${paths[@]}"; then
  rm -f "$TMP_OUT"
  echo "备份失败（tar 出错，未留下残包）：$TMP_OUT" >&2
  exit 1
fi

if [ ! -s "$TMP_OUT" ]; then
  rm -f "$TMP_OUT"
  echo "备份失败：产物为空" >&2
  exit 1
fi

chmod 600 "$TMP_OUT" 2>/dev/null || true
mv "$TMP_OUT" "$OUT"
chmod 600 "$OUT" 2>/dev/null || true

# 权限复核：DrvFs / 9p 上 chmod 静默失效（返回 0 但权限不变）。
# 包里是 10 个真实 JWT，权限不对必须说出来，不能默默"成功"。
mode="$(stat -c '%a' "$OUT" 2>/dev/null || stat -f '%Lp' "$OUT" 2>/dev/null || echo '')"
case "$mode" in
  600) ;;
  "")  echo "备份已生成，但读不到权限位（stat 不可用）：$OUT" >&2 ;;
  *)   echo "备份已生成，但权限是 $mode 而不是 600（多半是 DrvFs/9p 挂载，chmod 静默失效）" >&2 ;;
esac

echo "已备份：$OUT ($(du -h "$OUT" | cut -f1), 权限 ${mode:-未知}, 含 $(tar tzf "$OUT" | grep -c 'auths/.*\.json' || true) 个凭证)"

# 轮转：只保留最近 $KEEP 份
ls -1t backups/trae-pool-*.tar.gz 2>/dev/null | tail -n +$((KEEP+1)) | while read -r f; do
  rm -f -- "$f"
  echo "已清理旧备份：$f"
done

echo "当前备份数：$(ls -1 backups/trae-pool-*.tar.gz 2>/dev/null | wc -l | tr -d ' ') / $KEEP"
