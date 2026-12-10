#!/usr/bin/env bash
# 计费与积分守卫：防「可修的错误」复发。
#
# 存在理由（用户 2026-12-05 原话）：
#   「我只允许这种客观这种没有办法的误差，其他的错误，我不允许存在，也不允许复发」
#
# 客观误差（token 归属差异、8 个坏桶）可以接受，但**可修的错误不许存在**。
# 这个守卫只管后者，且只在「有权威数据可判」时才判 —— 判据全部来自官方账单或代码事实。
#
# 三条硬规则：
#   1. 对账闸门     —— 台账 vs 官方账单，超阈值就拒绝（需要账单文件）
#   2. 积分渲染守卫 —— 面板源码里不许出现「渲染积分数值」的代码
#   3. 金额口径守卫 —— 面板不许自己算钱（只许显示后端给的 credits_yuan）
#
# 用法：
#   bash scripts/billing-guard.sh            # 全部检查
#   bash scripts/billing-guard.sh --no-recon # 跳过对账（没账单时）
#
# 退出码：0 通过 / 1 有违规
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

SKIP_RECON=0
[ "${1:-}" = "--no-recon" ] && SKIP_RECON=1

FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$*"; }

SRC="work/upstream-src"
# 守卫必须查**真实运行的产物**，不是 work/upstream-src（那是 12-04 的旧 clone，
# 补丁打过之后就跟磁盘二进制不一致了 —— 查它等于没查）。
#
# 产物从哪来：网关的 /panel/app.js 与 /panel/ 是二进制内嵌的 HTML/JS，
# 直接 HTTP 拉就是真正在跑的那份。需要 api_key（config/config.json）。
PANEL_APP=""
PANEL_HTML=""
fetch_panel() {
  local port="${TW2API_PORT:-7864}"
  local key
  key="$(jq -r '.api_key // ""' config/config.json 2>/dev/null || echo '')"
  [ -n "$key" ] || return 1
  command -v curl >/dev/null 2>&1 || return 1
  PANEL_APP="$(curl -fsS --max-time 15 -H "Authorization: Bearer $key" \
               "http://127.0.0.1:${port}/panel/app.js" 2>/dev/null || echo '')"
  PANEL_HTML="$(curl -fsS --max-time 15 -H "Authorization: Bearer $key" \
                "http://127.0.0.1:${port}/panel/" 2>/dev/null || echo '')"
  [ -n "$PANEL_APP" ]
}
HAVE_PANEL=0
if fetch_panel; then
  HAVE_PANEL=1
  ok "已从运行中的网关拉到真实面板代码（app.js $(printf '%s' "$PANEL_APP" | wc -c) 字节）"
elif [ -f src/internal/panel/app.js ]; then
  # 2026-12-10：网关已迁到 Windows 原生版，**WSL 里 curl 127.0.0.1:7864 连不上**。
  # 原来这里退回 work/upstream-src —— 那是 12-04 的旧 clone，守卫自己都标注
  # 「结果不可信」，却仍然 exit 1，等于用一份过期代码判我们不合格。
  #
  # 现在 src/ 就是我们的源码（2026-12-10 起），读它才是查「我们写的代码」。
  # 注意：这查的是源码，不是运行中的二进制 —— 两者由 build.sh 保证一致
  # （build.sh 会校验关键逻辑在位），所以可信度足够。
  PANEL_APP="$(cat src/internal/panel/app.js)"
  if [ -f src/internal/panel/index.html ]; then
    PANEL_HTML="$(cat src/internal/panel/index.html)"
  fi
  HAVE_PANEL=1
  warn "拉不到运行中的网关（Windows 原生版，WSL 侧连不上）"
  ok "改读 src/internal/panel/app.js（我们的源码，$(printf '%s' "$PANEL_APP" | wc -c) 字节）"
else
  warn "拉不到运行中的面板，且没有 src/internal/panel/app.js"
  warn "退回查 $SRC —— 但那是旧 clone，可能与磁盘二进制不一致"
fi

# ── 1. 对账闸门 ──────────────────────────────────────────────────────
hdr "1. 对账闸门（台账 vs 官方账单）"
if [ "$SKIP_RECON" = "1" ]; then
  warn "已跳过（--no-recon）"
elif [ ! -f scripts/reconcile.py ]; then
  bad "scripts/reconcile.py 不存在 —— 对账能力没了"
elif ! command -v python3 >/dev/null 2>&1; then
  warn "没有 python3，跳过对账"
else
  # 账单不在就明说没查，不假装查过
  BILL_DIR="${TRAE_BILL_DIR:-}"
  if [ -z "$BILL_DIR" ]; then
    for c in "/mnt/d/12412/Documents" "D:/12412/Documents"; do
      [ -d "$c" ] && { BILL_DIR="$c"; break; }
    done
  fi
  if [ -z "$BILL_DIR" ] || ! ls "$BILL_DIR"/个人用量明细_*.xlsx >/dev/null 2>&1; then
    warn "找不到官方账单（TRAE_BILL_DIR 或 D:\\12412\\Documents）—— 跳过对账"
    warn "对账是唯一能发现「金额算错」的手段，跳过等于没检查"
  else
    if out="$(python3 scripts/reconcile.py 2>&1)"; then
      ok "对账通过（$(printf '%s' "$out" | grep -c ' OK$') 个号在阈值内）"
    else
      bad "对账超阈值 —— 金额算错了，别推"
      printf '%s\n' "$out" | tail -20
    fi
  fi
fi

# ── 2. 积分渲染守卫 ──────────────────────────────────────────────────
hdr "2. 积分渲染守卫（AGENTS.md 第 16 条：面板不与元混显示积分）"
if [ "$HAVE_PANEL" = "1" ]; then
  # 判据：面板代码里不许出现「把 credits / credits_total 渲染成可见文本」的写法。
  #
  # **2026-12-05 修正口径**：积分本身不是假信息了（它能在消费端网关当额度用，
  # 见 AGENTS.md 第 16 条）。仍然禁止在面板渲染，是因为**它和元是两本账**——
  # 账号卡片的「剩余额度」是元，把积分插进同一张卡片会让人读成钱。
  # 想看积分就跑 `scripts/credits-status.sh`（只读脚本，单独语境）。
  #
  # 允许：读取后端字段做判断（if (a.credits_yuan != null)）、注释里提到积分。
  # 禁止：直接插值到 HTML / 文案里（'<div ...>' + a.credits）。
  hits="$(printf '%s' "$PANEL_APP" | grep -nE "\+[[:space:]]*(a|r|acc|row)\.(credits|credits_total|expire_credits)\b" || true)"
  if [ -n "$hits" ]; then
    bad "运行中的 app.js 里有把积分渲染成可见文本的代码（会和元混读）："
    printf '%s\n' "$hits" | sed 's/^/      /'
    echo "      积分要单独看：bash scripts/credits-status.sh"
  else
    ok "运行中的 app.js 没有渲染积分数值的代码"
  fi

  # 判据 2：index.html 里不许有积分到期提醒表格（expBody / expNote）。
  # 2026-12-05 发现 R2 只注释了开头一行，</div> 在外面，表格照常渲染。
  if printf '%s' "$PANEL_HTML" | grep -qE 'id="(expBody|expNote)"'; then
    bad "运行中的 index.html 里还有积分到期提醒表格（expBody/expNote）—— 会和元混读"
  else
    ok "运行中的 index.html 没有积分到期提醒表格"
  fi
elif [ ! -d "$SRC" ]; then
  warn "$SRC 也不存在，积分渲染检查整个跳过 —— 等于没查"
else
  warn "查的是 $SRC（旧 clone），不是运行中的面板 —— 结果不可信"
  hits="$(grep -nE "\+[[:space:]]*(a|r|acc|row)\.(credits|credits_total|expire_credits)\b" \
          "$SRC/internal/panel/app.js" 2>/dev/null || true)"
  [ -n "$hits" ] && { bad "app.js 里有渲染积分的代码："; printf '%s\n' "$hits" | sed 's/^/      /'; } \
                 || ok "app.js 没有渲染积分数值的代码（查的是旧 clone）"
fi

# ── 3. 金额口径守卫 ──────────────────────────────────────────────────
hdr "3. 金额口径守卫（标题必须与显示内容一致）"
if [ "$HAVE_PANEL" = "1" ]; then
  # 判据：卡片标题写「已花」但内容算的是余额（quota - spent）—— 标题与内容矛盾。
  #
  # ⚠ 2026-12-05 修正判据：R23 按用户要求把统计卡改成「余额 / 总量」，
  # 所以 `quotaSum - costSum` 这个减法本身是**对的**，不能一刀切禁。
  # 真正的问题是**标题还写着「已花费用」** —— 显示 ¥309 而真实花费 ¥500，差 ¥191。
  #
  # 所以只查「标题说花费、内容却是余额」这一种矛盾，不查减法本身。
  if printf '%s' "$PANEL_HTML" | grep -qE '<div class="k">已花费用'; then
    if printf '%s' "$PANEL_APP" | grep -qE '(quotaSum|quota_yuan)[[:space:]]*-[[:space:]]*(costSum|spent|credits_yuan)'; then
      bad "卡片标题写「已花费用」但内容算的是余额（额度 − 已花）—— 标题与内容矛盾"
      echo "      2026-12-05 实测：显示 ¥309 / 真实花费 ¥500，差 ¥191"
      echo "      要么标题改成「剩余额度」，要么内容改回显示花费 —— 两者必须一致"
    else
      ok "卡片标题与内容一致"
    fi
  else
    ok "没有「标题说花费、内容是余额」的矛盾"
  fi
elif [ -d "$SRC" ]; then
  if grep -qE '<div class="k">已花费用' "$SRC/internal/panel/index.html" 2>/dev/null && \
     grep -qE '(quotaSum|quota_yuan)[[:space:]]*-[[:space:]]*(costSum|spent|credits_yuan)' "$SRC/internal/panel/app.js" 2>/dev/null; then
    bad "卡片标题写「已花费用」但内容算的是余额（查的是旧 clone）"
  else
    ok "卡片标题与内容一致（查的是旧 clone）"
  fi
else
  warn "两个来源都没有，金额口径检查跳过 —— 等于没查"
fi

echo
if [ "$FAIL" -ne 0 ]; then
  printf '\033[1;31m计费与积分守卫不通过\033[0m —— 修掉 ✗，不要绕过\n'
  exit 1
fi
printf '\033[1;32m计费与积分守卫通过\033[0m\n'
exit 0
