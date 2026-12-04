#!/usr/bin/env bash
# git 凭据助手：用 `gh auth token` 取 token，不落盘、不拼进 remote URL。
#
# 为什么需要它：
#   ❌ 把 token 拼进 remote URL（形如 "令牌@github.com/owner/repo"）
#      1. token 会进 shell 历史 / ps / `git remote -v`
#      2. `git push <URL>` 不更新 refs/remotes/origin/main —— 之后 `git status`
#         的 ahead/behind 全是假的，会误判"没同步"或"已同步"（2026-12-04 踩过）
#
#   ✅ 配一次助手，之后普通 `git push` / `git pull` 就走认证
#
# 安装（任选一种）：
#   install -m 755 scripts/git-credential-gh.sh ~/.local/bin/git-credential-gh.sh
#   git config --global credential.helper '!'"$HOME/.local/bin/git-credential-gh.sh"
#
#   # 或直接指仓库内路径（不想往 ~/.local/bin 装）
#   git config --global credential.helper '!'"$PWD/scripts/git-credential-gh.sh"
#
# 取 token 的顺序：
#   1. 环境变量 GITHUB_TOKEN / GH_TOKEN（CI 或临时用）
#   2. `gh auth token`（本机 gh 已登录）
#   3. WSL 里没装 gh 时，退回调 Windows 侧的 gh
#
# git 会以 `git-credential-gh.sh get|store|erase` 调用本脚本。

set -uo pipefail

get_token() {
  # 1. 环境变量
  if [ -n "${GITHUB_TOKEN:-}" ]; then printf '%s' "$GITHUB_TOKEN"; return 0; fi
  if [ -n "${GH_TOKEN:-}" ]; then printf '%s' "$GH_TOKEN"; return 0; fi

  # 2. 本机 gh
  if command -v gh >/dev/null 2>&1; then
    local t
    t="$(gh auth token 2>/dev/null | tr -d '\r\n')"
    if [ -n "$t" ]; then printf '%s' "$t"; return 0; fi
  fi

  # 3. WSL：调 Windows 侧的 gh
  if command -v powershell.exe >/dev/null 2>&1; then
    local t
    t="$(powershell.exe -NoProfile -Command "gh auth token" 2>/dev/null | tr -d '\r\n')"
    if [ -n "$t" ]; then printf '%s' "$t"; return 0; fi
  fi

  return 1
}

case "${1:-get}" in
  get)
    host=""
    while IFS= read -r line; do
      case "$line" in
        host=*) host="${line#host=}" ;;
      esac
    done

    # 只答 github.com。答别的 host 会污染其它仓库的认证。
    if [ -n "$host" ] && [ "$host" != "github.com" ]; then
      exit 1
    fi

    token="$(get_token)" || {
      echo "git-credential-gh: 拿不到 token。" >&2
      echo "  装 gh 并登录：gh auth login" >&2
      echo "  或用环境变量：export GITHUB_TOKEN=ghp_xxx" >&2
      exit 1
    }

    # GitHub 接受任意用户名 + token 当密码
    printf 'username=git-token-user\npassword=%s\n' "$token"
    ;;

  # token 不落盘：每次现取，交给 gh 的 keyring / 环境变量保管
  store|erase)
    exit 0
    ;;

  *)
    exit 1
    ;;
esac
