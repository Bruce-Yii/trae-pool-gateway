#!/usr/bin/env bash
# 安装 git 钩子（克隆后跑一次）。
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

HOOK_DIR="$(git rev-parse --git-path hooks)"
mkdir -p "$HOOK_DIR"
# 用复制而不是软链：Windows 上 git 对 symlink 钩子的处理不一致（core.symlinks 默认 false）
cp scripts/hooks/pre-push "$HOOK_DIR/pre-push"
chmod +x "$HOOK_DIR/pre-push" scripts/hooks/pre-push
echo "已安装 pre-push → $HOOK_DIR/pre-push"
echo "推送时会跑 reuse-guard + tests/smoke.sh；要临时跳过：git push --no-verify"
