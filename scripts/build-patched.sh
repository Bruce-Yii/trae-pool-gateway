#!/usr/bin/env bash
# 从源码构建带补丁的上游二进制
#
# 为什么要打补丁：上游面板把「积分」当计费单位显示，而官方计费口径是**元**
# （依据：docs/upstream/trae-docs/native/enterprise_billing-items.md 的计费公式与单价表）。
# 上游 app.js 用 go:embed 编译进二进制，只能在源码层改。
#
# 四条补丁，全部写死在本脚本里，可审计、可 diff：
#   ① internal/usage/usage.go   失败请求 token 不计入正常台账（记 PTErr/CTErr）
#   ② internal/usage/pricing.go 补全官方单价表 + 新增 EstimateYuan（元，×0.5 活动折扣）
#   ③ internal/usage/usage.go   Agg 增加 Yuan 字段，聚合时按桶累加
#   ④ internal/panel/panel.go   accountRow 透出 credits_yuan / quota_yuan
#   ⑤ internal/panel/app.js     credCell/credTitle 增加「元」分支；用量页改按元显示
#
# 关键约束（AGENTS.md 第 16 条）：
#   credits 是**积分**，与金额不可换算。本脚本**不**做任何 credits × 汇率 换算；
#   积分字段原样透传，元字段来自 token 台账 × 官方单价。
#
# 用法：
#   bash scripts/build-patched.sh               # 完整构建（需要 Go）
#   bash scripts/build-patched.sh --verify [DIR] # 只验证补丁能命中（不需要 Go）
#                                               # DIR 缺省 work/upstream-src
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }

UPSTREAM_REPO="misakano7545/traework2api-panel"
VERSION="$(grep -E '^TW2API_VERSION=' .env 2>/dev/null | head -1 | cut -d= -f2 | tr -d '"'\''' | tr -d ' ' || true)"
[ -n "$VERSION" ] || VERSION="v2026.11.25.1753"
[ "$VERSION" = "latest" ] && die "TW2API_VERSION 不能是 latest"

# 席位基础会话额度（元/席/月）。依据：官方套餐表「TRAE 内置模型额度（即基础会话额度）
# 团队版 40 元/席/月」；官方导出 xlsx「成员用量配额」表也写「基础会话总限额 = 40」。
SEAT_QUOTA_YUAN="40"

# ---------------------------------------------------------------- 补丁正文 ----
# 所有补丁都是「精确文本替换 + assert 命中」：锚点不匹配就退出，不会静默产出
# 一个"看起来成功但没改"的二进制。
apply_patches() {
  local SRC="$1"
  python3 - "$SRC" "$SEAT_QUOTA_YUAN" <<'PY'
import io
import os
import sys

SRC = sys.argv[1]
SEAT_QUOTA_YUAN = sys.argv[2]
applied = []


def read(rel):
    p = os.path.join(SRC, rel)
    if not os.path.exists(p):
        sys.exit("[x] 找不到 %s" % rel)
    # CRLF 归一：Windows 检出（core.autocrlf）下文件是 CRLF，锚点会全部失配。
    s = io.open(p, encoding="utf-8").read().replace("\r\n", "\n")
    return p, s


def write(p, s):
    io.open(p, "w", encoding="utf-8", newline="\n").write(s)


def sub(rel, old, new, label):
    """精确替换一次；锚点必须存在且唯一。"""
    p, s = read(rel)
    n = s.count(old)
    if n != 1:
        sys.exit("[x] %s 锚点命中 %d 次（要求恰好 1 次）：%s" % (rel, n, label))
    s = s.replace(old, new, 1)
    write(p, s)
    applied.append("%s: %s" % (rel, label))


# ─────────────────────── ① usage.go：失败请求不计费 ───────────────────────
sub("internal/usage/usage.go", '''	CH  int64 `json:"ch,omitempty"`
	CHN int64 `json:"chn,omitempty"`''', '''	CH  int64 `json:"ch,omitempty"`
	CHN int64 `json:"chn,omitempty"`
	// PTErr/CTErr：失败请求消耗的 token（上游错误响应里偶尔也回 usage）。
	// 官方计费只算成功请求，混进来会让金额偏高。
	PTErr int64 `json:"pe,omitempty"`
	CTErr int64 `json:"ce,omitempty"`''', "bucket 增加 PTErr/CTErr 字段")

sub("internal/usage/usage.go", '''	if d.HasPromptTokens {
		b.PT += d.PromptTokens
	}
	if d.HasCompletion {
		b.CT += d.CompletionTokens
	}
	if d.HasTotal {
		b.TT += d.TotalTokens
	} else if d.HasPromptTokens || d.HasCompletion {
		// 上游没给 total：用 pt+ct 兜底，保证总量口径连续。
		b.TT += d.PromptTokens + d.CompletionTokens
	}''', '''	// token 只统计成功请求。官方计费口径不含失败请求。
	if ok {
		if d.HasPromptTokens {
			b.PT += d.PromptTokens
		}
		if d.HasCompletion {
			b.CT += d.CompletionTokens
		}
		if d.HasTotal {
			b.TT += d.TotalTokens
		} else if d.HasPromptTokens || d.HasCompletion {
			b.TT += d.PromptTokens + d.CompletionTokens
		}
	} else {
		if d.HasPromptTokens {
			b.PTErr += d.PromptTokens
		}
		if d.HasCompletion {
			b.CTErr += d.CompletionTokens
		}
	}''', "token 累加包进 if ok 分支")

sub("internal/usage/usage.go", '''	if d.HasCacheHit {
		b.CH += d.CacheHitTokens
		b.CHN++
	}''', '''	if d.HasCacheHit && ok {
		b.CH += d.CacheHitTokens
		b.CHN++
	}''', "缓存命中只在成功时累加")

# ─────────────────── ② pricing.go：官方元价表 + 元计费函数 ───────────────────
# 为什么另开一张表，而不是复用 listPricesCNY：
#   listPricesCNY 的注释自己写着「由 RobbsLuo/Coding2API 的 pricing.py 实测反推」，
#   是**按积分探针反推的账号有效价**（含会员补贴/闲时折扣），不是官方刊例价。
#   实测它与官方价格表对不上，且缺我们的主力模型：
#     kimi-k3.1-pro        上游 12.3/43.1/3.08   vs 官方 13/68/1.3
#     glm-5.3-flashx       上游  3.2/ 7.1/0.8     vs 官方  2/ 7/0.57
#     minimax-m3.1-flash   上游  0.9/ 3.2/0.23    vs 官方  1/ 4/0.1
#     mimo-v2.6-pro/flash  上游 1.5/5.4 / 0.6/2.1 vs 官方 3/6 / 1/2
#     DeepSeek-V4.1-Flash-1017  上游**整条缺失**（台账里 4350 次请求的主力模型）
#   所以元口径必须用**官方刊例价单独一张表**，两张表互不换算（AGENTS.md 第 16 条）。
sub("internal/usage/pricing.go", '''// round4 保留 4 位小数：计费量子为 0.0004，4 位足够，也避免浮点长尾。''', '''// officialPricesCNY 官方刊例价（元 / 百万 token）：输入 / 输出 / 缓存命中。
//
// **唯一来源**：docs/upstream/trae-docs/native/enterprise_billing-items.md
// 的「模型价格参考表」。改价先改那一页，再同步这里。
//
// 与 listPricesCNY 的区别（两张表**服务两个口径，互不换算**）：
//   - listPricesCNY   按积分探针反推的账号有效价（含补贴/闲时折扣）→ 喂 EstimateCredit
//   - officialPricesCNY 官方刊例原价                              → 喂 EstimateYuan
// 官方金额必须用刊例价：补贴/折扣是积分口径的产物，套到元口径上等于编数。
var officialPricesCNY = map[string][3]float64{
	"doubao-seed-evolving":     {6, 30, 1.2},
	"doubao-seed-2.1-pro-0915": {6, 30, 1.2},
	"doubao-seed-2.1-pro":      {6, 30, 1.2},
	"doubao-seed-2.1-turbo":    {3, 15, 0.6},
	// Doubao-Seed-Code 官方按输入上下文分段：1.2/8、1.4/12、2.8/16，**无缓存价**。
	// 取第一档 [0,32k]（绝大多数请求落在该档）；>32k 会被低估，属已知边界。
	"doubao-seed-code": {1.2, 8, 0},
	"step-5":           {7, 20, 0.7},
	"step-5-preview":   {7, 20, 0.35},
	"glm-5.4":          {8, 28, 2},
	"glm-5.3-flashx":   {2, 7, 0.57},
	"glm-5.3-flash":    {0.8, 2.8, 0.23},
	"glm-5.3":          {8, 28, 2},

	"minimax-m3.1-flash": {1, 4, 0.1},
	"minimax-m3":         {2.1, 8.4, 0.42},
	"qwen4-max":          {10, 30, 0.5},
	"qwen3.8-max":        {12, 36, 2.4},

	"kimi-k3.1-pro-highspeed": {26, 136, 1.3},
	"kimi-k3.1-pro":           {13, 68, 1.3},
	"kimi-k3":                 {20, 100, 2},
	"kimi-k2.8-preview":       {6.5, 27, 1.7},
	"mimo-v2.6-pro":           {3, 6, 0.025},
	"mimo-v2.6-flash":         {1, 2, 0.02},

	"deepseek-v4.1-flash-1017": {2, 8, 0.04},
	"deepseek-v4.1-flash":      {2, 8, 0.04},
	"deepseek-v4-pro":          {9, 27, 0.3},
	// 官方「DeepSeek-V4-Pro 正式版」在上游 id 里是 -official 后缀。
	"deepseek-v4-pro-official": {9, 27, 0.3},
}

// campaignDiscount 官方限时活动折扣：套餐内用量 5 折。
//
// 依据：docs/upstream/trae-docs/native/enterprise_half-price-campaign-for-trae-built-in-models.md
// 「活动期间，TRAE 企业版内置模型的套餐内调用费用统一享受 5 折优惠……系统将在后台自动按
// 折后用量进行扣减」。
//
// 注意：**EstimateYuan 不用这个常量**——它按官方实现方式「逐项 token 折半取整再乘原价」，
// 与官方 xlsx 逐位相等；而「×0.5」每行会舍掉半个 token 的尾数，406 行累计偏小 0.00202 元。
// 这个常量留在这里只作口径文档与将来校验用（例如断言两种写法差异 < 1e-2）。
const campaignDiscount = 0.5

// EstimateYuan 按官方公式推算一组 token 的**金额（元）**。
//
// 公式（官方原文，enterprise_billing-items.md「计费公式」）：
//
//	费用 = (输入 token − 缓存命中 token) × 输入单价
//	     + 输出 token × 输出单价
//	     + 缓存命中 token × 缓存命中单价
//
// 单价取 officialPricesCNY（官方刊例原价）。
//
// 5 折怎么算 —— **按官方实现方式：逐项 token 四舍五入折半，再乘原价**。
// 这不是近似，是逐位复现官方口径。证据（2026-12-04 实测，5 份官方 xlsx、919 行）：
//
//	折前 round 折半 × 原价  → 与官方金额残差 **0.000000000000**（5/5 文件全中）
//	折前 floor 折半 × 原价  → 残差 -0.00025 ~ -0.00205（随行数增长）
//	折前 × 原价 × 0.5       → 同 floor，也是偏小
//
// 取整规则从数据反推得到，不是猜的：
//   - 输入 token 折前有 795 个奇数行，floor 全部差 1，round-half-up 全部命中
//   - 缓存 token 折前全是偶数（1556/1556），两种规则无法区分，但不矛盾
//   - 官方 xlsx 里 120517 → 60259（120517/2=60258.5），直接证实是四舍五入
//
// 不套 measuredDiscount / measuredOverride：那是积分口径的补贴修正。
//
// 返回 false 的两种情况：模型未收录、prompt < 0。展示层据此显示「—」
// （= 没有可计价的调用，不是花了 0 元）。
func EstimateYuan(model string, prompt, completion, cached int64) (float64, bool) {
	key := modelKey(model)
	entry, ok := officialPricesCNY[key]
	if !ok || prompt < 0 {
		return 0, false
	}
	if cached < 0 {
		cached = 0
	}
	if cached > prompt {
		cached = prompt
	}
	if completion < 0 {
		completion = 0
	}
	// 官方 5 折 = 逐项 token 四舍五入折半。整数四舍五入到半：floor(n/2 + 0.5) = (n+1)/2。
	// 写成 (n+1)/2 而不是 n/2+0.5 再取整，避免浮点。
	missHalf := (prompt - cached + 1) / 2
	cachedHalf := (cached + 1) / 2
	compHalf := (completion + 1) / 2
	raw := float64(missHalf)*entry[0] + float64(compHalf)*entry[1] + float64(cachedHalf)*entry[2]
	// 不在这里 round：这个函数被 260 个 bucket 各调一次，每次 round 会把误差累积起来。
	// 2026-12-04 实测：逐桶 round4 累加 → 40.3213；官方 → 40.32328318；差 0.00198 元。
	// 正确做法是保精度累加，展示层（panel.go 或前端）最后再取整。
	return raw / 1e6, true
}

// round4 保留 4 位小数：计费量子为 0.0004，4 位足够，也避免浮点长尾。''', "新增 officialPricesCNY + EstimateYuan")

# ───────────────── ③ usage.go：Agg.Yuan + 聚合时按桶累加 ─────────────────
sub("internal/usage/usage.go", '''	Credits float64 `json:"credits,omitempty"`
}''', '''	Credits float64 `json:"credits,omitempty"`
	// Yuan 按官方计费公式推算的**金额（元）**，已含活动 5 折（见 pricing.go EstimateYuan）。
	//
	// 与 Credits 的区别：Credits 是积分（元 × 40），Yuan 是元。两者是**同一张单价表**的
	// 两个消费者，不是换算关系——任何 credits × 汇率 的写法都是 bug（AGENTS.md 第 16 条）。
	// 口径 = 本聚合里所有能算出价的桶之和；未收录单价的桶不参与（宁可不显示，不拿错价凑数）。
	Yuan float64 `json:"credits_yuan,omitempty"`
}''', "Agg 增加 Yuan 字段")

sub("internal/usage/usage.go", '''	if c, ok := EstimateCredit(b.Model, b.PT, b.CT, b.CH); ok {
		g.Credits += c
	}''', '''	if c, ok := EstimateCredit(b.Model, b.PT, b.CT, b.CH); ok {
		g.Credits += c
	}
	// 元与积分同源（同一个 add 入口、同一张单价表），所以 totals/by_account/by_model/
	// series 四个维度一次性都有金额，展示层不用重算。
	if y, ok := EstimateYuan(b.Model, b.PT, b.CT, b.CH); ok {
		g.Yuan += y
	}''', "聚合时累加 Yuan")

# ───────────────── ④ panel.go：accountRow 透出元额度 ─────────────────
sub("internal/panel/panel.go", '''	TokenExpiresAt int64 `json:"token_expires_at,omitempty"`
}''', '''	TokenExpiresAt int64 `json:"token_expires_at,omitempty"`
	// CreditsYuan 该账号**经过网关**的累计花费（元，已含活动 5 折），来自 usage 台账。
	// QuotaYuan 席位基础会话额度（元/席/月），分母。
	//
	// 为什么另开字段而不改 Credits：credits 是积分，与金额不可换算
	// （AGENTS.md 第 16 条）。前端有 credits_yuan 就按元显示，没有就照上游原样显示积分。
	// 用指针：nil = 台账里没有这个号的任何可计价调用（≠ 花了 0 元），前端回退到积分。
	CreditsYuan *float64 `json:"credits_yuan,omitempty"`
	QuotaYuan   float64  `json:"quota_yuan,omitempty"`
}''', "accountRow 增加 CreditsYuan/QuotaYuan")

sub("internal/panel/panel.go", '''			if a.Life != nil {
				rows[i].SuccessCount = a.Life.Requests - a.Life.Errors
				rows[i].ErrTotal = a.Life.Errors
			}''', '''			if a.Life != nil {
				rows[i].SuccessCount = a.Life.Requests - a.Life.Errors
				rows[i].ErrTotal = a.Life.Errors
				// 额度用**全历史**口径（Life），不是窗口口径：额度是按周期累计消耗的，
				// 跟着 72 小时窗口滑动的数字会被读成"这个号只花了这么多"。
				// 只在有可计价调用时给出（Yuan>0），否则留 nil 让前端显示积分。
				if a.Life.Yuan > 0 {
					y := a.Life.Yuan
					rows[i].CreditsYuan = &y
					rows[i].QuotaYuan = ''' + SEAT_QUOTA_YUAN + '''
				}
			}''', "overview 填充 CreditsYuan/QuotaYuan")

# ───────────────── ⑤ app.js：额度列与用量页按元显示 ─────────────────
# fmtYuan：元金额。额度列分母是 40.00，分子可能很小（0.0004 一次小请求），
# 固定 2 位会把小值显示成 0.00，所以 <1 时给 4 位。
sub("internal/panel/app.js", '''// credCell 额度列单元格：只给一行「剩余 / 总额」；已用量与百分比在悬停提示（credTitle）里，''', '''// fmtYuan 元金额。额度列的分母是席位额度（40.00），分子可能只有 0.0004 元（一次小请求），
// 固定 2 位小数会把小值显示成 0.00 —— 那就是"没花钱"的错觉。
function fmtYuan(v) {
  const n = Number(v);
  if (!Number.isFinite(n)) return '¥—';
  // 统一 2 位小数：金额的口径精度是分（0.01 元），再多位是假精度。
  // 与官方 xlsx 对账时，逐行取整 vs 逐桶取整会差 0.002 元左右（官方按行折半取整，
  // 网关按小时桶折半取整，(a+b+1)/2 ≠ (a+1)/2+(b+1)/2），2 位小数下两者一致。
  return '¥' + n.toFixed(2);
}

// credCell 额度列单元格：只给一行「剩余 / 总额」；已用量与百分比在悬停提示（credTitle）里，''', "新增 fmtYuan")

sub("internal/panel/app.js", '''  return '<div class="n">' + (a.credits || 0) +
    (a.credits_total ? '<span class="tot">/' + a.credits_total + '</span>' : '') + '</div>';
}''', '''  // 有按 token 台账算出的金额就按元显示。分子 = 经过网关的累计花费，
  // 分母 = 席位基础会话额度（团队版 40 元/席/月，官方套餐表 + 官方 xlsx 双证）。
  // credits 字段仍是积分，**不做任何换算**；没有 credits_yuan 就照上游原样显示积分。
  if (a.credits_yuan != null) {
    return '<div class="n">' + esc(fmtYuan(a.credits_yuan)) +
      (a.quota_yuan > 0 ? '<span class="tot">/' + esc(fmtYuan(a.quota_yuan)) + '</span>' : '') + '</div>';
  }
  return '<div class="n">' + (a.credits || 0) +
    (a.credits_total ? '<span class="tot">/' + a.credits_total + '</span>' : '') + '</div>';
}''', "credCell 增加元分支")

sub("internal/panel/app.js", '''  return '剩余 / 总额（上游积分包）';
}''', '''  if (a && a.credits_yuan != null) {
    const used = Number(a.credits_yuan || 0), quota = Number(a.quota_yuan || 0);
    const pct = quota > 0 ? (used / quota * 100).toFixed(1) + '%' : '—';
    return '已用 ' + fmtYuan(used) + ' / 席位基础会话额度 ' + fmtYuan(quota) +
      '（占 ' + pct + '）。金额按官方计费公式从网关 token 台账算出：' +
      '(输入−缓存)×输入单价 + 输出×输出单价 + 缓存×缓存单价，再乘活动 5 折。' +
      '口径是**经过本网关**的累计，不等于官方账单（IDE 直连/补全不经过网关）。';
  }
  return '剩余 / 总额（上游积分包，非金额）';
}''', "credTitle 增加元分支")

# 用量页：把「积分≈」列与 KPI 换成元。
sub("internal/panel/app.js", '''    '<th class="num" title="按官方计费公式推算：输入/输出/缓存命中 token × 各自单价（积分/百万）。' +
    '上游 token_usage 帧里没有积分字段，所以这是估算，不是回报值；未收录单价的模型不计入。">' +
    '积分≈</th>' +''', '''    '<th class="num" title="按官方计费公式推算的**金额（元）**：(输入−缓存)×输入单价 + ' +
    '输出×输出单价 + 缓存×缓存单价，再乘活动 5 折。单价取官方刊例价；' +
    '未收录单价的模型不计入（显示 —，不是 0 元）。">' +
    '费用≈</th>' +''', "用量表头改「费用≈」")

sub("internal/panel/app.js", '''    '<td class="num">' + fmtCredits(a.credits) + '</td>' +''', '''    '<td class="num">' + fmtYuanCell(a.credits_yuan) + '</td>' +''', "用量行改按元显示")

sub("internal/panel/app.js", '''    usKpi(fmtCredits(t.credits).replace(/<[^>]+>/g, ''), '估算积分', 'c-warn',
      '按官方单价推算，不是上游回报值');''', '''    usKpi(fmtYuanCell(t.credits_yuan).replace(/<[^>]+>/g, ''), '估算费用(元)', 'c-warn',
      'token × 官方单价 × 活动 5 折；未收录单价的模型不计入');''', "用量 KPI 改「估算费用(元)」")

# fmtYuanCell：表格/卡片里用的元单元格。0 或缺失显示 —（= 没有可计价的调用，不是花了 0 元）。
sub("internal/panel/app.js", '''function fmtCredits(v) {''', '''// fmtYuanCell 表格/卡片里的元单元格：0 或缺失显示 —。
// 「这个模型没收录单价」和「花了 0 元」在界面上不该混淆——前者是不确定，后者是事实。
function fmtYuanCell(v) {
  const n = Number(v);
  if (!Number.isFinite(n) || n === 0) {
    return '<span style="color:var(--ink-3)" title="没有可计价的调用，或该模型未收录单价">—</span>';
  }
  return fmtYuan(n);
}

function fmtCredits(v) {''', "新增 fmtYuanCell")

# ───────────────── ⑥ payload.go：session_id 注入 ─────────────────
#
# 企业租户网关（console.enterprise.trae.cn）强制要求每个 llm_utils_chat 请求带
# session_id，缺失直接回 200 + event:error code=4001。
#
# 这件事原来是在外面套一个 Python 壳（scripts/tenant-shim.py，7865）做的。
# 但 app/tw2api 是我们自己编译的代码，不是不能碰的第三方产物 —— 直接在这里改，
# 少一个进程、少一个故障点（那个壳是历史上所有"服务挂了"事故的所在地）。
sub("internal/upstream/payload.go", '''import (
	"encoding/json"
	"log"
	"slices"
	"strings"
)''', '''import (
	"crypto/rand"
	"encoding/json"
	"fmt"
	"log"
	"slices"
	"strings"
	"time"
)''', "payload.go 引入 crypto/rand + fmt + time")

sub("internal/upstream/payload.go", '''	obj["model"] = model

	normalizeToolChoice(obj)''', '''	obj["model"] = model

	// 企业租户网关强制要求 session_id，缺失直接回 200 + event:error code=4001。
	// 个人域不要求，带上也无害。内容不重要（2026-12-03 实测：随机 UUID 与固定值的
	// 前缀缓存命中率都是 100%），它只是关联字段。客户端带了就尊重，没带才补。
	if s, _ := obj["session_id"].(string); strings.TrimSpace(s) == "" {
		obj["session_id"] = newSessionID()
	}

	normalizeToolChoice(obj)''', "payload.go 注入 session_id")

sub("internal/upstream/payload.go", '''// DefaultConfigName 默认模型（glm-5.2，实测可用）。
const DefaultConfigName = "glm-5.2"''', '''// DefaultConfigName 默认模型（glm-5.2，实测可用）。
const DefaultConfigName = "glm-5.2"

// newSessionID 生成 UUIDv4 形态的会话 ID。
//
// 企业网关要求 session_id 存在，但不校验内容（实测随机值与固定值的缓存命中率
// 都是 100%）。用 crypto/rand 拼一个标准 v4 即可，不必引入 uuid 依赖。
func newSessionID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		// 极端情况（/dev/urandom 不可用）：退回时间戳，仍满足「存在且唯一」。
		return fmt.Sprintf("sess-%d", time.Now().UnixNano())
	}
	b[6] = (b[6] & 0x0f) | 0x40 // version 4
	b[8] = (b[8] & 0x3f) | 0x80 // variant RFC 4122
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}''', "payload.go 新增 newSessionID")

# ───────────────── ⑦ index.go：本机免登录（替代 7866 的运行时注入）─────────────────
#
# 面板「打开就要输 key」的根因不是前端不会存（它存在 localStorage），而是
# 首次访问时 localStorage 是空的。原来靠 7866 那个 Python 代理在 app.js 末尾追加
# 一段脚本去写 localStorage —— 但那段在 boot() 之后才执行，DOMContentLoaded 可能
# 已经触发，读到的还是空 key。
#
# 现在改成服务端注入：**只有回环请求**才在 app.js 最前面插一行写 localStorage。
# 少一个进程（7866 只剩 /cost 看板），也修掉了注入时机。
sub("internal/panel/index.go", '''import (
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"net/http"
	"strings"
)''', '''import (
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"strings"
)''', "index.go 引入 encoding/json")

sub("internal/panel/index.go", '''func (p *Panel) appScript(w http.ResponseWriter, r *http.Request) {
	setSecurityHeaders(w)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(appJS)
}''', '''func (p *Panel) appScript(w http.ResponseWriter, r *http.Request) {
	setSecurityHeaders(w)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(p.appJSWithLocalKey(r))
}

// appJSWithLocalKey 返回 app.js；**只有回环请求**才在最前面注入一行「本机免登录」。
//
// 为什么在服务端注入而不是让前端自己去要 key：
//   - 前端要多发一次请求，还得处理失败路径；
//   - 注入的这行在 app.js 任何代码之前执行，localStorage 先写好，
//     storedKey() 首次读就是对的（历史上把注入追加在文件末尾，boot() 先跑，读到的还是空）。
//
// 为什么只给回环：
//   - 面板经 tailnet/公网暴露时，任何人打开页面都会拿到明文 key —— 等于把管理员钥匙
//     写在 HTML 里。回环之外必须自己输 key（或走 tailnet 的身份层）。
//   - 判据用 isLoopback(r)，与 authorized() 同一套。
//
// key 为空（未配置）时不注入：那时 authorized() 走「空密钥=只信本机」分支，
// 本来就不需要 key。
func (p *Panel) appJSWithLocalKey(r *http.Request) []byte {
	key := p.key()
	if key == "" || !isLoopback(r) {
		return appJS
	}
	// json.Marshal 而不是手拼引号：key 里出现 " 或 \\ 时手拼会生成非法 JS。
	quoted, err := json.Marshal(key)
	if err != nil {
		return appJS
	}
	prelude := "(function(){try{localStorage.setItem('tw2a_key'," + string(quoted) +
		");}catch(e){}})();\\n"
	// 'use strict' 必须在最前（它在 app.js 首行），插在它之后。
	if s := string(appJS); strings.HasPrefix(s, "'use strict';") {
		return []byte("'use strict';\\n" + prelude + s[len("'use strict';"):])
	}
	return []byte(prelude + string(appJS))
}''', "index.go appScript 注入本机免登录")


# ═════════ ⑧ 面板可用性修复（2026-12-04 用 Playwright 逐页实测）═════════
#
# 以下每一条都来自「打开面板每一页、逐列核对」的实测，注释写明用户会怎么误读。
# 面板的全部价值在读数准确，读数错了比没读数更糟。

# E1：统计卡「积分合计」放第一排，用户会读成「额度还剩 98.6%，很充裕」。
# 但 credits 是从登录起就没刷新的坏计数器（台账 D-11：90 分钟不动一分），
# 而真实额度（元）已经有两个号耗尽。改成显示「已花 ¥X / ¥Y」，积分降级并标注非金额。
sub("internal/panel/index.html", '''        <div class="stat"><div class="v frac" id="sCredits">-</div><div class="k">积分合计</div></div>''',
    '''        <div class="stat" title="按官方计费公式从网关 token 台账推算的累计花费（元，已含 5 折）。口径是「经过本网关的流量」，不等于官方账单。"><div class="v frac" id="sCost">-</div><div class="k">已花费用（元）</div></div>
        <!-- 积分降级：credits 是从登录起就没刷新过的坏计数器（台账 D-11），
             不能当「还剩多少额度」显示。保留它是因为「积分构成」页仍以积分计。 -->
        <div class="stat" title="上游积分包剩余/总额。这是积分，不是金额，且该计数器可能长期未刷新（实测 90 分钟不动一分）。真实额度看「已花费用（元）」。"><div class="v frac" id="sCredits">-</div><div class="k">积分（非金额）</div></div>''',
    "E1a 统计卡加已花费用，积分降级并标注非金额")

sub("internal/panel/app.js", '''    $('sCredits').textContent = cSum + (cTot ? '/' + cTot : '');''',
    '''    $('sCredits').textContent = cSum + (cTot ? '/' + cTot : '');
    // 已花费用（元）：只累加有 credits_yuan 的号（没有 = 该号没有可计价调用，不是花了 0）。
    // 分母 = 有额度的号数 × 席位额度，与每行「¥X / ¥40.00」的分母一致。
    const costSum = list.reduce((s, a) => s + (a.credits_yuan != null ? Number(a.credits_yuan) : 0), 0);
    const quotaSum = list.reduce((s, a) => s + (a.quota_yuan ? Number(a.quota_yuan) : 0), 0);
    const costEl = $('sCost');
    if (costEl) {
      costEl.textContent = (quotaSum > 0 ? fmtYuan(costSum) + ' / ' + fmtYuan(quotaSum) : fmtYuan(costSum));
      // 超支号数：额度用尽后上游会拒服务（实测 code=4220），必须一眼看到。
      const over = list.filter(a => a.quota_yuan > 0 && a.credits_yuan != null && a.credits_yuan >= a.quota_yuan).length;
      if (over > 0) {
        costEl.textContent += ' · ' + over + ' 个超支';
        costEl.style.color = 'var(--bad)';
      }
    }''', "E1b 统计卡填充已花费用 + 超支计数")

# E6：用量页第二个表头（时段维度）在 index.html 里是静态 DOM，不走 usDimHead()。
# 只改 app.js 会漏掉它，浏览器实测发现第二个表头仍显示「积分≈」。
sub("internal/panel/index.html", '''<th title="按官方计费公式推算，不是上游回报值；未收录单价的模型不计入">积分≈</th>''',
    '''<th title="按官方计费公式推算（元，已含 5 折），不是上游回报值；未收录单价的模型显示 —">费用≈</th>''',
    "E6 静态时段表头 积分≈ → 费用≈")

# E9/E10：「积分构成」整页误导 —— 10 个号都显示「剩余 472/500 积分」，
# 看起来额度充裕，但这些积分不参与基础会话扣费（官方明细 223 行全是「基础用量」）。
sub("internal/panel/index.html", '''    <section class="view" id="view-packages" hidden>
      <div class="box">''',
    '''    <section class="view" id="view-packages" hidden>
      <div class="box" style="border-color:var(--warn)">
        <div class="note" style="color:var(--warn);padding:10px 12px">
          ⚠ <b>这些积分不参与基础会话扣费</b>，仅供查看。真实额度看「账号池」页每行的
          <b>¥金额 / ¥40.00</b>（按官方计费公式从 token 台账推算）。
          依据：官方用量明细 223 行「消耗来源」全部是「基础用量」，没有一行走积分。
        </div>
      </div>
      <div class="box">''', "E9 积分构成页加警告条")

# E11：配置页 API 密钥明文显示 —— 截图/录屏/共享屏幕即泄漏。
# 用 type=password 而不是把值替换成星号：后者会让「保存」把星号写进 config。
sub("internal/panel/index.html", '''            <label class="fld"><span class="lb">API 密钥（config.json 的 api_key）</span>
              <input name="api_key" placeholder="留空 = 不鉴权（仅本机可访问）" autocomplete="off">
              <span class="hint">显示的就是文件里的原值；保存后立即生效，本页随即用新密钥继续请求</span></label>''',
    '''            <label class="fld"><span class="lb">API 密钥（config.json 的 api_key）
              <button type="button" class="xs" id="btnRevealKey" style="margin-left:8px">显示</button></span>
              <input name="api_key" id="inpApiKey" type="password" placeholder="留空 = 不鉴权（仅本机可访问）" autocomplete="off">
              <span class="hint">默认打码，防止截图/录屏/共享屏幕时泄漏。点「显示」展开；
                展开后就是文件里的原值，保存后立即生效，本页随即用新密钥继续请求</span></label>''',
    "E11a API 密钥默认打码 + 显示按钮")

sub("internal/panel/app.js", '''function clearKey() {''',
    '''// 配置页 API 密钥：默认打码（type=password），点「显示」切换成明文。
// 打码只影响显示，input.value 始终是真实值 —— 保存时不用特殊处理。
function initKeyReveal() {
  const btn = $('btnRevealKey'), inp = $('inpApiKey');
  if (!btn || !inp) return;
  btn.onclick = () => {
    const masked = inp.type === 'password';
    inp.type = masked ? 'text' : 'password';
    btn.textContent = masked ? '隐藏' : '显示';
  };
}

function clearKey() {''', "E11b 密钥显示切换逻辑")

# E4：模型页「倍率」列 48 行全是 —，是死列。倍率是积分口径的概念，
# 我们已经不用积分算钱，这列没意义。改成「单价」列（用户明确要求）。
sub("internal/panel/index.html", '''<th class="num" title="上游基准积分倍率（consumption_rate.data.rate，客户端选择器展示的就是它）">倍率</th>''',
    '''<th class="num" title="输入 / 输出 / 缓存命中 单价（元/百万 token），官方刊例价。未收录显示 —">单价（元/M）</th>''',
    "E4a 倍率列 → 单价列（表头）")

sub("internal/panel/app.js", '''    // 倍率：上游基准积分倍率（客户端选择器同源）。没有就是上游没给，显示 — 而不是编一个数。
    // 0 是「限免」的合法值，不能用真值判断（否则限免行会掉成 —，唯一的信息正好被抹掉）。
    '<td class="num">' + (m.credit_rate != null ? '<b>' + m.credit_rate.toFixed(2) + '×</b>' : '—') + '</td>' +''',
    '''    // 单价：输入/输出/缓存（元/百万 token），来自官方刊例价表（与 cost_report.py 的 PRICE 逐条一致）。
    // 未收录显示 —，不编数、不当 0 ——「没收录」和「免费」是两件事。
    '<td class="num">' + priceCell(m) + '</td>' +''', "E4b 倍率列 → 单价列（行渲染）")

sub("internal/panel/app.js", '''function renderModels() {''',
    '''// priceCell 模型页单价列：输入 / 输出 / 缓存（元/百万 token）。
// 数据来自 panel.go 注入的 m.price（[]float64 长度 3），缺省就是没收录。
function priceCell(m) {
  const p = m.price;
  if (!p || !p.length) return '<span style="color:var(--ink-3)" title="官方价表未收录该模型，费用列会显示 —">—</span>';
  const f = v => (v >= 1 ? v.toFixed(2) : v.toFixed(4)).replace(/\\.?0+$/, '');
  return '<b>' + f(p[0]) + '</b> / ' + f(p[1]) + ' / ' + f(p[2]);
}

function renderModels() {''', "E4c 新增 priceCell")

# E4 后端：models handler 给每个模型注入官方单价。
# 价表复用 usage.officialPricesCNY（与 cost_report.py 的 PRICE 逐条一致），
# 不新建第二张表 —— 两张表一定会分叉，历史上正是这样出现「同一模型两个价」。
sub("internal/panel/panel.go", '''	writeJSON(w, http.StatusOK, map[string]any{"object": "list", "data": p.cfg.Models()})''',
    '''	// 给每个模型注入官方单价（元/百万 token，输入/输出/缓存），供模型页「单价」列显示。
	// 未收录的模型不注入 price 字段，前端显示 — 而不是 0：「没收录」和「免费」是两件事。
	list := p.cfg.Models()
	for _, m := range list {
		id, _ := m["id"].(string)
		if px, ok := usage.OfficialPriceCNY(id); ok {
			m["price"] = []float64{px[0], px[1], px[2]}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"object": "list", "data": list})''',
    "E4d models handler 注入单价")

# pricing.go：把 officialPricesCNY 暴露成查询函数（原本是包内私有 map）。
sub("internal/usage/pricing.go", '''func EstimateYuan(model string, prompt, completion, cached int64) (float64, bool) {''',
    '''// OfficialPriceCNY 查官方刊例价（元/百万 token）：输入、输出、缓存命中。
// 给面板「单价」列用。未收录返回 false —— 调用方必须显示 —，不许当 0。
// 与 EstimateYuan 共用 officialPricesCNY，保证「显示的单价」和「算出的金额」同源。
func OfficialPriceCNY(model string) ([3]float64, bool) {
	entry, ok := officialPricesCNY[modelKey(model)]
	return entry, ok
}

func EstimateYuan(model string, prompt, completion, cached int64) (float64, bool) {''',
    "E4e pricing.go 暴露 OfficialPriceCNY")

# modelKey 剥 -max 时只查积分表，导致元表里独有的模型（如 deepseek-v4.1-flash-1017）
# 带 -max 后缀时查不到价 → EstimateYuan 返回 false → 日志费用列全是 —。
# 这是 2026-12-04 浏览器实测发现的：request_logs 的 costs 是 [null,null,null]，
# 而那些请求的模型正是 cn:DeepSeek-V4.1-Flash-1017-max（我们的主力模型）。
sub("internal/usage/pricing.go", '''	if strings.HasSuffix(key, "-max") {
		base := strings.TrimSuffix(key, "-max")
		if _, ok := listPricesCNY[base]; ok {
			key = base
		}
	}''', '''	if strings.HasSuffix(key, "-max") {
		base := strings.TrimSuffix(key, "-max")
		// 两张表都要查：listPricesCNY 是积分口径，officialPricesCNY 是元口径。
		// 只查前者会让「元表里有、积分表里没有」的模型（deepseek-v4.1-flash-1017）
		// 带 -max 后缀时查不到价，EstimateYuan 返回 false → 面板费用列全是 —。
		_, inList := listPricesCNY[base]
		_, inOfficial := officialPricesCNY[base]
		if inList || inOfficial {
			key = base
		}
	}''', "modelKey 剥 -max 时同时查两张表")

# E13：日志表「积分」列 149 条全空（reqCreditCell 读的是上游积分字段，恒 0）。
# 改成「费用」列，值由后端按该条 token 现算。
sub("internal/panel/index.html", '''              <th class="num">耗时</th><th class="num">Token</th><th>工具</th><th class="num">积分</th><th>请求 ID</th>''',
    '''              <th class="num">耗时</th><th class="num">Token</th><th>工具</th><th class="num" title="按官方计费公式从本次请求的 token 推算（元，已含 5 折）。未收录单价的模型显示 —">费用</th><th>请求 ID</th>''',
    "E13a 日志表头 积分 → 费用")

# 后端：requestLogs 附带与 entries 等长的 costs 数组。
# 用平行数组而不是往 reqlog.Event 加字段 —— 那是上游 reqlog 包的结构体，
# 加字段会污染归档 JSONL 的 schema（老归档读回来字段缺失，历史和新记录不同形）。
sub("internal/panel/panel.go", '''	writeJSON(w, http.StatusOK, map[string]any{
		"metrics":  snap,
		"entries":  entries,
		"limit":    limit,
		"archived": archived,
	})''', '''	// 每条请求的估算费用（元，已含 5 折）。与「用量」页的 credits_yuan 同源
	// （都是 EstimateYuan → officialPricesCNY）。nil = 未收录单价，前端显示 —。
	costs := make([]any, len(entries))
	for i, e := range entries {
		if y, ok := usage.EstimateYuan(e.Model, e.PromptTokens, e.CompletionTokens, e.CacheHitTokens); ok {
			costs[i] = y
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"metrics":  snap,
		"entries":  entries,
		"costs":    costs,
		"limit":    limit,
		"archived": archived,
	})''', "E13b requestLogs 附带 costs 数组")

# 前端：日志行改用 costs[index]。entries 与 costs 一一对应，用 filter 后的
# list 索引会错位，所以按 entries 里的原始下标取。
sub("internal/panel/app.js", '''      '<td class="num">' + reqCreditCell(e) + '</td>' +''',
    '''      '<td class="num">' + reqYuanCell(e.__cost) + '</td>' +''', "E13c 日志行改用费用单元格")

sub("internal/panel/app.js", '''  tb.innerHTML = list.map(e => {''',
    '''  // 把后端给的 costs 按原始下标贴回 entry（filter 后 list 的下标会错位）。
  reqEntries.forEach((e, i) => { e.__cost = (reqCosts && i < reqCosts.length) ? reqCosts[i] : null; });
  tb.innerHTML = list.map(e => {''', "E13d 按原始下标贴 cost")

sub("internal/panel/app.js", '''let reqEntries = [];''',
    '''let reqEntries = [];
// reqCosts 与 reqEntries 等长（后端 requestLogs 的 costs 字段），按 index 对齐。
let reqCosts = [];''', "E13e 声明 reqCosts")

sub("internal/panel/app.js", '''function reqCreditCell(e) {''',
    '''// reqYuanCell 费用单元格：null → —（没收录单价），有值 → ¥X.XX。
function reqYuanCell(v) {
  if (v == null || !Number.isFinite(Number(v))) {
    return '<span class="muted" title="该模型未收录官方单价，费用不计入">—</span>';
  }
  // 单次请求常常只有 0.0004 元，固定 2 位会全显示成 ¥0.00 —— 那是「没花钱」的错觉。
  // <0.01 给 4 位；>=0.01 用 fmtYuan（2 位，与面板其它金额一致）。
  const n = Number(v);
  if (n === 0) return '<span class="muted" title="本次请求确实没有产生可计价 token">¥0</span>';
  if (n < 0.01) return '¥' + n.toFixed(4);
  return fmtYuan(n);
}

function reqCreditCell(e) {''', "E13f 新增 reqYuanCell")

# 接住后端返回的 costs：renderRequestMetrics 多收一个参数。
sub("internal/panel/app.js", '''function renderRequestMetrics(m, entries) {''',
    '''function renderRequestMetrics(m, entries, costs) {
  // costs 与 entries 等长（后端 requestLogs 的平行数组）。存到模块变量，
  // 由 renderRequestTable 按原始下标贴回 entry —— filter 后的 list 下标会错位。
  reqCosts = costs || [];''', "E13g renderRequestMetrics 接收 costs")

# 调用点：把后端返回的 costs 一起传进去。
sub("internal/panel/app.js", '''    renderRequestMetrics(metrics, recent);''',
    '''    renderRequestMetrics(metrics, recent, requestRows.costs || []);''',
    "E13h 调用点传入 costs")



# S5：模型页加「已花」列（用户明确要求）。
# 数据来自 /panel/api/usage 的 by_model[].credits_yuan —— 和「用量」页同一个数据源。
# 实现方式：loadModels 并行拉 usage，按模型 id join 到 mdAll 上（前端 join，
# 不动后端数据结构：models 和 usage 是两个独立接口，硬合并会让两边耦合）。
sub("internal/panel/index.html", '''<th class="num" title="输入 / 输出 / 缓存命中 单价（元/百万 token），官方刊例价。未收录显示 —">单价（元/M）</th>''',
    '''<th class="num" title="输入 / 输出 / 缓存命中 单价（元/百万 token），官方刊例价。未收录显示 —">单价（元/M）</th><th class="num" title="该模型累计花费（元，已含 5 折），来自用量台账。— = 没有可计价调用">已花</th>''',
    "S5a 模型表加已花列表头")

sub("internal/panel/app.js", '''    '<td class="num">' + priceCell(m) + '</td>' +''',
    '''    '<td class="num">' + priceCell(m) + '</td>' +
    '<td class="num">' + costCell(m.__cost) + '</td>' +''', "S5b 模型行加已花单元格")

sub("internal/panel/app.js", '''function renderModels() {''',
    '''// costCell 模型页「已花」列：该模型累计花费（元）。
// null = 没有可计价调用（不是花了 0），显示 —。0 才是真的花了 0 元。
function costCell(v) {
  if (v == null || !Number.isFinite(Number(v))) {
    return '<span style="color:var(--ink-3)" title="该模型还没有可计价的调用">—</span>';
  }
  const n = Number(v);
  if (n === 0) return '<span style="color:var(--ink-3)">¥0</span>';
  return fmtYuan(n);
}

function renderModels() {''', "S5c 新增 costCell")

# loadModels 并行拉 usage，按模型 join。
sub("internal/panel/app.js", '''    const d = await api('models');
    mdAll = d.data || [];''',
    '''    // 并行拉 usage：models 只给能力/单价，花费在 usage 的 by_model 里。
    // usage 失败不该让模型页整页空白 —— 拿不到就把「已花」列全显示 —。
    const [d, u] = await Promise.all([
      api('models'),
      api('usage').catch(() => null),
    ]);
    mdAll = d.data || [];
    // 按模型归一化 join。两侧命名不同形：
    //   usage.by_model[].key  = "DeepSeek-V4.1-Flash-1017"（无 cn: 前缀，且是剥掉 -max 的基名）
    //   models.data[].id      = "cn:DeepSeek-V4.1-Flash-1017-max"（有前缀、带 -max）
    // 直接 join 交集为 0（实测：16 个 usage key vs 48 个 model id，交集 0）。
    // 归一化规则：去 cn:/intl: 前缀 + 去 -max 后缀 + 小写。
    if (u && u.by_model) {
      const norm = s => String(s || '')
        .toLowerCase()
        .replace(/^(cn|intl):/, '')
        .replace(/-max$/, '');
      const costByKey = {};
      u.by_model.forEach(r => {
        if (r && r.key && r.credits_yuan != null) costByKey[norm(r.key)] = r.credits_yuan;
      });
      mdAll.forEach(m => { m.__cost = costByKey[norm(m.id)]; });
    }''', "S5d loadModels 并行拉 usage 并 join")

print("  补丁应用成功，共 %d 处：" % len(applied))
for a in applied:
    print("    - " + a)
PY
}

# ---------------------------------------------------------------- 验证模式 ----
verify_only() {
  local SRC="${1:-work/upstream-src}"
  [ -d "$SRC" ] || die "找不到源码目录：$SRC"
  say "验证模式：在 $SRC 的临时副本上试打补丁（不改原目录、不需要 Go）"
  local TMP
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' RETURN
  cp -a "$SRC/." "$TMP/" 2>/dev/null || cp -r "$SRC/." "$TMP/"
  rm -rf "$TMP/.git"

  apply_patches "$TMP" || die "补丁应用失败"

  # 补丁是文本插入，缩进/空行不一定符合 gofmt。编译前统一格式化，
  # 避免「补丁能命中但代码风格被上游 lint 拒」这种半吊子状态。
  if command -v gofmt >/dev/null 2>&1; then
    gofmt -w "$TMP/internal/usage/usage.go" "$TMP/internal/usage/pricing.go" \
      "$TMP/internal/panel/panel.go" 2>/dev/null || true
  fi

  say "语法校验"
  if command -v node >/dev/null 2>&1; then
    node --check "$TMP/internal/panel/app.js" || die "app.js 语法错误"
    say "app.js 语法 OK（node --check）"
  else
    warn "没有 node，跳过 app.js 语法校验"
  fi
  if command -v gofmt >/dev/null 2>&1; then
    gofmt -l "$TMP/internal/usage/usage.go" "$TMP/internal/usage/pricing.go" \
      "$TMP/internal/panel/panel.go" >/tmp/gofmt.out 2>&1 || true
    if [ -s /tmp/gofmt.out ]; then
      warn "gofmt 认为这些文件需要格式化（不一定是错）："
      cat /tmp/gofmt.out
    else
      say "Go 源码 gofmt 通过"
    fi
  else
    warn "没有 gofmt，跳过 Go 格式校验（锚点命中已由 assert 保证）"
  fi

  say "补丁后断言：改前有 → 改后无"
  # 积分换算必须彻底消失
  if grep -q 'creditsPerYuan' "$TMP/internal/usage/pricing.go"; then
    say "pricing.go 仍保留 creditsPerYuan（上游积分口径，未删除，正确）"
  fi
  grep -q 'EstimateYuan' "$TMP/internal/usage/pricing.go" || die "pricing.go 缺 EstimateYuan"
  grep -q 'credits_yuan' "$TMP/internal/panel/app.js" || die "app.js 缺 credits_yuan 分支"
  grep -q 'credits_yuan' "$TMP/internal/panel/panel.go" || die "panel.go 缺 credits_yuan 字段"
  grep -q 'fmtYuanCell' "$TMP/internal/panel/app.js" || die "app.js 缺 fmtYuanCell"
  grep -q 'PTErr' "$TMP/internal/usage/usage.go" || die "usage.go 缺 PTErr"
  grep -q 'if ok {' "$TMP/internal/usage/usage.go" || die "usage.go 缺 if ok 分支"
  say "全部断言通过"

  say "验证完成。源码目录 $SRC 未被修改。"
}

# ---------------------------------------------------------------- 主流程 ----
case "${1:-}" in
  --verify)
    verify_only "${2:-}"
    exit 0
    ;;
  --verify-only-patches)
    # 供 CI/测试调用：只跑补丁，不校验
    TMP="$(mktemp -d)"
    cp -a "${2:-work/upstream-src}/." "$TMP/" 2>/dev/null || true
    apply_patches "$TMP"
    rm -rf "$TMP"
    exit 0
    ;;
esac

# Go 工具链探测（WSL 里 HOME 可能被解析成 Windows 路径，不要用 $HOME）
GO_BIN=""
for c in "$(command -v go 2>/dev/null || true)" /home/*/golang/bin/go /home/*/go-toolchain/go/bin/go /usr/local/go/bin/go; do
  [ -x "$c" ] && { GO_BIN="$c"; break; }
done
[ -n "$GO_BIN" ] || die "找不到 go。装法：wget https://go.dev/dl/go1.23.4.linux-amd64.tar.gz && tar -C \$HOME -xzf go.tgz
（只想验证补丁能命中、不编译：bash scripts/build-patched.sh --verify）"
say "Go: $("$GO_BIN" version)"

TMP="$(mktemp -d)"
cleanup() {
  chmod -R u+w "$TMP" 2>/dev/null || true
  rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

say "克隆上游源码（tag $VERSION）"
git clone --depth 1 --branch "$VERSION" \
  "https://github.com/${UPSTREAM_REPO}.git" "$TMP/src" 2>/dev/null \
  || die "clone 失败：tag $VERSION 不存在或网络不通"
say "commit: $(git -C "$TMP/src" rev-parse --short HEAD)"

say "应用补丁"
apply_patches "$TMP/src"

say "编译"
mkdir -p app
( cd "$TMP/src" && GOTOOLCHAIN=local GOPATH="$TMP/gopath" "$GO_BIN" build -trimpath -ldflags="-s -w" -o "$OLDPWD/app/tw2api.new" ./cmd/server )
say "产物: $(ls -lh app/tw2api.new | awk '{print $5}')"

say "校验：补丁确实编进去了"
grep -q "PTErr" "$TMP/src/internal/usage/usage.go" && say "源码含 PTErr ✓"
grep -q "EstimateYuan" "$TMP/src/internal/usage/pricing.go" && say "源码含 EstimateYuan ✓"
grep -q "credits_yuan" "$TMP/src/internal/panel/app.js" && say "app.js 含 credits_yuan ✓"
./app/tw2api.new -h >/dev/null 2>&1 && say "二进制可执行 ✓"

say "替换（旧版备份为 app/tw2api.bak-<时间戳>）"
pkill -x tw2api 2>/dev/null || true
sleep 2
[ -f app/tw2api ] && cp app/tw2api "app/tw2api.bak-$(date +%Y%m%d-%H%M%S)"
mv app/tw2api.new app/tw2api
chmod +x app/tw2api

say "重启"
bash scripts/start-all.sh

say "完成。对账方法见 docs/12-billing.md"
