// pricing.go TRAE 单请求积分推算（**估算**，不是上游回报值）。
//
// 上游 token_usage 帧里没有积分字段（实测只有 token 数），所以单请求积分只能按官方计费
// 公式推算，展示层一律带「≈」。推算值与单价表的出处、实测方法见下，改价先读这一段。
//
// 公式（官方 docs.trae.cn/enterprise_billing-items）：
//
//	积分 = (输入 token − 缓存命中 token) × 输入单价
//	     + 输出 token × 输出单价
//	     + 缓存命中 token × 缓存单价
//
// 单价单位「积分 / 百万 token」，由官方刊例价（元 / 百万）乘 40 得积分；部分模型有账号
// 身份补贴 / 限时活动 / 闲时折扣，刊例价会高估，走 discount/override 两档修正。
//
// 数据来源：RobbsLuo/Coding2API 的 src/provider/trae/pricing.py（MIT），由其
// scripts/probe_trae_credit_rate.py 实测反推（探额度 → 发一次最小对话 → 再探额度，
// 差值 / token 数 = 该模型积分/百万；多模型多轮拟合）。**那是他家账号的实测值**，
// 账号身份不同（会员补贴 / 闲时折扣）会变 → 本仓用 TestProbeLiveCreditRate 自查，
// 对不上就改本文件的表，不要改公式。
package usage

import "strings"

// listPricesCNY 官方刊例价（元 / 百万 token）：(输入, 输出, 缓存命中)。
// key = TRAE 模型 id 小写。
var listPricesCNY = map[string][3]float64{
	"doubao-seed-evolving":       {6.0, 30.0, 1.2},
	"doubao-seed-2.1-pro":        {6.0, 30.0, 1.2},
	"doubao-seed-2.1-turbo":      {3.0, 15.0, 0.6},
	"doubao-seed-2.0-code":       {3.2, 16.0, 0.64},
	"step-5-preview":             {7.0, 20.0, 0.35},
	"glm-5.3-flash":              {0.8, 2.8, 0.23},
	"glm-5.3":                    {8.0, 28.0, 2.0},
	"glm-5.2":                    {8.0, 28.0, 2.0},
	"glm-5":                      {4.0, 18.0, 1.0},
	"minimax-m3":                 {2.1, 8.4, 0.42},
	"qwen3.8-max":                {12.0, 36.0, 2.4},
	"qwen-3.7-plus":              {2.0, 8.0, 0.4},
	"kimi-k3":                    {20.0, 100.0, 2.0},
	"kimi-k2.8-preview":          {6.5, 27.0, 1.7},
	"kimi-k2.7-code":             {6.5, 27.0, 1.3},
	"kimi-k2.6":                  {6.5, 27.0, 1.3}, // 官方未单列，实测系数同 k2.7-code
	"deepseek-v4.1-flash":        {2.0, 8.0, 0.04},
	"deepseek-v4-pro":            {4.8, 9.6, 0.4}, // 活动价
	"deepseek-v4-pro-official":   {9.0, 27.0, 0.3},
	"deepseek-v4-flash":          {3.0, 9.0, 0.1},
	"deepseek-v4-flash-official": {3.0, 9.0, 0.1},
	// ── 以下 2026-10-27 补齐：上游 /v1/models 有、本表缺失的模型 ──
	// 无官方刊例，按 credit_rate / glm-5.3(0.78) 比例从 glm-5.3 刊例(8/28/2)推算；
	// 与上游 credit_rate 同源（都是 Trae 定价的相对系数），误差待实测校准。
	"glm-5.1":            {8.5, 29.8, 2.13},  // rate 0.83
	"glm-5.3-flashx":     {3.2, 7.1, 0.8},    // rate 0.31；输出 7.1 为探针实测（两次独立一致 284积分/M），含 -max 同价
	"glm-5v-turbo":       {4.0, 18.0, 1.0},   // rate 缺失，按 glm-5 近似
	"kimi-k2.5":          {6.5, 27.0, 1.3},   // rate 缺失，按 k2.6 近似
	"kimi-k3.1-pro":      {12.3, 43.1, 3.08}, // rate 1.2（含 -max 同价）
	"mimo-v2.6-flash":    {0.6, 2.1, 0.15},   // rate 0.06（含 -max 同价）
	"mimo-v2.6-pro":      {1.5, 5.4, 0.38},   // rate 0.15（含 -max 同价）
	"minimax-m2.7":       {2.8, 9.7, 0.69},   // rate 0.27（含 -max 同价）
	"minimax-m3.1-flash": {0.9, 3.2, 0.23},   // rate 0.09（含 -max 同价）
	"qwen-3.5":           {2.7, 9.3, 0.67},   // rate 0.26
	"qwen-3.6-plus":      {2.7, 9.3, 0.67},   // rate 0.26
	"qwen3.8-flash":      {0.8, 2.9, 0.21},   // rate 0.08（含 -max 同价）
	"doubao-seed-code":   {0.6, 2.1, 0.15},   // rate 0.06
}

// creditsPerYuan 元 → 积分的换算（官方元价 × 40 = 积分 / 百万）。
const creditsPerYuan = 40.0

// measuredDiscount 实测有效折扣（官方价 × 40 × 折扣）。
// glm-5.2/5.3：会员专属补贴，实测 0.675（输入/输出/缓存一致）。
var measuredDiscount = map[string]float64{
	"glm-5.2": 0.675,
	"glm-5.3": 0.675,
}

// measuredOverride 实测有效价（积分 / 百万），优先于上面两档——刊例 × 折扣与实际对不上时用。
//   - deepseek-v4.1-flash：缓存命中价是刊例的 ~1.75 倍；该模型缓存占输入 ≈99%，
//     按刊例算会把整体积分低估约一半（实测全量 229 → 449）。
//   - doubao-seed-2.1-pro：实测三档同比例约为刊例的 0.104，数值可疑但稳定，先按实测。
var measuredOverride = map[string][3]float64{
	"deepseek-v4.1-flash": {28.0, 112.0, 2.8},
	"doubao-seed-2.1-pro": {24.87, 124.4, 4.93},
}

// modelKey 把网关的模型标识归一成价目表的键：去空白、转小写，并剥掉 CN 域前缀。
//
// 为什么要剥 "cn:"：同一条请求在网关里有两种入账形态——resolveModel 之后是裸名
// （glm-5.2），而按入站原样记录时带域前缀（cn:glm-5.2）。不归一就会出现「同一个模型
// 一半请求有积分估算、一半没有」的错觉。**intl: 不剥**：国际版与 CN 的计费口径不同，
// 价目表里只有人民币价，拿 CN 价去估国际版等于编数（宁可不估）。
func modelKey(model string) string {
	key := strings.ToLower(strings.TrimSpace(model))
	key = strings.TrimPrefix(key, "cn:")
	// -max 变体与基础版同价（上游 credit_rate 相同，max 只扩上下文不改单价）：
	// 剥掉后缀让 kimi-k3-max 等落到基础版价目上，避免整类请求积分显示 —。
	// qwen3.8-max 本名以 -max 结尾，不能误剥——只剥「基名也是表内模型」的后缀。
	if strings.HasSuffix(key, "-max") {
		base := strings.TrimSuffix(key, "-max")
		// 两张表都要查：listPricesCNY 是积分口径，officialPricesCNY 是元口径。
		// 只查前者会让「元表里有、积分表里没有」的模型（deepseek-v4.1-flash-1017）
		// 带 -max 后缀时查不到价，EstimateYuan 返回 false → 面板费用列全是 —。
		_, inList := listPricesCNY[base]
		_, inOfficial := officialPricesCNY[base]
		if inList || inOfficial {
			key = base
		}
	}
	return key
}

// EffectivePrices 模型 → 积分单价 (输入, 输出, 缓存命中) / 百万 token；未收录返回 false。
// 优先级：实测覆盖 > 刊例 × 40 × 折扣 > 刊例 × 40。
func EffectivePrices(model string) ([3]float64, bool) {
	key := modelKey(model)
	if v, ok := measuredOverride[key]; ok {
		return v, true
	}
	entry, ok := listPricesCNY[key]
	if !ok {
		return [3]float64{}, false
	}
	f := creditsPerYuan * discountOf(key)
	return [3]float64{entry[0] * f, entry[1] * f, entry[2] * f}, true
}

func discountOf(key string) float64 {
	if d, ok := measuredDiscount[key]; ok {
		return d
	}
	return 1.0
}

// EstimateCredit 按官方公式推算一组 token 的积分（≈，4 位小数）。
// 模型未收录或没给输入 token 时返回 false —— 宁可不显示，也不拿错单价误导。
// cached 会被夹进 [0, prompt]：上游没报时传 0。
func EstimateCredit(model string, prompt, completion, cached int64) (float64, bool) {
	prices, ok := EffectivePrices(model)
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
	total := float64(prompt-cached)*prices[0] + float64(completion)*prices[1] + float64(cached)*prices[2]
	return round4(total / 1e6), true
}

// officialPricesCNY 官方刊例价（元 / 百万 token）：输入 / 输出 / 缓存命中。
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
	// GLM-5.4 用**官方价** 8/28/2。
	//
	// 曾经这里写 6/30/1.2（豆包价），因为 2026-12-05 之前 TRAE 把 glm-5.4 路由到
	// Doubao-Seed-Evolving（两份官方账单坐实）。R35 修好路由后已实测：
	//   11139 号 3 次调用，账单记 **GLM-5.4**，金额 ¥0.0123
	//   = 43×8 + 426×28（折后 token × 8/28/2）→ 完全吻合。
	// 所以改回官方价，并删掉 billModelAliasCNY 里的 glm-5.4 映射。
	"glm-5.4":          {8, 28, 2},
	"glm-5.3-flashx":   {2, 7, 0.57},
	"glm-5.3-flash":    {0.8, 2.8, 0.23},
	"glm-5.3":          {8, 28, 2},

	// R36 补上：官方价表 5/20/0.3，2026-12-05 用 11139 号账单反推验证过
	// （6 条合计 ¥0.0062 ↔ 按此价算 ¥0.006193）。之前漏抄，面板显示「未收录」。
	"minimax-m4":         {5, 20, 0.3},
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

// priceTiersCNY 分档定价：官方按「输入上下文长度」分段收价。
//
// 官方价表里只有两个模型分档（docs/upstream/trae-docs/native/billing-items-2026-12-05.md）：
//
//	Doubao-Seed-Code  0-32k 1.2/8/无缓存   32k-128k 1.4/12/无缓存   128k-256k 2.8/16/无缓存
//	MiniMax-M3        0-512k 2.1/8.4/0.42  512k-1M 4.2/16.8/0.84
//
// 为什么单独一张表：officialPricesCNY 是「模型 → 一个价」，装不下「同模型多个价」。
// 只取第一档会让长上下文请求少算最多 2.33 倍（Doubao-Seed-Code 2.8 vs 1.2）。
//
// 结构：模型 → [[输入上限, 输入价, 输出价, 缓存价], ...]，上限升序。
// 与 scripts/cost_report.py 的 PRICE_TIERS 是同一份事实，改一处必须两处一起改。
//
// 2026-12-05 实测：这两个模型当前都没有长上下文调用（Doubao-Seed-Code 零调用，
// MiniMax-M3 最大单次输入 840 token），所以这是修潜在 bug，不是修已发生的错账。
var priceTiersCNY = map[string][][4]float64{
	"doubao-seed-code": {
		{32768, 1.2, 8, 0},
		{131072, 1.4, 12, 0},
		{262144, 2.8, 16, 0},
	},
	"minimax-m3": {
		{524288, 2.1, 8.4, 0.42},
		{1048576, 4.2, 16.8, 0.84},
	},
}

// priceCNYFor 按输入 token 数取单价（分档优先，其次平铺表）。
//
// prompt 传 0/负数（不知道输入长度）时取第一档 —— 保守估计：
// 宁可少算也不编中间值，而面板展示单价时本来就只能显示一档。
func priceCNYFor(key string, prompt int64) ([3]float64, bool) {
	if tiers, ok := priceTiersCNY[key]; ok && len(tiers) > 0 {
		if prompt <= 0 {
			t := tiers[0]
			return [3]float64{t[1], t[2], t[3]}, true
		}
		for _, t := range tiers {
			if float64(prompt) <= t[0] {
				return [3]float64{t[1], t[2], t[3]}, true
			}
		}
		last := tiers[len(tiers)-1]
		return [3]float64{last[1], last[2], last[3]}, true
	}
	entry, ok := officialPricesCNY[key]
	return entry, ok
}

// billModelAliasCNY 请求模型名 → TRAE 官方账单名。
//
// 为什么需要：**请求的模型名不等于 TRAE 实际跑的模型**（AGENTS.md 第 19 条）。
// 网关返回的 `model: glm-5.4-max` 只是回显请求，TRAE 账单里记的是它自己解析出的名字。
// 价表按账单名收价，所以两个名字必须能对上，否则金额永远对不上账单。
//
// key/value 都是 modelKey 归一后的形态（小写、去 cn: 前缀、去 -max 后缀）。
// 只有**实测确认错路由**的模型才进这张表；不在表里 = 按请求名计费，这是正常情况。
// 当前为空表。
//
// 历史：2026-12-05 上午这里曾放过 "glm-5.4": "doubao-seed-evolving"。
// 当时的证据很硬：问模型「你是什么模型」答「豆包」、26 号账号账单 197 条记在
// Doubao-Seed-Evolving 名下 ¥32.6419、同窗口 196 条 glm-5.4-max token 逐条相等、
// 金额按豆包价 ¥32.6385（差 0.003）按 GLM 价 ¥52.05（差 60%）。
//
// 但那个错路由的**根因是我们自己的 FetchModels 少拉了两个 function 面**
// （见 internal/upstream/client.go 的 R35 注释）。R35 修好之后：
//   11139 号 3 次 cn:glm-5.4，账单记 **GLM-5.4**，金额 ¥0.0123
//   = 43×8 + 426×28（折后 token × 官方 8/28/2）→ 完全吻合。
// 所以映射删除、价表改回 8/28/2（R38）。历史证据保留在 docs/PROBLEMS P-01。
//
// 将来若又发现错路由：往这里加一条，并同步 scripts/cost_report.py 的 BILL_MODEL_MAP
// 与 internal/panel/app.js 的 BILL_MODEL_ALIAS —— 三处必须一起改，--verify 会断言。
var billModelAliasCNY = map[string]string{}

// billModelKey 把请求模型名换成 TRAE 账单名（用于查价）。
// 不在映射表里就原样返回 —— 绝大多数模型走这条路，不是异常。
func billModelKey(model string) string {
	key := modelKey(model)
	if alias, ok := billModelAliasCNY[key]; ok {
		return alias
	}
	return key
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
// OfficialPriceCNY 查官方刊例价（元/百万 token）：输入、输出、缓存命中。
// 给面板「单价」列用。未收录返回 false —— 调用方必须显示 —，不许当 0。
// 与 EstimateYuan 共用 officialPricesCNY + billModelKey，保证「显示的单价」和
// 「算出的金额」同源：glm-5.4 的单价列也显示豆包价 6/30/1.2，不会出现
// 「单价显示 8/28/2 但已花按 6/30/1.2 算」的自相矛盾。
func OfficialPriceCNY(model string) ([3]float64, bool) {
	entry, ok := officialPricesCNY[billModelKey(model)]
	return entry, ok
}

func EstimateYuan(model string, prompt, completion, cached int64) (float64, bool) {
	return EstimateYuanKnown(model, prompt, completion, cached, true)
}

// EstimateYuanKnown 与 EstimateYuan 同公式，多一个 cacheKnown 开关。
//
// cacheKnown=false 表示**缓存数据不可信**（见 usage.go 聚合入口的判据）。
// 这时**必须返回 false**，不能按 cached=0 算 —— 那会把缓存命中全当未命中，
// 而缓存单价是未命中单价的 1/50，金额会放大几十倍。
//
// 依据：2026-12-05 实测 12-02 那批 chn>0 但 ch=0 的桶，官方同一时段命中率 96.12%，
// 虚高 ¥15.39。详见 docs/12-billing.md 已知边界 6。
func EstimateYuanKnown(model string, prompt, completion, cached int64, cacheKnown bool) (float64, bool) {
	if !cacheKnown {
		return 0, false
	}
	// 查价前先换成 TRAE 账单名：错路由的模型（glm-5.4）必须按实际跑的模型收价，
	// 否则算出的金额永远对不上官方账单（AGENTS.md 第 19 条）。
	key := billModelKey(model)
	// R37 分档模型按本次输入长度选档（Doubao-Seed-Code / MiniMax-M3）。
	entry, ok := priceCNYFor(key, prompt)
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

// round4 保留 4 位小数：计费量子为 0.0004，4 位足够，也避免浮点长尾。
func round4(v float64) float64 {
	return float64(int64(v*10000+0.5)) / 10000
}
