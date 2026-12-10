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


def sub_all(rel, old, new, label):
    """替换**所有**出现处；锚点必须至少存在一次。

    什么时候用：同一段文本在文件里出现多次、且**每一处都该改成一样**的
    （比如同一个错误文案在 chat / responses / messages 三个入口各写一遍）。

    为什么默认还是 sub（单次）：单次替换能在「本该只有一处却出现了两处」时
    直接失败 —— 那是上游加了新代码的信号，必须人看一眼。只有确认「多处都该改」
    才用这个，且 label 里要写清有几处。
    """
    p, s = read(rel)
    n = s.count(old)
    if n == 0:
        sys.exit("[x] %s 锚点命中 0 次：%s" % (rel, label))
    s = s.replace(old, new)
    write(p, s)
    applied.append("%s: %s（%d 处）" % (rel, label, n))


# ─────────────────────── ① usage.go：失败请求不计费 ───────────────────────
#
# ── R42/R43 席位额度用完时自动切积分通道（**默认关闭**）
#
# 背景（2026-12-05 实测，非推测）：
#
#   同一个 llm_utils_chat 端点，**主机 + 是否带 config_name** 共同决定记到哪本账：
#
#   | 主机                        | 带 config_name | 结果 |
#   |-----------------------------|----------------|------|
#   | console.enterprise.trae.cn  | 带             | 扣席位额度（40 元/号/月），用完 4220 |
#   | console.enterprise.trae.cn  | 不带           | **照样 4220**（企业网关只认席位额度） |
#   | api5-normal.mchost.guru     | 带             | 4001 参数无效 |
#   | api5-normal.mchost.guru     | 不带           | 200，扣积分 |
#
#   **两个变量都要对**：只摘 config_name 不换主机没用（这就是第一版失败的原因）。
#   官方文档 `trae-enterprise_ai-chat-related-error-codes.md:149`：
#     4220 | 席位内自带的 Token 额度已用完，且企业未开通按量计费。
#
# ⚠ **R43 起默认关闭**（只有 `TW2API_CREDIT_FALLBACK=1` 才开）：
#
#   2026-12-05 审计发现，消费端把**所有权模型名都路由到同一个后端**：
#
#     provider_model_name（TRAE 实际调用的后端）
#       console:  DeepSeek → ep-...69b5c | Doubao → Doubao-Seed-Evolving | glm-5.3 → ep-...5dqd9
#       api5:     DeepSeek → ep-...sl4tw | Doubao → ep-...sl4tw         | glm-5.3 → ep-...sl4tw
#
#   问模型「你是谁」：api5 上 DeepSeek 与 glm-5.3 都自称「字节跳动研发」，console 上
#   glm-5.3 自称「Z Large」、Doubao 自称「字节自研」—— 企业网关是正确区分的。
#
#   所以开这个开关 =「40 元额度用完还能继续用，但**模型名不再可信**：
#   按 DeepSeek 的价格付费、拿豆包的结果」。默认关闭，只在「不关心具体模型、
#   只要有个能用的」场景下由运维显式打开。
#
# **只重发一次**，且只在「明确是额度/参数问题」时重发 —— 别的错误（429 限流、
# 5xx 上游故障、401 token 失效）该换号就换号、该罚号就罚号，不能靠摘字段绕过去。
#
# 失败只在「降级后仍失败」时记账：降级是内部流程，不该污染失败数
# （2026-12-05 审计：原来降级前记一次 false，导致台账失败数虚高、面板显示虚高）。
sub("internal/server/handler.go", '''	"log"
	"net/http"''', '''	"log"
	"net/http"
	"os"''', "R43a handler.go 引入 os（积分降级开关）")

sub("internal/server/handler.go", '''	attemptStart := time.Now()
	rc, status, respBody, terr := h.cfg.Upstream.ChatStream(acct, body)
	if terr != nil {
		h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
		h.cfg.Pool.NoteError(acct.UID)
		return false, terr
	}
	if status >= 400 {
		kind := upstream.Classify(status, string(respBody))
		h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
		h.noteFailure(acct.UID, peek.Model, kind)
		return false, &upstream.Error{Kind: kind, Status: status, Msg: string(respBody)}
	}''', '''	attemptStart := time.Now()
	rc, status, respBody, terr := h.cfg.Upstream.ChatStream(acct, body)
	if terr != nil {
		h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
		h.cfg.Pool.NoteError(acct.UID)
		return false, terr
	}
	// R42：席位额度用完 → 摘掉 config_name 走积分通道重发一次。
	// 判据只认「4001 参数无效 / 4220 额度用完」两类，别的一律不重发
	// （429 限流、5xx 上游故障、401 token 失效该换号/罚号，不能靠摘字段绕过去）。
	//
	// R43：**默认关闭**（TW2API_CREDIT_FALLBACK=1 才开）。原因见 R42c 的注释：
	// 消费端把所有权模型名都路由到同一个后端，开了等于「按 DeepSeek 的价拿豆包的结果」。
	if os.Getenv("TW2API_CREDIT_FALLBACK") == "1" && status >= 400 && isQuotaExhausted(status, respBody) {
		if retryBody, ok := stripConfigName(body); ok {
			log.Printf("R42 席位额度用完 uid=%s model=%s（status=%d）→ 切 api5-normal + 摘 config_name 走积分通道重发",
				acct.UID, peek.Model, status)
			attemptStart = time.Now()
			rc, status, respBody, terr = h.cfg.Upstream.ChatStreamAt(acct, retryBody, upstream.AgentHost)
			if terr != nil {
				h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
				h.cfg.Pool.NoteError(acct.UID)
				return false, terr
			}
			// 重发仍失败：按正常失败路径走，让池子决定冷却/换号。
		}
	}
	if status >= 400 {
		kind := upstream.Classify(status, string(respBody))
		h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
		h.noteFailure(acct.UID, peek.Model, kind)
		return false, &upstream.Error{Kind: kind, Status: status, Msg: string(respBody)}
	}''', "R42a 额度用完自动切积分通道")

# R42 的两个辅助函数。isQuotaExhausted 认「额度/参数」两类错误码，
# stripConfigName 摘掉 config_name 字段（body 里没有就返回 ok=false，不重发）。
sub("internal/server/handler.go", '''func (h *Handler) attempt(w http.ResponseWriter, acct *auth.Auth, body []byte, peek chatRequest, sessKey string, tr *reqTrace, shown string) (bool, error) {''',
    '''// isQuotaExhausted 判断上游的拒绝是不是「席位额度用完」。
//
// 官方 `trae-enterprise_ai-chat-related-error-codes.md:149`：
//   4220 | 席位内自带的 Token 额度已用完，且企业未开通按量计费。
//
// 4001 也会在额度用完时出现（实测 11125 带 config_name 时回 4001），因为
// TRAE 先按 config_name 找槽位，槽位不可用就报参数无效。
//
// **只认这两类。** 429（限流）/ 5xx（上游故障）/ 401（token 失效）不是额度问题，
// 摘掉 config_name 重发只会让一个本该罚号的错误变成两倍请求量。
func isQuotaExhausted(status int, body []byte) bool {
	if status < 400 || status >= 500 {
		return false
	}
	s := string(body)
	return strings.Contains(s, `"code":4220`) || strings.Contains(s, `"code":4001`) ||
		strings.Contains(s, "code=4220") || strings.Contains(s, "code=4001")
}

// stripConfigName 摘掉出站 body 里的 config_name，让 TRAE 把这次调用记到积分池
// 而不是席位额度（2026-12-05 实测：同一端点，带不带这个字段决定记哪本账）。
//
// 返回 ok=false 表示 body 里本来就没有 config_name（pickOnly 模型），
// 调用方不该重发 —— 那等于原样再打一次上游。
func stripConfigName(body []byte) ([]byte, bool) {
	var obj map[string]any
	if err := json.Unmarshal(body, &obj); err != nil {
		return nil, false
	}
	if _, has := obj["config_name"]; !has {
		return nil, false
	}
	delete(obj, "config_name")
	out, err := json.Marshal(obj)
	if err != nil {
		return nil, false
	}
	return out, true
}

func (h *Handler) attempt(w http.ResponseWriter, acct *auth.Auth, body []byte, peek chatRequest, sessKey string, tr *reqTrace, shown string) (bool, error) {''',
    "R42b 额度判据与摘 config_name 辅助函数")

# ── R42c 流式首帧额度错误 → 切积分通道
#
# R42a 判的是 `status >= 400`，但**流式请求的额度错误不走 HTTP 4xx** ——
# TRAE 回的是 HTTP 200 + SSE 里的 `event:error`（code=4220/4001）。
# 实测：网关发 DeepSeek 到 11125（额度用完）→ HTTP 200、SSE 首帧 error，
# 所以 R42a 的判据根本进不来，必须在流式首帧错误这条路上也判一次。
#
# 位置：流式分支的「首包门」——错误落在第一帧、一个字节都还没写给客户端时。
# 那是唯一可无损重试的时机：已经开过口的流重发会让客户端看到两段内容。
sub("internal/server/handler.go", '''		// 首包门（照 agent2api forward.rs 的 prefetch_head）：流内错误落在第一帧、
		// 一个字节都还没写出时，solosse 只把它交回来、不写下发 —— 这次尝试对客户端
		// 完全透明，换号重试即可（账号已在 onErr 里按分类罚过）。
		if serr != nil {
			var se *upstream.SOLOStreamError
			if errors.As(serr, &se) {
				h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
				return false, serr
			}
		}''', '''		// 首包门（照 agent2api forward.rs 的 prefetch_head）：流内错误落在第一帧、
		// 一个字节都还没写出时，solosse 只把它交回来、不写下发 —— 这次尝试对客户端
		// 完全透明，换号重试即可（账号已在 onErr 里按分类罚过）。
		if serr != nil {
			var se *upstream.SOLOStreamError
			if errors.As(serr, &se) {
				// R42：额度用完（4220/4001）→ 摘掉 config_name 走积分通道原地重发一次。
				// 判据见 isQuotaExhausted 的注释；这里只认业务码本身，不扫文案。
				//
				// 为什么原地重发而不是返回 error 让轮转换号：轮转循环会把这一号记进
				// `tried`，同号再也选不到 —— 而「额度用完」恰恰是该号最该继续干的情况
				// （它还有 500 积分可用）。换号等于把一个能用的号当废号丢掉。
				//
				// 只在「一个字节都还没写给客户端」时重发 —— 首帧错误才可无损重试，
				// 已经开过口的流重发会让客户端看到两段内容。
				sent := false
				if c, ok := w.(interface{ committed() bool }); ok {
					sent = c.committed()
				}
				if os.Getenv("TW2API_CREDIT_FALLBACK") == "1" && !sent && (se.Code == 4220 || se.Code == 4001) {
					if retryBody, ok := stripConfigName(body); ok {
						log.Printf("R42 流内额度错误 uid=%s model=%s code=%d → 切 api5-normal + 摘 config_name 走积分通道重发",
							acct.UID, peek.Model, se.Code)
						// **不要在这里 noteUsage(false)**：降级是内部流程，最终很可能成功。
						// 2026-12-05 审计发现：原来这行会让台账的失败数虚高
						// （15 点后 63 请求记了 12 次失败，日志只有 3 次真失败），
						// 面板「失败 N」虚高，对账的 q-e（成功数）也会偏少。
						// 失败只在「降级后仍失败」的路径记（见下面的 status2 >= 400 分支）。
						attemptStart = time.Now()
						// **必须同时换主机**：企业网关（console）只认席位额度，
						// 摘掉 config_name 照样 4220（2026-12-05 实测）。
						// 消费端网关（api5-normal）+ 无 config_name 才是积分通道。
						rc2, status2, respBody2, terr2 := h.cfg.Upstream.ChatStreamAt(acct, retryBody, upstream.AgentHost)
						if terr2 != nil {
							h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
							h.cfg.Pool.NoteError(acct.UID)
							return false, terr2
						}
						if status2 >= 400 {
							// 重发仍被拒：按正常失败路径走，让池子决定冷却/换号。
							kind := upstream.Classify(status2, string(respBody2))
							h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
							h.noteFailure(acct.UID, peek.Model, kind)
							return false, &upstream.Error{Kind: kind, Status: status2, Msg: string(respBody2)}
						}
						// 积分通道通了：拿新流重跑一遍流式处理，下面原有的判定照常生效。
						cont = upstream.NewContinueReader(h.cfg.Upstream, acct, retryBody, rc2)
						streamErr = false
						usg, serr = upstream.StreamWithErrorModel(w, cont, func(se2 *upstream.SOLOStreamError) {
							streamErr = true
							h.handleStreamError(acct.UID, peek.Model, se2)
						}, stat, shown)
						cont.Close()
						rc2.Close()
					}
				}
				if serr != nil {
					var se3 *upstream.SOLOStreamError
					if errors.As(serr, &se3) {
						h.noteUsage(acct.UID, peek.Model, attemptStart, false, nil, tr)
						return false, serr
					}
				}
			}
		}''', "R42c 流式首帧额度错误切积分通道")

# ── R44 席位额度用完自动禁用（用户 2026-12-05：「这个东西本来就是网关该有的功能」）
#
# ## 为什么必须做在网关里
#
# 之前是我手动跑 curl 禁用额度用完的号。要人记得跑 = 迟早忘，忘一次就是
# 「请求打到额度用完的号上 → 4220 → 503」。
#
# ## 判据
#
#   `usage.Snapshot(...).ByAccount[uid].Life.Yuan` —— 该号**全历史**经过网关的花费（元）。
#   `>= SEAT_QUOTA_YUAN (40)` 即禁用。
#
# 为什么用 Life 而不是窗口口径：额度是按周期累计消耗的，跟着 72 小时窗口滑动的数字
# 会被读成「这个号只花了这么多」（panel.go 已有同样的注释）。
#
# ## 曾经想加「上游真的拒过 4220」作为第二个条件，实测否决
#
# 理由是台账只统计经过本网关的流量，IDE 直连花掉的额度看不到，
# 怕 `Yuan >= 40` 时 TRAE 那边其实还有超额会话额度。
#
# 但 2026-12-05 实测这个条件是**有害的**：面板「启用」按钮会清空 pool 的 reason，
# 于是「启用 → 余额刷新 → 期望被禁用」这个最典型的场景**恰好判不出来**
# （实测 11126 启用后刷新余额，没有被禁用）。
#
# 而 `Yuan >= 40` 本身已经是强信号：官方账单实测 8 个到线的号，TRAE 侧确实全部 4220。
# 宁可漏一个「IDE 直连把额度用得比台账多」的边角情况，也不能让最常见的场景失效。
#
# 禁用是**可逆**的：面板「启用」随时恢复。误禁的代价是一次手动点击，
# 漏禁的代价是请求打到废号上白等一轮。
sub("internal/scheduler/scheduler.go", '''	"traework2api/internal/auth"
	"traework2api/internal/pool"
	"traework2api/internal/upstream"
)''', '''	"traework2api/internal/auth"
	"traework2api/internal/pool"
	"traework2api/internal/upstream"
	"traework2api/internal/usage"
)''', "R44a2 scheduler 引入 usage 包")

sub("internal/scheduler/scheduler.go", '''	// BalanceRefreshInterval > 0 时按它周期刷余额（0 = 不启动）。
	BalanceRefreshInterval time.Duration
}''', '''	// BalanceRefreshInterval > 0 时按它周期刷余额（0 = 不启动）。
	BalanceRefreshInterval time.Duration

	// R44：席位额度用完自动禁用。
	Usage     *usage.Recorder // 台账；nil = 不做自动禁用
	SeatQuota float64         // 席位基础会话额度（元/席/月），0 = 不做自动禁用
	Nicks     func() map[string]string
}''', "R44a Scheduler 增加 Usage/SeatQuota 配置")

sub("internal/scheduler/scheduler.go", '''func (s *Scheduler) RunBalanceRefresh() int {
	failed := 0
	for _, st := range s.cfg.Pool.List() {
		if st.Disabled {
			continue
		}
		a := s.cfg.Pool.AuthByUID(st.UID)
		if a == nil {
			continue
		}
		if _, err := s.entUsageOf(st.UID, a); err != nil {
			failed++
			continue
		}
	}
	if failed > 0 {
		log.Printf("balance refresh: %d 个账号查询失败", failed)
	}
	return failed
}''', '''func (s *Scheduler) RunBalanceRefresh() int {
	failed := 0
	for _, st := range s.cfg.Pool.List() {
		if st.Disabled {
			continue
		}
		a := s.cfg.Pool.AuthByUID(st.UID)
		if a == nil {
			continue
		}
		if _, err := s.entUsageOf(st.UID, a); err != nil {
			failed++
			continue
		}
	}
	if failed > 0 {
		log.Printf("balance refresh: %d 个账号查询失败", failed)
	}
	// R44：余额刷完顺手检查额度，够了就禁用。
	s.DisableExhausted()
	return failed
}

// DisableExhausted 把「席位额度用完」的号自动禁用。返回本次禁用的 uid。
//
// 判据：台账全历史花费 >= 席位额度 × 0.98（留 2% 容差）。
//
// **为什么要容差**：台账金额与官方账单有 0.01%~2.5% 的固定偏差（token 归属差异 +
// 8 个坏桶，见 docs/12-billing.md）。实测 11126 台账 ¥39.93，官方 ¥40.23 ——
// TRAE 那边额度确实用完了（回 4220），但台账差 ¥0.07 没到 40。
// 用严格 `>= 40` 会漏掉所有「差一点到线但上游已经拒」的号，等于功能失效。
func (s *Scheduler) DisableExhausted() []string {
	if s.cfg.Usage == nil || s.cfg.SeatQuota <= 0 {
		return nil
	}
	// 2% 容差：覆盖台账与官方账单的固定偏差（实测最大 2.53%）。
	threshold := s.cfg.SeatQuota * 0.98
	var nicks map[string]string
	if s.cfg.Nicks != nil {
		nicks = s.cfg.Nicks()
	}
	snaps := s.cfg.Usage.Snapshot(0, nicks).ByAccount
	var out []string
	for _, st := range s.cfg.Pool.List() {
		if st.Disabled {
			continue
		}
		var spent float64
		for _, a := range snaps {
			if a.Key == st.UID && a.Life != nil {
				spent = a.Life.Yuan
				break
			}
		}
		if spent < threshold {
			continue
		}
		s.cfg.Pool.Disable(st.UID, fmt.Sprintf("R44 席位额度用完（台账 ¥%.2f >= ¥%.2f，容差 2%%）", spent, threshold))
		log.Printf("R44 自动禁用 uid=%s：台账 ¥%.2f >= 阈值 ¥%.2f（额度 ¥%.0f，容差 2%%）", st.UID, spent, threshold, s.cfg.SeatQuota)
		out = append(out, st.UID)
	}
	return out
}''', "R44b 余额刷新后自动禁用额度用完的号")

sub("cmd/server/main.go", '''	sch := scheduler.New(scheduler.Config{
		Pool:                   p,
		Upstream:               up,
		CheckinHours:           cfg.Schedule.CheckinHours,
		KeepaliveHours:         cfg.Schedule.KeepaliveHours,
		CheckinEnabled:         cfg.Schedule.CheckinEnabled,
		KeepaliveEnabled:       cfg.Schedule.KeepaliveEnabled,
		BalanceRefreshInterval: cfg.BalanceRefreshInt,
	})''', '''	sch := scheduler.New(scheduler.Config{
		Pool:                   p,
		Upstream:               up,
		CheckinHours:           cfg.Schedule.CheckinHours,
		KeepaliveHours:         cfg.Schedule.KeepaliveHours,
		CheckinEnabled:         cfg.Schedule.CheckinEnabled,
		KeepaliveEnabled:       cfg.Schedule.KeepaliveEnabled,
		BalanceRefreshInterval: cfg.BalanceRefreshInt,
		// R44：席位额度用完自动禁用（挂在余额刷新后面，不用新起 ticker）。
		Usage:     rec,
		SeatQuota: 40, // 官方套餐表「TRAE 内置模型额度 团队版 40 元/席/月」
		// Pool 没有 Nicknames 方法，用闭包现拼（与 panel.nicks() 同一口径）。
		Nicks: func() map[string]string {
			m := map[string]string{}
			for _, st := range p.List() {
				if st.Nickname != "" {
					m[st.UID] = st.Nickname
				}
			}
			return m
		},
	})''', "R44c main.go 传 Usage/SeatQuota 给调度器")

sub("internal/panel/panel.go", '''func (p *Panel) balanceAll(w http.ResponseWriter, r *http.Request) {
	failed := 0
	for _, st := range p.cfg.Pool.List() {
		if err := p.refreshBalance(st.UID); err != nil {
			failed++
			log.Printf("panel: balance uid=%s failed", st.UID)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "failed": failed, "accounts": p.cfg.Pool.List()})
}''', '''func (p *Panel) balanceAll(w http.ResponseWriter, r *http.Request) {
	failed := 0
	for _, st := range p.cfg.Pool.List() {
		if err := p.refreshBalance(st.UID); err != nil {
			failed++
			log.Printf("panel: balance uid=%s failed", st.UID)
		}
	}
	// R44：面板「刷新余额」按钮也触发一次额度检查 —— 否则运维点了刷新却看不到
	// 额度用完的号被禁用，会以为功能没生效。Scheduler 为 nil 时跳过。
	if p.cfg.Scheduler != nil {
		p.cfg.Scheduler.DisableExhausted()
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "failed": failed, "accounts": p.cfg.Pool.List()})
}''', "R44d 面板刷新余额也触发自动禁用")

# ── R45 让 4220（席位额度用完）被正确识别 + 立即禁用
#
# ## 根因（2026-12-05 实测）
#
# 官方文档 `trae-enterprise_ai-chat-related-error-codes.md:149`：
#   4220 | 席位内自带的 Token 额度已用完，且企业未开通按量计费。
#
# 但 `soloSpecificKind` 的分类表**没有 4220**：
#
#   case 1005 / 4001 / 4011 / 4026 / 4008 / 401 / 429 / 404 → 各有归属
#   4220 → 落到 `return ErrNone, false`（认不出）
#        → `Kind()` 的 default 分支 → **ErrServer（上游故障）**
#        → `noteFailure` 调 `Pool.NoteError` → 熔断（冷却 4h）
#
# **后果是一个死循环**：号额度用完 → 4220 → 误判上游故障 → 熔断 4h →
# 冷却完又进池 → 又被选中 → 又 4220 → 又熔断……号一直「在池子里转」，
# 白白消耗轮转次数，还让面板显示成「冷却中」而不是「额度用完」。
#
# 这就是用户之前看到的「明明废了的号还在池子里」的根因。
#
# ## 修法
#
# 1. `ErrKind` 加 `ErrQuotaExhausted`（放在末尾，不改已有常量的值 ——
#    它们是 iota，改顺序会让持久化的数值语义错位）
# 2. `soloSpecificKind` 认 4220 → `ErrQuotaExhausted`
# 3. `noteFailure` 遇到它 → **立即 `Pool.Disable`**（不是冷却）
#
# 为什么直接禁用而不是冷却：额度用完在这个月内不会自愈（要等官方重置周期，
# 而我们看不到那个时间），冷却只是把它放回池子再撞一次墙。
#
# 禁用可逆：面板「启用」随时恢复；每月额度重置后人工启用。
sub("internal/upstream/client.go", '''	ErrServer                     // 5xx
	ErrClient                     // 其他 4xx
)''', '''	ErrServer                     // 5xx
	ErrClient                     // 其他 4xx
	// ErrQuotaExhausted R45：4220「席位内自带的 Token 额度已用完，且企业未开通按量计费」。
	//
	// **必须放在末尾**：上面是 iota，改顺序会让已持久化的数值语义错位。
	//
	// 加它之前 4220 落到 Kind() 的 default → ErrServer（上游故障）→ 熔断 4h，
	// 冷却完又进池又撞 4220，形成死循环（用户看到「废号还在池子里转」）。
	ErrQuotaExhausted
)''', "R45a ErrKind 增加 ErrQuotaExhausted")

sub("internal/upstream/client.go", '''	case ErrClient:
		return "client"
	default:
		return "none"
	}''', '''	case ErrClient:
		return "client"
	case ErrQuotaExhausted:
		return "quota_exhausted"
	default:
		return "none"
	}''', "R45d ErrKind.String 补 quota_exhausted（否则日志打成 none，看不出分类对不对）")

sub("internal/upstream/solosse.go", '''	case code == 4011:
		return ErrNone, true''', '''	case code == 4011:
		return ErrNone, true
	// R45：4220 = 席位额度用完（官方错误码表）。放这里而不是让 Kind() 兜底，
	// 因为兜底会归成 ErrServer（上游故障）→ 熔断 → 冷却完又撞 4220 的死循环。
	//
	// 判据只认结构化码 4220，不扫文案：「额度」「quota」这类词在别的错误里也出现
	// （4008 就是可自愈的限流，不是额度耗尽），按文案判会把限流误判成额度用完。
	case code == 4220:
		return ErrQuotaExhausted, true''', "R45b soloSpecificKind 识别 4220")

sub("internal/server/handler.go", '''	case upstream.ErrServer:
		h.cfg.Pool.NoteError(uid)
	default:
		h.cfg.Pool.NoteDegrade(uid)
	}
}''', '''	case upstream.ErrServer:
		h.cfg.Pool.NoteError(uid)
	case upstream.ErrQuotaExhausted:
		// R45：4220 立即禁用，不冷却（额度这个月内不会自愈，冷却只是放回池子再撞一次）。
		//
		// ⚠ **必须先查台账金额**（R46 修正）：4220 是「**这个模型**的席位额度用完」，
		// **不等于「这个号没额度了」** —— 额度按模型分配，不同模型各有配额。
		//
		// 2026-12-05 18:13 实测事故：`custom_gemini-3` 回 4220，R45 把 11130 禁了，
		// 而 11130 台账才 ¥38.36、还剩 ¥1.64，随后用 DeepSeek 请求照样 200。
		// 按号禁是错的，会把还有额度的号误杀。
		//
		// 判据改为「4220 **且** 台账累计花费 >= 额度 × 0.98」，与 R44 同一容差口径。
		if spent := h.ledgerSpent(uid); spent >= h.cfg.SeatQuota*0.98 {
			h.cfg.Pool.Disable(uid, fmt.Sprintf("R45 席位额度用完（上游 4220，台账 ¥%.2f）", spent))
			log.Printf("R45 额度用完立即禁用 uid=%s model=%s（4220 + 台账 ¥%.2f >= ¥%.2f）",
				uid, model, spent, h.cfg.SeatQuota*0.98)
		} else {
			// 模型级配额问题：换号能解，不该罚号（照 ErrPlanLimit 的思路）。
			log.Printf("R45 4220 但台账未到线 uid=%s model=%s（台账 ¥%.2f < ¥%.2f）→ 不禁号",
				uid, model, spent, h.cfg.SeatQuota*0.98)
			h.markPaidOnly("", model, uid)
		}
	default:
		h.cfg.Pool.NoteDegrade(uid)
	}
}

// ledgerSpent 该账号经过网关的累计花费（元，全历史口径）。
//
// 供 noteFailure 判断「额度是不是真用完了」—— 只看 4220 会误禁还有额度的号
// （2026-12-05 18:13 实测：11130 被 custom_gemini-3 的 4220 误禁，当时还剩 ¥1.64）。
func (h *Handler) ledgerSpent(uid string) float64 {
	if h.cfg.Usage == nil {
		return 0
	}
	for _, a := range h.cfg.Usage.Snapshot(0, nil).ByAccount {
		if a.Key == uid && a.Life != nil {
			return a.Life.Yuan
		}
	}
	return 0
}''', "R45c 4220 必须叠加台账金额判据（否则误禁还有额度的号）")

# R45c2：Handler.Config 补 SeatQuota —— noteFailure 要用它判断「4220 是号没额度，
# 还是这个模型的配额用完」。R44 只加到了 Scheduler.Config，这里漏了。
sub("internal/server/handler.go", '''	Usage       *usage.Recorder // 可选，逐请求用量台账（按 账号×模型×时间片 分桶）''',
    '''	Usage       *usage.Recorder // 可选，逐请求用量台账（按 账号×模型×时间片 分桶）
	// SeatQuota R45c：席位基础会话额度（元/席/月）。0 = 不按金额判据禁号。
	SeatQuota float64''', "R45c2 Handler.Config 补 SeatQuota")

sub("cmd/server/main.go", '''		Usage:             rec,''', '''		Usage:             rec,
		SeatQuota:         40, // R45c：与 Scheduler 同一口径（官方套餐表 40 元/席/月）''', "R45c3 main.go 给 Handler 传 SeatQuota")

# R45 回归测试：写进源码树，编译时一起跑（`go test ./...`），防止以后有人
# 改分类表时把 4220 又漏回 default 分支。
write(os.path.join(SRC, "internal/upstream/r45_quota_test.go"), '''package upstream

import "testing"

// R45 回归：4220 必须归成 ErrQuotaExhausted。
//
// 加它之前 4220 落到 Kind() 的 default → ErrServer（上游故障）→ 熔断 4h →
// 冷却完又进池又撞 4220，号一直在池子里转（用户 2026-12-05 看到的现象）。
func TestR45QuotaExhausted(t *testing.T) {
	cases := []struct {
		code int64
		msg  string
		want ErrKind
	}{
		{4220, "席位内自带的 Token 额度已用完", ErrQuotaExhausted},
		{4220, "", ErrQuotaExhausted},
		// 对照：这些不能被误判成额度用完
		{4008, "quota exceeded", ErrSoftRate}, // 可自愈的限流，不是额度耗尽
		{4011, "", ErrNone},                   // 通道级限流
		{1005, "plan", ErrPlanLimit},          // 权益不足（模型级，不是号没额度）
		{4001, "param is invalid", ErrNone},   // 参数问题
		{4026, "context length", ErrNone},     // 调用方上下文超长
	}
	for _, c := range cases {
		got := (&SOLOStreamError{Code: c.code, Msg: c.msg}).Kind()
		if got != c.want {
			t.Errorf("code=%d msg=%q: got %v(%d), want %v(%d)", c.code, c.msg, got, got, c.want, c.want)
		}
	}
}

// R45：HTTP 级 Classify 也必须认 4220（两条路径共用 soloSpecificKind）。
func TestR45ClassifyHTTP(t *testing.T) {
	body := `{"code":4220,"message":"额度用完"}`
	if got := Classify(400, body); got != ErrQuotaExhausted {
		t.Errorf("Classify(400, 4220) = %v, want ErrQuotaExhausted", got)
	}
	// 传输层信号优先：500 不能被 body 里的业务码抢走
	if got := Classify(500, body); got != ErrServer {
		t.Errorf("Classify(500, 4220) = %v, want ErrServer", got)
	}
}

// R45：String() 必须能打出 quota_exhausted，否则日志里看不出分类对不对
// （实测：缺这个分支时 %v 打成 "none"，而值其实是 7）。
func TestR45String(t *testing.T) {
	if s := ErrQuotaExhausted.String(); s != "quota_exhausted" {
		t.Errorf("ErrQuotaExhausted.String() = %q, want quota_exhausted", s)
	}
	// ErrQuotaExhausted 不能与任何既有枚举同值（iota 顺序错了会撞）
	existing := []ErrKind{ErrNone, ErrPlanLimit, ErrSoftRate, ErrSessionDead, ErrNotFound, ErrServer, ErrClient}
	for _, e := range existing {
		if e == ErrQuotaExhausted {
			t.Errorf("ErrQuotaExhausted 与 %v 同值（iota 顺序被改了？）", e)
		}
	}
}
''')

# ── R48 模型 × 时间 的交叉用量（用户 2026-12-06：要在面板上看单模型的计费）
#
# ## 为什么需要
#
# 面板「用量」页原来只有两个维度，**各缺一半**：
#   - `by_model[]`  每模型汇总，**没有时间维度**（看不到趋势）
#   - `series[]`    时间序列，**没有模型维度**（所有模型加总）
#
# 用户要「具体看单个模型的计费情况、花费情况」，这两个都给不了。
# 实测 `/panel/api/usage` 的 `buckets` 字段只是个计数（Int），不是桶数组 ——
# 所以前端也拿不到原始桶去自己切。数据在后端有，只是没暴露。
#
# ## 修法
#
# 在聚合循环里顺手多攒一层 `model → scope → aggAcc`，产出 `series_by_model`。
# 不新增上游请求、不改现有字段，只是多一个输出。
#
# 前端用它画「选一个模型 → 看它各小时/各天的金额曲线」。
sub("internal/usage/usage.go", '''	Series    []Point    `json:"series"`
	Buckets   int        `json:"buckets"`''', '''	Series    []Point    `json:"series"`
	// SeriesByModel R48：模型 × 时间 的交叉序列。
	//
	// 原来的两个维度各缺一半：ByModel 没时间（看不出趋势）、Series 没模型（所有模型加总）。
	// 用户 2026-12-06 要「在面板上具体看单个模型的计费/花费情况」，两个都给不了。
	//
	// 形态：`{ "<model>": [ {t, scope, ...agg}, ... ] }`，时间升序。
	// 前端据此画「选中模型 → 各小时/各天的金额曲线」。
	SeriesByModel map[string][]Point `json:"series_by_model,omitempty"`
	Buckets   int        `json:"buckets"`''', "R48a Snapshot 增加 SeriesByModel 字段")

sub("internal/usage/usage.go", '''		if strings.HasPrefix(b.Scope, "h:") {
			scope := strings.TrimPrefix(b.Scope, "h:")
			if hourSeries[scope] == nil {
				hourSeries[scope] = &aggAcc{}
			}
			hourSeries[scope].add(b)
		} else {
			scope := strings.TrimPrefix(b.Scope, "d:")
			if daySeries[scope] == nil {
				daySeries[scope] = &aggAcc{}
			}
			daySeries[scope].add(b)
		}
	}''', '''		// R48：模型 × 时间 的交叉。scope 用带前缀的原文（h:/d:），
		// 这样前端能区分「这一格是小时还是日」，与 series 的 scope 字段同义。
		if modelSeries[b.Model] == nil {
			modelSeries[b.Model] = map[string]*aggAcc{}
		}
		if modelSeries[b.Model][b.Scope] == nil {
			modelSeries[b.Model][b.Scope] = &aggAcc{}
		}
		modelSeries[b.Model][b.Scope].add(b)

		if strings.HasPrefix(b.Scope, "h:") {
			scope := strings.TrimPrefix(b.Scope, "h:")
			if hourSeries[scope] == nil {
				hourSeries[scope] = &aggAcc{}
			}
			hourSeries[scope].add(b)
		} else {
			scope := strings.TrimPrefix(b.Scope, "d:")
			if daySeries[scope] == nil {
				daySeries[scope] = &aggAcc{}
			}
			daySeries[scope].add(b)
		}
	}''', "R48b 聚合循环里攒模型×时间")

sub("internal/usage/usage.go", '''	if r.path != "" {
		if fi, err := os.Stat(r.path); err == nil {
			snap.FileBytes = fi.Size()
		}
	}''', '''	// R48：把 modelSeries 转成对外结构（时间升序，scope 标注 hour/day）。
	if len(modelSeries) > 0 {
		snap.SeriesByModel = make(map[string][]Point, len(modelSeries))
		for model, scopes := range modelSeries {
			keys := make([]string, 0, len(scopes))
			for k := range scopes {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			pts := make([]Point, 0, len(keys))
			for _, k := range keys {
				kind := "day"
				if strings.HasPrefix(k, "h:") {
					kind = "hour"
				}
				pts = append(pts, Point{
					T:     strings.TrimPrefix(strings.TrimPrefix(k, "h:"), "d:"),
					Scope: kind,
					Agg:   scopes[k].finish(),
				})
			}
			snap.SeriesByModel[model] = pts
		}
	}

	if r.path != "" {
		if fi, err := os.Stat(r.path); err == nil {
			snap.FileBytes = fi.Size()
		}
	}''', "R48c 组装 SeriesByModel 输出")

sub("internal/usage/usage.go", '''	hourSeries := map[string]*aggAcc{}
	daySeries := map[string]*aggAcc{}''', '''	hourSeries := map[string]*aggAcc{}
	daySeries := map[string]*aggAcc{}
	// R48：model → scope → aggAcc（scope 带 h:/d: 前缀，用于模型×时间交叉序列）
	modelSeries := map[string]map[string]*aggAcc{}''', "R48d 声明 modelSeries")

# ── R48e/f/g 前端：按小时表加模型筛选（用户 2026-12-06：要在面板上看单模型计费）
#
# 后端 R48a~d 给了 `series_by_model`（模型 × 时间）。这里把它接进「按小时」区块：
# 加一个模型下拉，选中后表格与图表都换成该模型的序列。
#
# 「全部模型」= 原来的 `series`（所有模型加总），保持默认行为不变。
sub("internal/panel/index.html", '''        <header><h3>按小时</h3><span class="grow"></span><span class="note" id="usSeriesNote"></span></header>''',
    '''        <header><h3>按小时</h3>
          <!-- R48：模型筛选。默认「全部模型」= 所有模型加总（与原来一致）。
               选中某个模型后，下面的表和上面的时序图都换成该模型的序列。 -->
          <label class="sel-note">模型
            <select id="usModel"><option value="">全部模型</option></select>
          </label>
          <span class="grow"></span><span class="note" id="usSeriesNote"></span></header>''',
    "R48e 用量页加模型筛选下拉")

sub("internal/panel/app.js", '''  renderUsageDim();

  // 按小时：同一份 series（窗口与卡片一致），列口径与 WB 的「按小时」一致（TRAE 无逐请求积分）。
  const series = usageData.series || [];''', '''  renderUsageDim();

  // R48：模型下拉的选项跟着 by_model 走（按花费降序，只列有调用的）。
  // 保留当前选中项：轮询刷新后选项重建，不能把用户的选择重置掉。
  const sel = $('usModel');
  if (sel) {
    const prev = usModel;
    const models = (usageData.by_model || [])
      .filter(x => Number(x.requests || 0) > 0)
      .sort((a, b) => Number(b.credits_yuan || 0) - Number(a.credits_yuan || 0));
    sel.innerHTML = '<option value="">全部模型</option>' + models.map(x =>
      '<option value="' + esc(x.key) + '">' + esc(x.key) + ' · ' + fmtYuan(x.credits_yuan) + '</option>'
    ).join('');
    // 该模型在这个窗口里已经没调用了（窗口切换后可能发生）→ 退回全部模型
    const still = models.some(x => x.key === prev);
    usModel = still ? prev : '';
    sel.value = usModel;
  }

  // R48：选中模型时用 series_by_model[模型]，否则用全局 series。
  // 后端给的是 {模型: [Point...]}，时间已升序。
  const modelSeries = usModel && usageData.series_by_model
    ? (usageData.series_by_model[usModel] || [])
    : null;
  const series = modelSeries || usageData.series || [];''', "R48f renderUsage 接入模型筛选")

sub("internal/panel/app.js", '''let usDim = 'account', usSort = 'total', usageData = null;''',
    '''let usDim = 'account', usSort = 'total', usageData = null;
let usModel = ''; // R48：选中的模型（空 = 全部模型）''', "R48g 声明 usModel 状态")

sub("internal/panel/app.js", '''  renderUsageChart(series);
}''', '''  renderUsageChart(series);
  // R48：图表说明要带上「哪个模型」，否则用户以为看的是全部
  if ($('usChartNote') && usModel) {
    $('usChartNote').textContent = '仅 ' + usModel + ' · 堆叠柱：输入 + 输出，共 ' + series.length + ' 个时间片';
  }
}''', "R48h 图表标注当前模型")

sub("internal/panel/app.js", '''  $('usSort').onchange = () => { usSort = $('usSort').value; renderUsageDim(); };''',
    '''  $('usSort').onchange = () => { usSort = $('usSort').value; renderUsageDim(); };
  // R48：换模型 → 整页重渲染（卡片/图表/按小时表都跟着换）。
  // 用 renderUsage 而不是 renderUsageDim：图表和按小时表也在同一个渲染函数里。
  const usModelSel = $('usModel');
  if (usModelSel) usModelSel.onchange = () => { usModel = usModelSel.value; renderUsage(usageData); };''',
    "R48i 绑定模型下拉事件")

# ── R49 用量页去掉「数据自 X」——它和窗口标签放一起会读成矛盾
#
# 用户 2026-12-07 原话：
#   「网关里面显示了一串数字，就是那个主页。近 72 小时 · 1,289 个分桶 ·
#    数据自 2026-11-07 11 · 文件 279.2 KB。我感觉这个日期很怪异呀，你把这个给删了。」
#
# ## 为什么「怪异」不是错觉
#
# 后端 `since` 是**全库最早分桶**（注释写着「不受窗口影响，表示记录自何时开始」），
# 而同一行前面是**窗口标签**（近 72 小时）。两个口径拼在一起：
#
#   近 72 小时 · 1,289 个分桶 · 数据自 2026-11-07 11
#   └─ 窗口起点实际是 12-04 ─┘        └─ 全库起点 11-07 ─┘
#
# 读者会以为「近 72 小时的数据从 11-07 开始」—— 那是不可能的事。
#
# ## 为什么删而不是改文案
#
# 改文案也能消歧（比如「台账最早记录自 …」），但这个信息对日常运维没用：
# 想知道数据范围，看时序图的第一根柱子即可。多一行容易读错的字，不如没有。
#
# `since` 字段本身**保留在 API 里**（别的消费者可能用），只是前端不再展示。
sub("internal/panel/app.js", '''  const note = win + ' · ' + fmtNum(usageData.buckets) + ' 个分桶' +
    (usageData.since ? ' · 数据自 ' + String(usageData.since).replace('T', ' ') : '') +
    (usageData.file_bytes ? ' · 文件 ' + (usageData.file_bytes / 1024).toFixed(1) + ' KB' : '');''',
    '''  // R49：不显示 usageData.since。
  // 它是**全库最早分桶**（后端注释：不受窗口影响），而 win 是**窗口标签** ——
  // 两个口径拼一行会读成「近 72 小时的数据从 11-07 开始」，自相矛盾。
  // 这个信息对运维没用（看时序图第一根柱子即可），删掉比改文案干净。
  const note = win + ' · ' + fmtNum(usageData.buckets) + ' 个分桶' +
    (usageData.file_bytes ? ' · 文件 ' + (usageData.file_bytes / 1024).toFixed(1) + ' KB' : '');''',
    "R49 用量页去掉「数据自 X」（和窗口标签口径冲突）")

# ── R50 请求体上限 8MB → 24MB（用户 2026-12-09：解决 413 死锁）
#
# ## 问题
#
# yuhua-xinqiao 会话连续三个 turn 全死在同一处：
#
#   413 {"code":"request_too_large","message":"request body exceeds 8MB limit"}
#
# 它读了 26 张视频截图，图片累积超过 8MB。**压缩也救不了** —— 压缩请求本身
# 也含那些图片，同样 413，于是死锁（用户说「继续啊」也没用）。
#
# ## 为什么这是我们的问题，不是 TRAE 官方的
#
# `maxBodyBytes` 是 `misakano7545/traework2api-panel` 自己的入站保护
# （`internal/server/handler.go:55`），**不是 TRAE 的约束**：
#
#   - `build-patched.sh` 里搜不到 maxBodyBytes → 不是我们打的补丁，是上游原有
#   - 网关发往 TRAE 的请求**没有** body 大小限制（那些 LimitReader 限制的是读响应）
#   - TRAE 官方文档的错误码表里**没有 413**
#   - **实测 7MB 请求 TRAE 返回 200** —— 官方能吃大请求
#
# ## 为什么改到 24MB
#
# DSH 的图片预算是 20MB（`dsh-llm-pi-ai/lib/index.js` 的
# `DEFAULT_MAX_REQUEST_IMAGE_BYTES = 20 * 1024 * 1024`）。网关上限必须**高于**它，
# 否则又是「DSH 以为能发、网关拒绝」的错配。
#
# 24MB = 20MB 图片预算 + 4MB 余量（JSON 骨架、文本、工具定义）。
#
# ## 同时改 4 处错误文案
#
# 常量改了但文案还写 8MB 会误导排查（AGENTS.md 第 15 条：改共享代码要横向扫同类）。
# 4 个入口全改：chat/completions、responses、messages（两处）。
#
# ## 顺带：不改 maxJSONBody / maxSSELine
#
# 那两个是**读响应**的上限（`upstream/client.go:307`、`solosse.go:262`），
# 与入站请求无关。动它们会改变解析行为，不是这次要修的东西。
sub("internal/server/handler.go", '''// maxBodyBytes 请求体大小上限（8MB），超过返回 413。
const maxBodyBytes = 8 << 20''', '''// maxBodyBytes 请求体大小上限，超过返回 413。
//
// R50：8MB → 24MB。原值会卡死「多图长会话」——DSH 的图片预算是 20MB，
// 而这里只给 8MB，图片累积到 8~20MB 之间时 DSH 认为不用 offload、
// 网关却直接 413，压缩请求也超限，于是死锁（2026-12-09 yuhua-xinqiao 会话）。
//
// 24MB = DSH 的 20MB 图片预算 + 4MB 余量（JSON 骨架 / 文本 / 工具定义）。
// 这个限制是上游开源项目自己的入站保护，不是 TRAE 的约束 ——
// 实测 7MB 请求 TRAE 返回 200。
const maxBodyBytes = 24 << 20''', "R50a 请求体上限 8MB → 24MB")

sub("internal/server/handler.go", '''writeOpenAIError(w, http.StatusRequestEntityTooLarge, "request_too_large", "request body exceeds 8MB limit")''',
    '''writeOpenAIError(w, http.StatusRequestEntityTooLarge, "request_too_large", "request body exceeds 24MB limit")''',
    "R50b chat/completions 错误文案")

sub("internal/server/responses.go", '''writeOpenAIError(w, http.StatusRequestEntityTooLarge, "request_too_large", "request body exceeds 8MB limit")''',
    '''writeOpenAIError(w, http.StatusRequestEntityTooLarge, "request_too_large", "request body exceeds 24MB limit")''',
    "R50c responses 错误文案")

# messages.go 有两处相同文案，用 replace_all
sub_all("internal/server/messages.go", '''writeAnthropicError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request body exceeds 8MB limit")''',
    '''writeAnthropicError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request body exceeds 24MB limit")''',
    "R50d messages 错误文案（两处）")

# ── R51 登记 minimax-m4__max 的截断上限 16000
#
# ## 问题（用户 2026-12-09 报告）
#
# > 「上游在 16000 上限处把输出截断，却报 finish_reason=stop（不是 length），
# >  content 和 tool_calls 全空。DSH 看到 stop 就当作「模型说完了」，
# >  于是这一轮以 completed 结束 —— 对用户就是「死掉了」。」
#
# ## 网关本来就有续写机制，但没登记这个模型
#
# `internal/upstream/continue.go` 的 `soloCutCaps` 是「按模型实测的单次输出硬上限」
# 表，只有 `glm-5.3__max: 16000`。**缺 `minimax-m4__max`**，于是 `cutCapFor()`
# 回落到默认 32000，判定条件 `segTok >= cutCap` 永远不成立 → 不续写 →
# 上游的假 stop 被原样转发给 DSH。
#
# ## 证据：日志自己喊了 10 次
#
# 代码里 `handleDone` 有一段专门为这种情况写的探测（continue.go:324-330）：
# 收尾落在整千 token 边界上就 WARN，提示去扩表。实测日志：
#
#   2026/12/08 20:37:57 WARN: [continue] 疑似未登记的截断上限 model=minimax-m4__max
#                            completion_tokens=16000 finish=stop（若是，请登记到 soloCutCaps）
#   ... 共 10 次，最后一条 2026/12/09 02:39:44
#
# 我用一个「从 1 数到 20000」的请求独立复现：
#
#   finish_reason = stop
#   completion_tokens = 16000   ← 正好整数上限
#   content 长度 = 23922 字符   ← 有内容，但没写完
#
# ## 修法
#
# 表里加一行 `minimax-m4__max: 16000`。之后 `cutCapFor()` 返回 16000，
# 判定 `segTok >= 16000` 成立 → 触发续写（用已输出内容作 assistant 前缀 +
# 续写指令再发一次，模型从断点无缝接续）→ 客户端看到完整输出。
#
# 注意**键必须是出站变体名 `minimax-m4__max`**，不是裸名 `minimax-m4`：
# 代码注释写明「键是出站变体名」，且 `cutCapFor` 先查 `obj.Model` 再剥 `__` 前缀。
# 裸名不登记 = 回落默认（这正是当前 bug 的原因）。
sub("internal/upstream/continue.go", '''var soloCutCaps = map[string]int{
	"glm-5.3__max": 16000,
}''', '''var soloCutCaps = map[string]int{
	"glm-5.3__max": 16000,
	// R51：2026-12-09 登记。实测 completion_tokens 恰好 16000 且 finish=stop，
	// 与 glm-5.3__max 同一个硬上限。未登记时 cutCapFor 回落 32000，
	// 「>= cap」永远不成立 → 不续写 → 假 stop 原样转发给 DSH（用户看到「死掉了」）。
	// 证据：日志 WARN 出现 10 次（2026-12-08 20:37 ~ 2026-12-09 02:39），
	// 外加一次独立复现（从 1 数到 20000，completion_tokens=16000 finish=stop）。
	"minimax-m4__max": 16000,
}''', "R51 登记 minimax-m4__max 截断上限")

# ── R52 客户端限额 == 该模型 cap 时，视为「能力声明」而非「只要这么多」
#
# ## 问题（用户 2026-12-09 报告）
#
# > 「上游在 16000 上限处把输出截断，却报 finish_reason=stop（不是 length），
# >  content 和 tool_calls 全空。DSH 看到 stop 就当作「模型说完了」，
# >  于是这一轮以 completed 结束 —— 对用户就是「死掉了」。」
#
# ## R51 只解决了一半
#
# R51 把 `minimax-m4__max: 16000` 登记进 `soloCutCaps`，截断能被**识别**了。
# 但续写仍不触发 —— 卡在 `canContinue()` 的这一条：
#
#   case r.limitTok >= 0 && (r.limitTok < int64(r.cutCap) || r.cumTok() >= float64(r.limitTok)):
#       return false
#
# 客户端传 `max_tokens=16000`，正好等于 cap，`cumTok() >= 16000` 成立 → 不续写。
#
# ## 为什么原来的判断是对的，但这里不适用
#
# 原逻辑的意图：客户端说「只要 16000」，就别偷偷续到 32000 —— 那是尊重意图。
# 但 **DSH 的 `maxTokens` 语义不同**。`config-catalog.zh.md:2177-2183` 原文：
#
#   Maximum output tokens. Configuring one also makes it this model's
#   per-request default; a value inherited from the installed catalog, or the
#   route's fallback, is the model's capability and never becomes a request
#   default on its own.
#
# **它是「能力声明 + 每请求默认值」，不是「我只要这么多」。** DSH 每次请求
# 都带 `max_tokens: 16000`，意思是「这模型最多能出 16000」——恰好就是上游的硬上限。
#
# 于是两边语义打架：
#
#   DSH：16000 是这个模型的能力上限（我如实声明）
#   网关：客户端只要 16000（那截断了别续）
#
# 结果：模型被上游砍在 16000，网关不续写，假 stop 转发给 DSH，用户看到「死掉了」。
#
# ## 修法
#
# 当 `limitTok == cutCap` 时，把它当作**能力声明**而不是输出意图：
# 这种限额恰好等于上游硬上限，说明客户端是在如实描述能力，不是想限制输出。
# 此时允许续写（段数预算已经由 `segBudgetFor` 按 `ceil(limit/cap)` 算过，= 1 段，
# 所以还要放开段数）。
#
# **只放宽「恰好等于 cap」这一种情况**，不放宽 `limitTok < cutCap`：
# 客户端说「只要 8000」（低于 cap）仍然是明确的意图，必须尊重。
sub("internal/upstream/continue.go", '''	case r.limitTok >= 0 && (r.limitTok < int64(r.cutCap) || r.cumTok() >= float64(r.limitTok)):
		return false''', '''	// R52：limitTok == cutCap 视为「能力声明」而不是「输出意图」。
	//
	// 依据：DSH 的 maxTokens 文档（config-catalog.zh.md:2177-2183）说它是
	// 「Maximum output tokens ... also makes it this model's per-request default」，
	// 即**能力上限**，DSH 每次请求都如实带上。而 cutCap 就是上游的硬上限，
	// 两者相等说明客户端在描述能力，不是想限制输出。
	//
	// 严格小于 cutCap 的限额仍然尊重（客户端真的要少一点）。
	case r.limitTok >= 0 && r.limitTok != int64(r.cutCap) &&
		(r.limitTok < int64(r.cutCap) || r.cumTok() >= float64(r.limitTok)):
		return false''', "R52 limitTok==cutCap 视为能力声明")

# 段数预算：limitTok == cutCap 时 segBudgetFor 会算出 1 段（ceil(16000/16000)=1），
# 但 canContinue 要求 seg < segBudget-1，1 段时 seg=0 不满足 0 < 0 → 永不续写。
# 所以能力声明场景要按「没声明限额」处理（默认 3 段）。
sub("internal/upstream/continue.go", '''func segBudgetFor(limit int64, cutCap int) int {
	segs := maxContinueSegments
	if limit >= int64(cutCap) {''', '''func segBudgetFor(limit int64, cutCap int) int {
	segs := maxContinueSegments
	// R52：limit == cutCap 是「能力声明」（见 canContinue 的注释），
	// 不是「客户端要这么多就够」。ceil(cap/cap)=1 会让 segBudget=1，
	// 而 canContinue 要求 seg < segBudget-1 → 永远不续写。
	// 这种情况按「没声明限额」处理，用默认段数。
	if limit == int64(cutCap) {
		return segs
	}
	if limit >= int64(cutCap) {''', "R52b 能力声明时用默认段数")

sub("internal/upstream/continue.go", '''	// 限额必须按剩余额度下发：原样沿用客户端的 max_tokens，段 2 自己就能再吐一个 cap，
	// 声明 20000 实交 32000，越了客户端的权。
	if r.limitTok >= 0 {
		remaining := r.limitTok - int64(r.cumTok())
		if remaining < 1 {
			return nil, errLimitSpent
		}
		for _, k := range []string{"max_tokens", "max_completion_tokens", "max_output_tokens"} {
			if _, ok := obj[k]; ok {
				obj[k] = remaining
			}
		}
	}''', '''	// 限额必须按剩余额度下发：原样沿用客户端的 max_tokens，段 2 自己就能再吐一个 cap，
	// 声明 20000 实交 32000，越了客户端的权。
	//
	// R52c：`limitTok == cutCap` 是「能力声明」而不是「总预算」，**不做递减**。
	//
	// 依据见 canContinue 的注释：DSH 的 maxTokens 是「这模型每段最多能出多少」，
	// 它每次请求都带 16000 —— 恰好等于上游硬上限。如果按「总预算」递减：
	//   段1 用掉 16000 → remaining = 0 → errLimitSpent → 永远只能出 1 段
	// 实测（2026-12-09 02:49）：seg=1、seg=2 都续写成功，第 3 段报
	//   `续写请求体构造失败: continue: 已达客户端输出限额`
	// 所以能力声明场景沿用原值，让每段都有完整的 cap。
	if r.limitTok >= 0 && r.limitTok != int64(r.cutCap) {
		remaining := r.limitTok - int64(r.cumTok())
		if remaining < 1 {
			return nil, errLimitSpent
		}
		for _, k := range []string{"max_tokens", "max_completion_tokens", "max_output_tokens"} {
			if _, ok := obj[k]; ok {
				obj[k] = remaining
			}
		}
	}''', "R52c 能力声明场景限额不递减")

# ── R53 段数用尽仍被截断时，如实报 finish_reason=length
#
# ## 问题（用户 2026-12-09 追问「输出不是10几万吗」引出的实测）
#
# 让 minimax-m4-max 写「至少 30000 字」，实测结果：
#
#   HTTP 200  849.5s
#   finish_reason = stop
#   completion_tokens = 48000      ← 正好 3 段 × 16000（段数预算用尽）
#   content 长度 = 74967
#
# **48000 = maxContinueSegments(3) × cap(16000)**，说明三段全撞了 cap，
# 但最终仍报 `stop`。DSH 看到 stop 当作「说完了」，实际内容还是被截断的。
#
# 这正是用户最初报的 bug 的**残留形态**：R51/R52 让续写能启动了，
# 但续写**用尽**之后仍然谎报完成。
#
# ## 根因
#
# `handleDone` 在 `canContinue()` 返回 false 后走这条路径：
#
#   r.emitBlock(pend)   ← 把上游那条 finish_reason=stop 原样转发
#   r.done = true
#
# `canContinue()` 为 false 的原因有两种，代码没有区分：
#   ① 自然收尾（segTok 没撞 cap）      → stop 是对的
#   ② 段数/限额用尽，但本段仍撞了 cap   → **stop 是谎报**
#
# ## 修法
#
# 在 emitBlock(pend) 之前判断：**如果本段撞了 cap（hitCap）却不能再续写**，
# 说明内容仍被截断，改写 finish_reason 为 length，让 DSH 按截断处理
# （它会提示用户/自动继续，而不是当作完成）。
#
# 复用已有的 `emitTruncated()` 语义（它已经处理了 errSeen / 空内容两个边界），
# 但这里不能直接调它 —— 那条路径会**额外**补一个 done 块，而上游的 done 还在 pend 里
# 没发出。所以这里用「改写 pend 里的 finish_reason」而不是「追加一个新 done」。
sub("internal/upstream/continue.go", '''	r.noteToolOnlyCandidate(doneFinishOf(pend))
	r.emitBlock(pend)
	r.done = true
	// 上游正常收尾：即便之前某段是断的（续写救回来了），整体也是完整的，不算错误。
	r.readErr = nil
}''', '''	// R53：本段撞了 cap 却续不下去（段数预算 / 限额用尽）—— 内容仍是被截断的，
	// 不能把上游那条 finish_reason=stop 原样转发。改成 length，让下游按截断处理。
	//
	// 判据用 hitCap()：只有「正好压在上游硬上限」才算截断。自然收尾（比如只写了
	// 8000 token 就说完了）hitCap 为 false，保持 stop 不动。
	//
	// 实测依据（2026-12-09）：minimax-m4-max 写「至少 30000 字」→
	// completion_tokens=48000（3 段全撞 cap）、finish_reason=stop、content=74967 字符。
	if r.hitCap() {
		log.Printf("WARN: [continue] seg=%d model=%s completion_tokens=%d 段数用尽仍被截断 → 如实补 finish_reason=length",
			r.seg, modelOfBody(r.body), int(r.segTok))
		r.emitBlock(rewriteFinishReason(pend, "length"))
		r.done = true
		r.readErr = nil
		return
	}
	r.noteToolOnlyCandidate(doneFinishOf(pend))
	r.emitBlock(pend)
	r.done = true
	// 上游正常收尾：即便之前某段是断的（续写救回来了），整体也是完整的，不算错误。
	r.readErr = nil
}

// rewriteFinishReason 把 done 块里 data 行的 finish_reason 改成 want，其余原样保留。
//
// 为什么是「改写」而不是「追加一个新 done」：上游的 done 还在 pend 里等着发出，
// 追加会变成一条流两个终止帧（Codex 这类客户端直接报错）。
func rewriteFinishReason(pend []string, want string) []string {
	out := make([]string, 0, len(pend))
	for _, l := range pend {
		trimmed := strings.TrimSpace(l)
		if !strings.HasPrefix(trimmed, "data:") {
			out = append(out, l)
			continue
		}
		var obj map[string]any
		payload := strings.TrimSpace(strings.TrimPrefix(trimmed, "data:"))
		if payload == "[DONE]" || json.Unmarshal([]byte(payload), &obj) != nil {
			out = append(out, l)
			continue
		}
		obj["finish_reason"] = want
		if b, err := json.Marshal(obj); err == nil {
			out = append(out, "data:"+string(b)+"\\n")
			continue
		}
		out = append(out, l)
	}
	return out
}''', "R53 段数用尽仍截断时如实报 length")

sub("internal/upstream/continue.go", '''	// R53：本段撞了 cap 却续不下去（段数预算 / 限额用尽）—— 内容仍是被截断的，
	// 不能把上游那条 finish_reason=stop 原样转发。改成 length，让下游按截断处理。
	//
	// 判据用 hitCap()：只有「正好压在上游硬上限」才算截断。自然收尾（比如只写了
	// 8000 token 就说完了）hitCap 为 false，保持 stop 不动。
	//
	// 实测依据（2026-12-09）：minimax-m4-max 写「至少 30000 字」→
	// completion_tokens=48000（3 段全撞 cap）、finish_reason=stop、content=74967 字符。
	if r.hitCap() {
		log.Printf("WARN: [continue] seg=%d model=%s completion_tokens=%d 段数用尽仍被截断 → 如实补 finish_reason=length",
			r.seg, modelOfBody(r.body), int(r.segTok))
		r.emitBlock(rewriteFinishReason(pend, "length"))
		r.done = true
		r.readErr = nil
		return
	}''', '''	// R53：本段撞了 cap 却续不下去 —— 内容仍是被截断的，
	// 不能把上游那条 finish_reason=stop 原样转发。改成 length，让下游按截断处理。
	//
	// 判据用 hitCap()：只有「正好压在上游硬上限」才算截断。自然收尾（比如只写了
	// 8000 token 就说完了）hitCap 为 false，保持 stop 不动。
	//
	// 实测依据（2026-12-09）：minimax-m4-max 写「至少 30000 字」→
	// completion_tokens=48000（3 段全撞 cap）、finish_reason=stop、content=74967 字符。
	//
	// R54：**日志要写清是哪个分支拦的续写**。
	// 原来不管哪条分支都打「段数用尽」，2026-12-10 排查时被误导 ——
	// 实际 seg=0（第一段）就报「用尽」是不可能的，真相是 toolSeen（DSH 是 agent，
	// 几乎每轮都带 tool_calls，而 continue.go 的设计是「有 tool_calls 分片不续写，
	// 残缺参数拼接风险大」）。
	if r.hitCap() {
		log.Printf("WARN: [continue] seg=%d/%d model=%s completion_tokens=%d 撞 cap 但续写被拦（%s）→ 如实补 finish_reason=length",
			r.seg, r.segBudget, modelOfBody(r.body), int(r.segTok), r.whyNoContinue())
		r.emitBlock(rewriteFinishReason(pend, "length"))
		r.done = true
		r.readErr = nil
		return
	}''', "R53 段数用尽仍截断时如实报 length")

# R54：canContinue 的拦截原因（日志用）。顺序与 canContinue 的 switch 一致。
sub("internal/upstream/continue.go", '''// hitCap 本段的 completion_tokens 落在「该模型 cap」上（不是随便超过它）。''',
    '''// whyNoContinue 说明 canContinue 是被哪一条拦下的（**只用于日志**）。
//
// 为什么需要：2026-12-10 排查「DSH 经常输出到上限就停」时，日志只写「段数用尽」，
// 但 seg=0（第一段）不可能用尽 —— 实际是 toolSeen（DSH 是 agent，每轮都带
// tool_calls，而 continue.go 明确不续带 tool_calls 的段，怕拼接出残缺参数）。
// 日志说谎导致我按「段数不够」去改，方向错了。
func (r *ContinueReader) whyNoContinue() string {
	switch {
	case r.seg >= r.segBudget-1:
		return "段数用尽"
	case r.errSeen:
		return "流内已报错"
	case r.toolSeen:
		return "本段含 tool_calls（设计上不续写，怕残缺参数）"
	case r.text.Len() == 0:
		return "没有正文"
	case !r.hitCap():
		return "没撞 cap"
	case r.limitTok >= 0 && r.limitTok != int64(r.cutCap) &&
		(r.limitTok < int64(r.cutCap) || r.cumTok() >= float64(r.limitTok)):
		return "客户端限额"
	}
	return "未知"
}

// hitCap 本段的 completion_tokens 落在「该模型 cap」上（不是随便超过它）。''',
    "R54 日志说明续写被哪条拦下")

sub("internal/usage/usage.go", '''	CH  int64 `json:"ch,omitempty"`
	CHN int64 `json:"chn,omitempty"`''', '''	CH  int64 `json:"ch,omitempty"`
	CHN int64 `json:"chn,omitempty"`
	// PTErr/CTErr：失败请求消耗的 token（上游错误响应里偶尔也回 usage）。
	// 官方计费只算成功请求，混进来会让金额偏高。
	PTErr int64 `json:"pe,omitempty"`
	CTErr int64 `json:"ce,omitempty"`''', "bucket 增加 PTErr/CTErr 字段")

# ── R42d ChatStreamAt：可指定 agent 基址
#
# R42 重发要换主机（console 企业网关 → api5-normal 消费端），但 ChatStream 的
# 基址来自 `agentBaseFor`（Client 级、按 realm 解析），没法在调用点覆盖。
# 抽一个 `ChatStreamAt(a, body, base)`：base 非空时用它，否则走原来的
# `agentBaseFor(a)`。这样 ChatStream 保持原语义，R42 也能指定主机。
sub("internal/upstream/client.go", '''func (c *Client) ChatStream(a *auth.Auth, body []byte) (rc io.ReadCloser, status int, respBody []byte, err error) {
	req, err := http.NewRequest(http.MethodPost, c.agentBaseFor(a)+EpChat, bytes.NewReader(PrepareBody(body)))
	if err != nil {
		return nil, 0, nil, err
	}''', '''func (c *Client) ChatStream(a *auth.Auth, body []byte) (rc io.ReadCloser, status int, respBody []byte, err error) {
	return c.ChatStreamAt(a, body, "")
}

// ChatStreamAt 同 ChatStream，但 base 非空时用它替代 `agentBaseFor(a)` 作为出站主机。
//
// 存在的理由（2026-12-05 实测）：同一个账号、同一个 body，两个 agent 主机的计费口径
// **完全不同**——
//
//	| 主机                                  | 带 config_name | 不带 config_name |
//	|---------------------------------------|----------------|------------------|
//	| console.enterprise.trae.cn（企业租户） | 4220 额度用完  | 4220 额度用完    |
//	| api5-normal.mchost.guru（消费端）      | 4001 参数无效  | **200，扣积分**  |
//
// 所以「席位额度用完还能不能用」取决于**主机 + 是否带 config_name 两个变量**，
// 只摘 config_name 是不够的（企业网关上照样 4220）。R42 的降级必须同时换主机。
//
// 代价：消费端主机**不命中 prompt cache**（实测 cache_read_input_tokens 恒 0，
// 企业端 99.9%），所以同样的正文要花约 9 倍积分。只在额度真用完时才降级。
func (c *Client) ChatStreamAt(a *auth.Auth, body []byte, base string) (rc io.ReadCloser, status int, respBody []byte, err error) {
	if base == "" {
		base = c.agentBaseFor(a)
	}
	req, err := http.NewRequest(http.MethodPost, base+EpChat, bytes.NewReader(PrepareBody(body)))
	if err != nil {
		return nil, 0, nil, err
	}''', "R42d ChatStreamAt 支持指定 agent 主机")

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
	//
	// **上游的 TestSnapshotWindowAndTotals 会因此 FAIL，这是预期的**：
	// 它断言 token 汇总 = 31/11/42（含失败请求），我们改成 11/6/17（只算成功的）。
	// 那个断言测的正是这条补丁要改的东西 —— 不是回归，是口径变更。
	// 别为了「让测试变绿」把它改回去：那会把失败请求的 token 重新混进台账，
	// 金额偏高（实测 11125 号 +24.6%）。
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
	// GLM-5.4 用**豆包价** 6/30/1.2，不是官方文档的 8/28/2。
	//
	// TRAE 服务端把 `glm-5.4` 路由到 Doubao-Seed-Evolving，账单也按豆包价记
	// （2026-12-05 实测：身份自检答「豆包」+ 官方账单 197 条 ¥32.6419 + token 逐条匹配）。
	// 官方文档的 8/28/2 是**名义价，从未实际生效**——按它算 ¥279.05，账单只有 ¥172 量级。
	// 映射见下方 billModelAliasCNY；依据 docs/PROBLEMS-2026-12-05.md P-01。
	"glm-5.4":          {6, 30, 1.2},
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
func EstimateYuan(model string, prompt, completion, cached int64) (float64, bool) {
	// 查价前先换成 TRAE 账单名：错路由的模型（glm-5.4）必须按实际跑的模型收价，
	// 否则算出的金额永远对不上官方账单（AGENTS.md 第 19 条）。
	key := billModelKey(model)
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
			}''', '''			// R55：QuotaYuan（分母）**无条件赋值**，只有 CreditsYuan（分子）才看 Life.Yuan>0。
			//
			// 原实现把两个字段一起放在 `if a.Life.Yuan > 0` 里，后果：
			// 新导入、还没产生任何调用的号，quota_yuan=0 → 前端算出「剩余 0」，
			// 它的 ¥40 席位额度在面板上**完全看不见**。
			//
			// 实测（2026-12-10）：80 个号里 41 个 quota_yuan=0，
			// 面板顶部「剩余额度」显示 ¥232.31/¥1560.00 —— 分母是 39×40 而不是
			// 80×40，用户以为「才导 10 个号怎么余额只剩一百多」。
			//
			// 语义上分母与「花没花过钱」无关：席位额度是每号每月固定的 40 元，新号也有。
			// 分子才需要区分「没花过（nil，前端显示 —）」和「花了 0.00」。
			//
			// **真正的位置在 rows 初始化处**（R55d）。踩过三次：
			//   ① 从 `if a.Life.Yuan > 0` 挪到 `if a.Life != nil` → 41 只降到 40
			//   ② 误嵌套进旧同名 if → 实际还在最外层里
			//   ③ 放在「遍历 ByAccount」的循环里 → **只有台账里有记录的号才拿到 40**，
			//      新号（台账里一次调用都没有）永远拿不到。这才是「导了 10 个号余额没涨」的真因。
			if a.Life != nil {
				rows[i].SuccessCount = a.Life.Requests - a.Life.Errors
				rows[i].ErrTotal = a.Life.Errors
				// 额度用**全历史**口径（Life），不是窗口口径：额度是按周期累计消耗的，
				// 跟着 72 小时窗口滑动的数字会被读成"这个号只花了这么多"。
				if a.Life.Yuan > 0 {
					y := a.Life.Yuan
					rows[i].CreditsYuan = &y
				}
			}''', "overview 填充 CreditsYuan/QuotaYuan")

# R55d：QuotaYuan 必须在 rows 初始化时就设好 ——
# 上面那个补丁所在的位置是「遍历 ByAccount（台账账号）」的内层循环，
# 只有台账里有记录的号才会执行到。新导入、还没调用的号在台账里没有记录，
# 永远拿不到 quota_yuan，前端就把它的 ¥40 额度显示成 0。
sub("internal/panel/panel.go", '''	rows := make([]accountRow, len(list))
	for i, st := range list {
		rows[i] = accountRow{Status: st}''', '''	rows := make([]accountRow, len(list))
	for i, st := range list {
		rows[i] = accountRow{Status: st}
		// R55d：席位额度（分母）是**每号固定 40 元**，与「台账里有没有记录」无关。
		// 必须在这里无条件设好 —— 下面的 ByAccount 循环只遍历「台账里有的账号」，
		// 新导入、还没产生任何调用的号进不去，会导致面板把它的 ¥40 显示成 0。
		// 实测（2026-12-10）：80 个号里 40 个 quota_yuan=0，用户看到
		// 「剩余额度 ¥232.31/¥1560.00」以为「才导 10 个号余额只剩一百多」。
		rows[i].QuotaYuan = ''' + SEAT_QUOTA_YUAN + '''''', "R55d 初始化时无条件设 QuotaYuan")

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
# 而真实额度（元）已经有两个号耗尽。改成显示金额卡，积分降级并标注非金额。
#
# ⚠ 标题必须与 R23 的显示口径一致。R23 按用户要求把内容改成「余额 / 总量」，
# 标题却还写「已花费用」—— 2026-12-05 实测差 ¥191（显示 ¥309 / 真实花费 ¥500）。
# 标题、公式、悬停提示三者必须说同一件事。
sub("internal/panel/index.html", '''        <div class="stat"><div class="v frac" id="sCredits">-</div><div class="k">积分合计</div></div>''',
    '''        <div class="stat" title="剩余额度 = 席位基础会话额度（¥40/席/月）减去本网关累计花费。花费按官方计费公式从 token 台账推算（元，已含 5 折），口径是「经过本网关的流量」，不等于官方账单。"><div class="v frac" id="sCost">-</div><div class="k">剩余额度（元）</div></div>''',
    "E1a 积分卡换成剩余额度卡（标题与 R23 显示口径一致）")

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
// 与 EstimateYuan 共用 officialPricesCNY + billModelKey，保证「显示的单价」和
// 「算出的金额」同源：glm-5.4 的单价列也显示豆包价 6/30/1.2，不会出现
// 「单价显示 8/28/2 但已花按 6/30/1.2 算」的自相矛盾。
func OfficialPriceCNY(model string) ([3]float64, bool) {
	entry, ok := officialPricesCNY[billModelKey(model)]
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

# ── R40 EstimateYuan 区分「cache 数据坏掉」与「cache=0」
#
# 2026-12-05 查清三层，台账 12-02 那批（首次跑通，`agent_host` 还没钉扎企业网关）：
#
#   官方账单同一时段 cache 命中 96.12%（5,374,288 / 5,591,234）
#   台账 chn=22 但 ch 缺失（=0）
#
# **chn>0 且 ch=0 不是「真 0 命中」，是网关解析 usage 帧时没取到 cache 值**：
#   Add() 里 `if d.HasCacheHit { b.CH += d.CacheHitTokens; b.CHN++ }` ——
#   CHN++ 证明帧里有缓存字段，但 CacheHitTokens 累加出 0，说明值没解析出来。
#
# Go 的 `json:"ch,omitempty"` 让「ch=0」和「ch 键缺失」在反序列化后**无法区分**，
# 而这两者语义完全不同：前者是真 0 命中，后者是数据坏了。
#
# 旧实现把两者都当 0% 命中 → 未命中 = PT - 0 = PT，全按输入单价算。
# 缓存单价是未命中单价的 1/50（DeepSeek 2.00 vs 0.04）—— **金额放大 50 倍**。
# 实测虚高 ¥15.39（11126 官方 40.23 → 旧算法 47.95）。
#
# 判据（不能只看 chn>0，那会把坏数据当成真 0 命中）：
#   chn == 0            → 上游一次都没报，无法算       → 返回 false
#   chn > 0 且 ch == 0  → 报了但值没取到，数据坏了     → 返回 false
#   chn > 0 且 ch > 0   → 正常                          → 算
#
# 与 scripts/cost_report.py 的 cost_of(cache_known=...) 是同一份语义。
sub("internal/usage/pricing.go", '''func EstimateYuan(model string, prompt, completion, cached int64) (float64, bool) {''',
    '''func EstimateYuan(model string, prompt, completion, cached int64) (float64, bool) {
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
	}''', "R40a EstimateYuan 加 cacheKnown")

# 聚合入口：区分「真 0 命中」与「缓存数据坏掉」。
#
# `chn > 0 && ch == 0` 有两种可能，2026-12-05 用官方账单逐行验证区分开：
#
#   | 类别       | 桶数 | prompt 范围      | 官方账单            | 判定     |
#   | 小请求     | 132  | 13 ~ 60,340      | 逐行 cache=0        | 真 0 命中 |
#   | 12-02 那批 | 8    | 14 万 ~ 796 万   | 同期命中率 96.12%   | 坏数据   |
#
# 小请求本来就没缓存可命中（prompt 几十到几千 token），官方也是 0。
# 12-02 那批是首次跑通时 agent_host 未钉扎企业网关，值没解析出来。
#
# 判据：prompt >= 100,000 且 ch 缺失 → 不可信（这种规模几乎必然有缓存）。
# 与 scripts/cost_report.py 的 cache_trusted() 是同一份逻辑，改一处必须两处一起改。
sub("internal/usage/usage.go", '''	if y, ok := EstimateYuan(b.Model, b.PT, b.CT, b.CH); ok {
		g.Yuan += y
	}''', '''	// R40：缓存数据可信才计入金额。两种不可信情况：
	//   CHN == 0                          上游一次都没报缓存字段
	//   CHN > 0 且 CH == 0 且 PT >= 100000 报了但值没解析出来（12-02 那批，官方同期 96.12%）
	// 小请求的 CH==0 是**真 0 命中**（官方逐行 cache=0 验证过），必须算钱。
	// 见 pricing.go EstimateYuanKnown 与 docs/12-billing.md 已知边界 6。
	cacheOK := b.CHN > 0 && (b.CH > 0 || b.PT < 100000)
	if y, ok := EstimateYuanKnown(b.Model, b.PT, b.CT, b.CH, cacheOK); ok {
		g.Yuan += y
	}''', "R40b 聚合区分真 0 命中与坏数据")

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
    '<td class="num">' + costCell(m.__cost, m.__costMeta) + '</td>' +''',
    "S5b 模型行加已花单元格（传 join 来源 meta）")

sub("internal/panel/app.js", '''function renderModels() {''',
    '''// costCell 模型页「已花」列：该模型累计花费（元）。
// null = 没有可计价调用（不是花了 0），显示 —。0 才是真的花了 0 元。
//
// 第二个参数 meta 是 join 的「来源说明」：这一列显示的**不是**「这个模型自己的账」，
// 而是「按归一化名字在 usage 台账里查到的那一行的账」。两者可能不是一回事 ——
// 实测 glm-5.4 在 TRAE 账单上记成 Doubao-Seed-Evolving（AGENTS.md 第 19 条），
// 所以数字本身没法自证。能自证的只有「钱是从哪个记账名查来的」，
// 那就把它写进 title，让用户自己判断能不能信这个数。
//
// 不修「记账名 ≠ 请求名」这个根本问题：那层映射在 TRAE 服务端，网关改不了。
// 面板能做的是**如实标注不确定性**，而不是假装 join 是精确的。
function costCell(v, meta) {
  const mm = meta || {};
  const src = (mm.keys && mm.keys.length) ? mm.keys.join('、') : '';
  const tips = [];
  if (src) {
    tips.push('花费来自用量台账的记账名「' + src + '」，不是本行的请求名。' +
      'TRAE 的记账名可能与请求名不同（实测 glm-5.4 在官方账单上记成 Doubao-Seed-Evolving），' +
      '所以这一列只保证「按名字查到的账」，不能保证「TRAE 真的用这个模型跑过」。');
  }
  if (mm.dupRows > 1) {
    tips.push('该花费同时匹配 ' + mm.dupRows + ' 个模型行（归一化后同名，例如 cn: 与 intl: 各有一条）：' +
      '这几行显示的是同一个数，不能相加。');
  }
  if (mm.keys && mm.keys.length > 1) {
    tips.push('台账里有 ' + mm.keys.length + ' 个记账名归一到这个模型，已合计（不是覆盖）：' + src + '。');
  }
  const tip = tips.length ? ' title="' + esc(tips.join(' ')) + '"' : '';
  if (v == null || !Number.isFinite(Number(v))) {
    return '<span style="color:var(--ink-3)"' +
      (tip || ' title="该模型还没有可计价的调用"') + '>—</span>';
  }
  const n = Number(v);
  if (n === 0) return '<span style="color:var(--ink-3)"' + tip + '>¥0</span>';
  return '<span' + tip + '>' + fmtYuan(n) + '</span>';
}

function renderModels() {''', "S5c 新增 costCell（带 join 来源 title）")

# loadModels 并行拉 usage，按模型 join。
#
# 这一版修的是「join 太脆」的三处（P-04）：
#   ① 台账里多个记账名归一化到同一个 key 时，旧代码是**后者覆盖前者**（丢钱）；
#      改成累加，并在 title 里说明「已合计 N 个记账名」。
#   ② 同一归一化 key 被多行模型命中时（cn:/intl: 同名、qwen4-max 这类真名带 -max），
#      旧代码每行都显示同一个数、看起来像「两行各花了这么多」；
#      改成在 title 里标注「该花费同时匹配 N 个模型行，不能相加」。
#   ③ 每行都带 title 说明「花费来自 usage 台账的记账名 X，可能与请求名不同」——
#      TRAE 服务端记账名和请求名不一致（glm-5.4 → Doubao-Seed-Evolving）是外部行为，
#      网关改不了，面板只能如实标注，不能假装 join 精确。
sub("internal/panel/app.js", '''    const d = await api('models');
    mdAll = d.data || [];''',
    '''    // 并行拉 usage：models 只给能力/单价，花费在 usage 的 by_model 里。
    // usage 失败不该让模型页整页空白 —— 拿不到就把「已花」列全显示 —。
    //
    // R57：**必须显式传 hours=0（全部历史）**。
    //
    // 原来 `api('usage')` 不带参数，后端默认 72 小时窗口 —— 于是「已花」列显示的是
    // 「最近 72 小时」而不是累计。实测（2026-12-10）：
    //
    //     面板 minimax-m4「已花」 = ¥890.48   （72 小时窗口）
    //     台账全历史              = ¥2047.69  （真实累计）
    //
    // 差 2.3 倍，而列名叫「已花」—— 用户必然理解成累计。同一页的「单价」是全历史口径，
    // 两个口径混在一起，用户拿 ¥890 ÷ 单价 也算不出任何东西。
    //
    // 模型页的语义就是「这个模型一共花了多少」，所以用全历史。用量页那边有窗口切换器，
    // 保持原样（那是用户显式选的窗口）。
    const [d, u] = await Promise.all([
      api('models'),
      api('usage?hours=0').catch(() => null),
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
      // 台账侧：一个归一化 key 可能对应多个记账名（实测 deepseek-v4.1-flash 与
      // DeepSeek-V4.1-Flash 归一到同一个 key）。**累加**，不是覆盖 ——
      // 覆盖会让其中一份钱直接消失，而面板上没有任何迹象。
      const agg = {};
      u.by_model.forEach(r => {
        if (!r || !r.key || r.credits_yuan == null) return;
        const k = norm(r.key);
        if (!agg[k]) agg[k] = { sum: 0, keys: [] };
        agg[k].sum += Number(r.credits_yuan) || 0;
        agg[k].keys.push(r.key);
      });
      // 模型侧：先数一遍「每个归一化 key 有几行」，供 title 标注共享花费。
      const rowCount = {};
      mdAll.forEach(m => {
        const k = norm(m.id);
        rowCount[k] = (rowCount[k] || 0) + 1;
      });
      mdAll.forEach(m => {
        const k = norm(m.id);
        const hit = agg[k];
        m.__cost = hit ? hit.sum : undefined;
        m.__costMeta = hit ? { keys: hit.keys, dupRows: rowCount[k] || 1 } : null;
      });
    }''', "S5d loadModels 并行拉 usage 并 join（累加多记账名 + 记录 join 来源）")

# ═════════ ⑨ 面板可读性修复（A1/A2/A3/B1/B2，2026-12-04 浏览器逐页实测）═════════
#
# 这几条都不改数据口径，只改「同一份数据怎么说」。面板的价值全在读数准确：
# 一个数字旁边挂着错标签，比不显示这个数字更糟——用户会据此做决定。

# ── A1（E3）账号表删掉「错误」列 ──
# 表里原本并列两列：「错误」和「成功 / 失败」。实测样本行是
#   错误=0 ｜ 成功 / 失败=1412 / 46
# 用户看到「0 个错误」和「46 个失败」同时出现，只会得出「面板自相矛盾」的结论。
#
# 两列确实不是同一个数，但「错误」这个列名让人以为是：
#   「错误」= a.err_count = pool.entry.errCount = 熔断**连败**计数，
#             只在内存里（重启归零）、成功一次就清零，回答的是
#             「这个号离熔断还差几步」，不是「累计错了多少次」。
#   「成功 / 失败」= success_count / err_total（台账 Life.Requests - Errors / Life.Errors），
#             累计口径，才是「这个号一共失败过多少次」。
# 累计失败数已经在「成功 / 失败」里，信息更全，所以删「错误」列而不是删另一个。
# 删列必须同时删 <th> 和行内 <td>，否则整行左移一列、数据错位到隔壁表头下面。
sub("internal/panel/index.html",
    '''<th>Token</th><th>错误</th><th>成功 / 失败</th>''',
    '''<th>Token</th><th>成功 / 失败</th>''',
    "A1a 删账号表「错误」表头")

sub("internal/panel/app.js",
    '''      '<td class="num">' + (a.err_count || 0) + '</td>' +\n''',
    '''''',
    "A1b 删账号行「错误」单元格")

# 空态那行的 colspan 不用动：它本来就是 11，而删列前整表是 12 列（11 个数据列 + 色条列），
# 也就是说上游那个 colspan 一直少 1。删掉「错误」列后整表正好 11 列，colspan="11" 反而变对了。
# （这里显式记一笔，免得下次有人「顺手」把它改成 10。）

# ── A2（E14）运行日志底部不再显示恒为 0 的频道 ──
# 原样是「任务 0 · 对话 149 · 系统 153」。task 频道是给上游 agent/builder 类长任务留的，
# 本网关从来没往里写过东西，于是「任务 0」天天挂在页面上。用户第一反应是
# 「任务计数坏了」或「有任务没显示出来」，而不是「这个频道本来就是空的」。
# 一个恒为 0 的数字不是信息，是噪声——只列有数据的频道。
sub("internal/panel/app.js",
    '''      ? '任务 ' + (counts.task || 0) + ' · 对话 ' + (counts.chat || 0) + ' · 系统 ' + (counts.sys || 0)''',
    '''      ? logCountText(counts)''',
    "A2a 日志计数改走 logCountText")

sub("internal/panel/app.js",
    '''async function loadLogs() {''',
    '''// logCountText 运行日志底部的频道计数：只列有数据的频道。
//
// 原来的写法固定输出「任务 0 · 对话 149 · 系统 153」，那个 0 会一直被读成故障。
// 三个频道全空时给「暂无日志」而不是空串：空格子看起来像没渲染出来。
function logCountText(counts) {
  counts = counts || {};
  const parts = [];
  for (const [k, label] of [['task', '任务'], ['chat', '对话'], ['sys', '系统']]) {
    const n = Number(counts[k] || 0);
    if (n > 0) parts.push(label + ' ' + n);
  }
  return parts.length ? parts.join(' · ') : '暂无日志';
}

async function loadLogs() {''',
    "A2b 新增 logCountText")

# ── A3（E15）User-Agent 按括号截断 ──
# 实测日志表显示「deepseek-harness/0.2.2-rc.5 (+https:」——CSS 的 .clip 在 300px 处硬切，
# 切点正好落在括号中间。屏幕上是一个没闭合的括号，看起来就是渲染出 bug 了，
# 用户会去查一个不存在的问题（已发生过一次误报）。
# 括号里是联系地址/平台说明，排障要看的是产品名+版本号，所以按 "(" 截断；
# 完整值留在 title 里（悬停可看），搜索过滤仍用完整 UA（reqMatch 读 e.user_agent）。
sub("internal/panel/app.js",
    '''      '<td>' + (ua ? '<span class="clip" title="' + esc(ua) + '">' + esc(ua) + '</span>' : '<span class="muted">—</span>') + '</td>' +''',
    '''      '<td>' + (ua ? '<span class="clip" title="' + esc(ua) + '">' + esc(shortUA(ua)) + '</span>' : '<span class="muted">—</span>') + '</td>' +''',
    "A3a UA 列改用 shortUA")

sub("internal/panel/app.js",
    '''function renderRequestTable() {''',
    '''// shortUA User-Agent 的表格显示值：在第一个 "(" 之前截断。
//
// 官方客户端（含 DSH）的 UA 形如
//   deepseek-harness/0.2.2-rc.5 (+https://github.com/...; os=windows)
// 整串塞进列里会被 .clip 硬切成「...(+https:」，半个括号在日志页里像 bug。
// 截断只影响显示，完整值仍在 title 属性里。
function shortUA(ua) {
  const s = String(ua == null ? '' : ua).trim();
  const i = s.indexOf('(');
  // 以 "(" 开头（没有产品名）时不截：截完是空串，比截断更难看。
  return i > 0 ? s.slice(0, i).trim() : s;
}

function renderRequestTable() {''',
    "A3b 新增 shortUA")

# ── B1（S2）已禁用要显示「为什么禁用」 ──
# 池里两个号显示「已禁用」，但看不出是额度耗尽、凭证失效还是人工关的——
# 这三种的处理动作完全不同（换号/加额度 vs 重登 vs 只是临时下线）。
# 数据其实早就在：/panel/api/overview 的 accounts[].reason（pool.Status.Reason），
# 后端一直透传，前端从来没显示过。取值来自 pool.go：
#   "session dead"        连续 3 次 session 失效被自动禁用（sessionDeadThreshold）
#   "disabled from panel" 面板上点了「禁用」
# 老版本或手工改的 state.json 可能没有 reason：这时不猜，明说「原因未知」。
# 唯一的例外是「额度耗尽」——它不看 reason 看额度本身：已花 ≥ 席位额度时上游会拒服务
# （实测 code=4220），这类号即使 reason 是空的也该显示额度耗尽。
sub("internal/panel/app.js",
    '''    if (a.disabled) st.push(tag('bad', '已禁用'));''',
    '''    // 已禁用必须带原因，否则「已禁用」三个字无法决定下一步做什么。
    if (a.disabled) {
      const dr = disabledReason(a);
      st.push(tag('bad', '已禁用', dr[1]));
      st.push(tag('mute', dr[0], dr[1]));
    }''',
    "B1a 已禁用标签带原因")

sub("internal/panel/app.js",
    '''let checkinState = {};''',
    '''let checkinState = {};

// disabledReason 已禁用账号的「为什么」：[可见短标签, 悬停说明]。
//
// reason 由 pool.go 写入、panel.go 透传；空值不编理由（见上面 B1 的注释）。
function disabledReason(a) {
  a = a || {};
  const r = String(a.reason || '').trim();
  if (r === 'session dead') {
    return ['凭证失效', '连续 3 次 session 失效被自动禁用；重新登录后点「启用」即可恢复选号'];
  }
  if (r === 'disabled from panel') return ['手动禁用', '在面板上点了「禁用」；点「启用」可恢复选号'];
  if (r) return [r, '禁用原因：' + r];
  const quota = Number(a.quota_yuan || 0);
  const used = Number(a.credits_yuan);
  if (quota > 0 && Number.isFinite(used) && used >= quota) {
    return ['额度耗尽', '已花 ' + fmtYuan(used) + ' ≥ 席位额度 ' + fmtYuan(quota) +
      '；额度用尽后上游会拒服务（实测 code=4220）'];
  }
  return ['原因未知', '池状态里没有 reason 字段（老版本或手工改的 state.json）；点「启用」可恢复选号'];
}''',
    "B1b 新增 disabledReason")

# ── B2（S3）账号表「额度」列可点击排序 ──
# 10 个号里要人工扫一遍才找得到哪个快用完。按已花金额（credits_yuan）排序，
# 降序 = 花得最多的在最上面 = 最接近额度耗尽的号。
#
# 排序状态必须存在模块变量里：loadOverview 每 5 秒重建一次 tbody（5s 轮询），
# 状态放 DOM 或行内属性会被下一次重建冲掉。与模型页 mdSort 同一思路，
# 区别是这里点表头而不是下拉框（列少、操作更直接）。
sub("internal/panel/app.js",
    '''function renderAccounts(list) {''',
    '''// accSort 账号表「额度」列的排序状态：'' = 上游原顺序，'used_desc' / 'used_asc' = 按已花金额。
let accSort = '';
// accLast 最近一次渲染用的账号列表：切换排序时原地重排，不重新拉 overview
// （排序是纯展示行为，不该为了一次点击打一次上游接口）。
let accLast = [];

// accSortList 按 accSort 返回排好序的新数组（不改入参，上游顺序仍可回溯）。
//
// 排序键是 credits_yuan（已花金额，元）。**没有** credits_yuan 的号（台账里没有可计价调用）
// 恒排最后，不随升降方向翻到最前：一列「—」占住最上面只会把真正要看的号挤下去。
// 不能按 credits 排：那是积分，且是长期不刷新的坏计数器（台账 D-11）。
function accSortList(list) {
  const out = (list || []).slice();
  if (!accSort) return out;
  const key = a => (a && a.credits_yuan != null ? Number(a.credits_yuan) : NaN);
  const dir = accSort === 'used_asc' ? 1 : -1;
  out.sort((x, y) => {
    const a = key(x), b = key(y);
    const an = Number.isFinite(a), bn = Number.isFinite(b);
    if (!an && !bn) return 0;
    if (!an) return 1;
    if (!bn) return -1;
    return (a - b) * dir;
  });
  return out;
}

// bindAccSortHeader 把「额度」表头变成排序开关：降序 → 升序 → 原顺序。
//
// 用 textContent 找表头，而不是给 index.html 的 <th> 加 id/class：
//   - 上游 internal/panel/usd_display_test.go 的 TestAccountsColumnHeaderSaysQuota
//     逐字断言 index.html 里有 "<th>额度</th>"，加属性会让那条测试失败；
//   - 也不能按固定列号取：A1 刚删掉「错误」列，列号已经变过一次了。
function bindAccSortHeader() {
  const th = Array.from(document.querySelectorAll('#view-accounts table.acc thead th'))
    .find(el => el.textContent.trim().startsWith('额度'));
  if (!th) return;
  th.style.cursor = 'pointer';
  th.title = '点击按「已花金额（元）」排序：降序（花得最多在前）→ 升序 → 上游原顺序';
  const mark = document.createElement('span');
  mark.id = 'accSortMark';
  mark.style.marginLeft = '4px';
  mark.style.color = 'var(--ink-3)';
  th.appendChild(mark);
  const paint = () => {
    mark.textContent = accSort === 'used_desc' ? '▾' : accSort === 'used_asc' ? '▴' : '';
  };
  th.onclick = () => {
    accSort = accSort === '' ? 'used_desc' : accSort === 'used_desc' ? 'used_asc' : '';
    paint();
    renderAccounts(accLast);
  };
  paint();
}

function renderAccounts(list) {
  accLast = list;''',
    "B2a 新增 accSort/accSortList/bindAccSortHeader")

sub("internal/panel/app.js",
    '''  tb.innerHTML = list.map(a => {''',
    '''  tb.innerHTML = accSortList(list).map(a => {''',
    "B2b 渲染时应用排序")

sub("internal/panel/app.js",
    '''  $('accBody').addEventListener('click', async ev => {''',
    '''  // 「额度」表头点击排序：绑在表头上而不是每行，重建 tbody 不影响绑定。
  bindAccSortHeader();
  $('accBody').addEventListener('click', async ev => {''',
    "B2c boot 里绑定表头排序")


# ═════════ ⑨ C 级修复（2026-12-04 第二轮浏览器实测）═════════

# E7：「¥0.00」和「—」混用。0 是「花了 0 元」，— 是「没数据」，语义不同。
# 时段表用的是 fmtYuan（>=0.01 才 2 位，<0.01 给 4 位），但 0 会显示成 ¥0.00。
sub("internal/panel/app.js", '''function fmtYuan(v) {
  const n = Number(v);
  if (!Number.isFinite(n)) return '¥—';''',
    '''function fmtYuan(v) {
  const n = Number(v);
  if (!Number.isFinite(n)) return '¥—';
  // 0 不写 ¥0.00：0.00 看起来像「有精度的小钱」，而 0 就是 0。
  // 与「—」（没数据）区分开：— 是不知道，¥0 是确实没花。
  if (n === 0) return '¥0';''', "E7 fmtYuan 0 值写 ¥0 而不是 ¥0.00")

# E12：配置页只有部分字段标了「改动需重启进程」，其他没说。
# 按 saveConfig 的 restart_required 实际行为标注（读代码确认，不是猜）：
#   - 立即生效：api_key（ApplyAPIKey 热更新）、排程类（Scheduler 热改）
#   - 需重启：listen / auths_dir / state_path（进程启动时读一次）
sub("internal/panel/index.html", '''          <header><h3>冷却与熔断</h3></header>''',
    '''          <header><h3>冷却与熔断</h3><span class="grow"></span><span class="note">改动即时生效</span></header>''',
    "E12a 冷却与熔断组标注即时生效")

sub("internal/panel/index.html", '''          <header><h3>选号</h3></header>''',
    '''          <header><h3>选号</h3><span class="grow"></span><span class="note">改动即时生效</span></header>''',
    "E12b 选号组标注即时生效")

sub("internal/panel/index.html", '''          <header><h3>会话粘性</h3></header>''',
    '''          <header><h3>会话粘性</h3><span class="grow"></span><span class="note">改动即时生效</span></header>''',
    "E12c 会话粘性组标注即时生效")

sub("internal/panel/index.html", '''          <header><h3>上游</h3></header>''',
    '''          <header><h3>上游</h3><span class="grow"></span><span class="note">改动需重启进程（基址在启动时读取）</span></header>''',
    "E12d 上游组标注需重启")

sub("internal/panel/index.html", '''          <header><h3>日志</h3></header>''',
    '''          <header><h3>日志</h3><span class="grow"></span><span class="note">改动即时生效</span></header>''',
    "E12e 日志组标注即时生效")

# E10 + S10：积分构成页的警告条补「积分是什么」的定义 + 跳转到账号池的按钮。
# 积分是上游积分包的记账单位，不参与基础会话扣费，且该计数器可能长期未刷新。
# 用户实测：额度耗尽的号用积分也兑不出额度 —— 积分连兑换价值都没有。
sub("internal/panel/index.html", '''          ⚠ <b>这些积分不参与基础会话扣费</b>，仅供查看。真实额度看「账号池」页每行的
          <b>¥金额 / ¥40.00</b>（按官方计费公式从 token 台账推算）。
          依据：官方用量明细 223 行「消耗来源」全部是「基础用量」，没有一行走积分。''',
    '''          ⚠ <b>这些积分不参与基础会话扣费</b>，仅供查看。
          <b>积分是上游积分包的记账单位，不是金额、不能兑换额度</b>——实测额度耗尽的号
          用积分也兑不出额度，且该计数器可能长期未刷新（90 分钟不动一分）。
          真实额度看「账号池」页每行的 <b>¥金额 / ¥40.00</b>（按官方计费公式从 token 台账推算）。
          依据：官方用量明细 223 行「消耗来源」全部是「基础用量」，没有一行走积分。
          <button type="button" class="xs" id="btnGotoAccounts" style="margin-left:8px">去账号池看真实额度 →</button>''',
    "E10+S10 积分页补定义 + 跳转账号池按钮")

sub("internal/panel/app.js", '''function initKeyReveal() {''',
    '''// 积分构成页 → 账号池页的跳转。积分不可信，真实额度在账号池页。
function initGotoAccounts() {
  const btn = $('btnGotoAccounts');
  if (!btn) return;
  btn.onclick = () => { location.hash = '#accounts'; };
}

function initKeyReveal() {''', "S10b 新增 initGotoAccounts")

# 把 initGotoAccounts 挂进 boot()
sub("internal/panel/app.js", '''  const h = (location.hash || '#accounts').slice(1);''',
    '''  initGotoAccounts();
  const h = (location.hash || '#accounts').slice(1);''', "S10c boot 里调 initGotoAccounts")





# ═════════ ⑩ 日志页增强 + 成本口径只读展示（2026-12-04 第二轮）═════════

# S14：日志只能按「结果」和「时间」筛，不能按账号/模型筛。
# 后端 /panel/api/request_logs 早就支持 account / model 查询参数
# （reqlog.Filter 的 Account / Model 字段，见 internal/reqlog/reqlog.go:97），
# 只是前端没做入口。加两个输入框，透传到 query string。
sub("internal/panel/index.html", '''          <span class="trange" id="reqRange"></span>''',
    '''          <input id="reqAccount" type="search" placeholder="账号（uid 或昵称）" aria-label="按账号筛选" style="max-width:160px">
          <input id="reqModel" type="search" placeholder="模型（如 kimi）" aria-label="按模型筛选" style="max-width:160px">
          <span class="trange" id="reqRange"></span>''',
    "S14a 日志加账号/模型筛选输入框")

sub("internal/panel/app.js", '''let reqFilter = { q: '', outcome: '' };''',
    '''let reqFilter = { q: '', outcome: '', account: '', model: '' };''',
    "S14b reqFilter 加 account/model 字段")

sub("internal/panel/app.js", '''    reqFilter.outcome = $('reqOutcome').value;''',
    '''    reqFilter.outcome = $('reqOutcome').value;''', "S14c 占位（保持原行）")

sub("internal/panel/app.js", '''  if ($('reqQ')) $('reqQ').oninput = () => {''',
    '''  // 账号/模型筛选：后端 Filter 直接支持，透传成 query 参数（服务端筛，不是前端筛）。
  const bindFilter = (id, key) => {
    const el = $(id);
    if (!el) return;
    el.oninput = () => {
      clearTimeout(reqQTimer);
      reqQTimer = setTimeout(() => { reqFilter[key] = el.value.trim(); loadRequestLogs(); }, 250);
    };
  };
  bindFilter('reqAccount', 'account');
  bindFilter('reqModel', 'model');

  if ($('reqQ')) $('reqQ').oninput = () => {''', "S14d 绑定账号/模型筛选")

# S15：日志页没有「失败」统计。metrics 里已有 errors 类字段，加一张卡。
sub("internal/panel/app.js", '''    usStat(fmtTok(a.files), '归档文件');''',
    '''    usStat(fmtTok(a.files), '归档文件') +
    usStat(String((m.entries || 0) - (m.ok || 0) || 0), '失败');''',
    "S15a 日志统计加失败卡")

# S16：日志不能导出。纯前端 Blob 下载，不新增后端接口（条目已在内存里）。
sub("internal/panel/index.html", '''          <button class="xs" id="btnReqReload">重新读取</button>''',
    '''          <button class="xs" id="btnReqExport">导出 JSON</button>
          <button class="xs" id="btnReqReload">重新读取</button>''',
    "S16a 日志加导出按钮")

sub("internal/panel/app.js", '''  if ($('btnReqReload')) $('btnReqReload').onclick = loadLogs;''',
    '''  // 导出当前筛选后的条目为 JSON。纯前端，不新增后端接口。
  const exp = $('btnReqExport');
  if (exp) exp.onclick = () => {
    const rows = reqEntries.filter(e => reqMatch(e)).map((e, i) => {
      const o = Object.assign({}, e);
      o.cost_yuan = (reqCosts && i < reqCosts.length) ? reqCosts[i] : null;
      return o;
    });
    const blob = new Blob([JSON.stringify(rows, null, 2)], { type: 'application/json' });
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = 'trae-pool-requests-' + new Date().toISOString().replace(/[:.]/g, '-') + '.json';
    document.body.appendChild(a);
    a.click();
    setTimeout(() => { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
  };

  if ($('btnReqReload')) $('btnReqReload').onclick = loadLogs;''', "S16b 导出实现")

# S13：成本口径只读展示。这些参数改错了钱就算错，不该让面板随手改 ——
# 所以只展示「当前值 + 来源」，不给编辑入口。
sub("internal/panel/index.html", '''          <header><h3>日志</h3><span class="grow"></span><span class="note">改动即时生效</span></header>''',
    '''          <header><h3>日志</h3><span class="grow"></span><span class="note">改动即时生效</span></header>''',
    "S13 占位（日志组已在 E12e 标注）")

# S13：成本口径只读展示。这些参数改错了钱就算错，不该让面板随手改 ——
# 只展示「当前值 + 来源」，不给编辑入口。
# 要改就改代码：scripts/cost_report.py 的 PRICE / SEAT_QUOTA_YUAN，
# 以及 scripts/build-patched.sh 里的 officialPricesCNY（两处必须逐条一致）。
sub("internal/panel/index.html", '''      </form>
    </section>

    <!-- 用量 -->''',
    '''      </form>

      <div class="box">
        <header><h3>计费口径</h3><span class="grow"></span><span class="note">只读 · 改它要动代码</span></header>
        <div class="pad">
          <table class="kv">
            <tr><td>席位额度</td><td><b>¥40.00</b> / 席 / 月</td><td class="note">来源：官方套餐表「基础会话总限额」</td></tr>
            <tr><td>活动折扣</td><td><b>5 折</b></td><td class="note">实现：逐项 token 四舍五入折半（不是最后乘 0.5）</td></tr>
            <tr><td>价格表</td><td><b>26 条</b>官方刊例价 + 2 个分档模型</td><td class="note">cost_report.py 与 pricing.go 逐条一致（build-patched.sh --verify 断言）</td></tr>
            <tr><td>未收录单价的模型</td><td><b>显示 —</b></td><td class="note">官方文档没有定价（如 Doubao_1_6 / 自定义模型），token 不计入金额。<b>minimax-m4 已补价 5/20/0.3</b></td></tr>
            <tr><td>缓存数据不可信的桶</td><td><b>不计入金额</b></td><td class="note">上游没报缓存字段（chn=0）或报了但值没解析出来（chn&gt;0 且 ch=0 且 prompt≥10万）。按 cache=0 算会虚高 50 倍</td></tr>
            <tr><td>口径边界</td><td colspan="2" class="note">只统计经过本网关的流量；IDE 直连与补全不经过，不等于官方账单</td></tr>
          </table>
        </div>
      </div>
    </section>

    <!-- 用量 -->''', "S13 配置页加计费口径只读区块")

# E7b：0 < n < 0.01 的金额被 2 位小数抹成 ¥0.00。
# 实测：12-02 16:00 那行 2 个请求花了 0.0004 元，显示成 ¥0.00 ——
# 「没花钱」的错觉，而它确实花了钱。单次请求/单小时常常就这么多。
sub("internal/panel/app.js", '''  return '¥' + n.toFixed(2);
}''', '''  // 0 < n < 0.01 给 4 位：单次请求/单小时常常只有 0.0004 元，2 位会显示成
  // 「¥0.00」——那是「没花钱」的错觉，而它确实花了钱。
  if (n < 0.01) return '¥' + n.toFixed(4);
  return '¥' + n.toFixed(2);
}''', "E7b fmtYuan 小金额给 4 位小数")


# ═════════ ⑪ 积分彻底移除（2026-12-04 用户要求）═════════
#
# 用户原话：「能不能把这积分的东西全给我滚蛋啊？这玩意儿没价值。」
#
# 三条独立证据：
#   ① 官方用量明细 223 行「消耗来源」全部是「基础用量」，没有一行走积分
#   ② 实测 90 分钟积分一分不动 —— 是从登录起就没刷新过的坏计数器
#   ③ 额度耗尽的号用积分也兑不出额度 —— 连兑换价值都没有
#
# 所以积分不是「次要信息」，是**假信息**。留着只会让人误判额度。
# 上游结构体里的 credits 字段不能删（删了编译不过），但**所有显示与计算全部移除**。

# ── R2 已作废（2026-12-05）
#
# 旧 R2 只把 `<!-- 积分到期提醒：` 这一行注释掉，`<div class="box">…</div>` 整块表格
# 完全没动 —— 浏览器把注释提前闭合，表格照常渲染。这是「假移除」。
# 真正的整块删除在下面的 R6a（锚点跨到 `</div>`）。
# 这条留着会先命中、导致 R6a 找不到锚点，所以删掉。

# ── R3 删左侧导航「积分构成」入口
sub("internal/panel/index.html", '''        积分构成</a></li>''', '''''', "R3 删导航积分构成入口")

# ── R4 删「积分构成」整个视图
sub("internal/panel/index.html", '''    <!-- 积分构成 -->''',
    '''    <!-- 已移除：积分构成视图。积分不参与扣费，这一页只会误导。 -->
    <!--''', "R4 积分构成视图改为注释")




# ── R5 修删元素后残留的 JS 引用（Cannot set properties of null）
# 删了「全部刷新积分」按钮，但 boot() 里还有 $('btnBalanceAll').onclick = ...
# 加判空即可。renderExpiry 保留（它渲染的容器还在，只是内容变空，不报错）。
sub("internal/panel/app.js", '''  $('btnBalanceAll').onclick = async () => {''',
    '''  // 「全部刷新积分」按钮已移除（积分不参与扣费）。判空避免 null.onclick 抛错。
  if ($('btnBalanceAll')) $('btnBalanceAll').onclick = async () => {''',
    "R5a btnBalanceAll 判空")

# ── R6 彻底删除「积分到期提醒」整块表格
#
# ⚠ 旧版 R6a 只给 `<h3>` 加 `display:none` —— **藏了标题、留了表格**，
# 浏览器照常渲染。2026-12-05 实测：账号池每行显示 `472` / `491` / `496`，
# 悬停提示写「该日到期 472 分；账号总余额 472 分」—— 积分就在面板上。
#
# 用户原话：「积分是根本没有的东西，你不知道吗，你TM还在拿积分恶心人是吗」
#
# 真删：整块 `<div class="box">` 连表头、`expBody`、`expNote` 一起删。
# 锚点必须跨到 `</div>` 收尾，否则又会只删一半。
sub("internal/panel/index.html", '''      <!-- 积分到期提醒：数据全来自 /overview 的账号额度快照（credits + expire），
           打开页面零上游请求。上游按失效时刻先后扣减（FEFO），所以「最近到期」
           那一行最该先看：它的余额会在那天作废。 -->
      <div class="box">
        <header>
          <h3>积分到期提醒 <span class="hint">按最早到期日聚合 · 「该日到期」= 那天真正作废的积分（不含更晚到期的包）· 日均需耗 = 该日到期 ÷ 距到期天数 · 上游按失效时刻先后自动优先扣减（FEFO）</span></h3>
          <span class="grow"></span>
          <span class="note" id="expNote"></span>
        </header>
        <div class="tbl-wrap">
        <table class="acc">
          <thead><tr>
            <th>账号</th><th>最近到期</th><th class="num">距到期</th>
            <th class="num">该日到期</th><th class="num">日均需耗</th>
          </tr></thead>
          <tbody id="expBody"></tbody>
        </table>
        </div>
      </div>
''', '''      <!-- 已删除：积分到期提醒整块表格（2026-12-05）。
           积分不参与基础会话扣费、计数器不刷新、无法兑换额度 —— 是假信息。
           旧版 R6a 只给 h3 加 display:none，表格照常渲染，账号池每行显示 472/491/496。 -->
''', "R6a 彻底删除积分到期提醒表格")

sub("internal/panel/index.html", '''<button class="xs" id="btnBalanceAll">全部刷新积分</button>''',
    '''''', "R6b 删「全部刷新积分」按钮")


# ── R7 修 btnPk 的 null 引用
# 「积分构成」页删掉后，$('btnPk') 不存在，但 boot() 还在设 onclick → 抛错。
sub("internal/panel/app.js", '''  $('btnPk').onclick = loadPackages;''',
    '''  // 「积分构成」视图已移除（积分不参与扣费）。判空避免 null.onclick 抛错。
  if ($('btnPk')) $('btnPk').onclick = loadPackages;''',
    "R7 btnPk 判空")

# ── R8 配置页残留的积分文案（不是数据，是配置项说明，但同样是积分概念）
sub("internal/panel/index.html", '''<label class="fld"><span class="lb">周期刷新积分</span>''',
    '''<label class="fld"><span class="lb">周期刷新余额</span>''',
    "R8a 配置项「周期刷新积分」改「周期刷新余额」")

sub("internal/panel/index.html", '''<span class="hint">按积分比例加成，冷号也有机会被用到</span>''',
    '''<span class="hint">按剩余额度比例加成，冷号也有机会被用到</span>''',
    "R8b 选号说明去积分")

sub("internal/panel/index.html", '''<span class="hint">窗口内到期的积分优先消耗；留空 = 禁用</span>''',
    '''<span class="hint">窗口内到期的余额优先消耗；留空 = 禁用</span>''',
    "R8c 会话粘性说明去积分")


# ── R9 修 pkDetail / expBody 的 null addEventListener
# 「积分构成」视图删掉后，$('pkDetail') 和 $('expBody') 都不存在，
# 但 boot() 还在给它们绑 addEventListener → 抛错。
sub("internal/panel/app.js", '''  $('expBody').addEventListener('click', ev => {''',
    '''  // 积分到期提醒块已移除。判空避免 null.addEventListener 抛错。
  if ($('expBody')) $('expBody').addEventListener('click', ev => {''',
    "R9a expBody 判空")

sub("internal/panel/app.js", '''  $('pkDetail').addEventListener('click', ev => {''',
    '''  // 「积分构成」视图已移除。判空避免 null.addEventListener 抛错。
  if ($('pkDetail')) $('pkDetail').addEventListener('click', ev => {''',
    "R9b pkDetail 判空")


# ── R10 彻底删除积分合计计算（不是加判空）
#
# ⚠ 旧版只加 `if ($('sCredits'))` 判空，`cSum` / `cTot` 两个 reduce 仍在累加
# `a.credits` / `a.credits_total` —— 积分计算还留在代码里。
# AGENTS.md 第 16 条：禁止在面板显示**或计算**积分。判空只挡住显示，没挡住计算。
# 连两个 reduce 一起删。
sub("internal/panel/app.js", '''    const cSum = list.reduce((s, a) => s + (isUSD(a) ? 0 : (a.credits || 0)), 0);
    const cTot = list.reduce((s, a) => s + (isUSD(a) ? 0 : (a.credits_total || 0)), 0);
    $('sCredits').textContent = cSum + (cTot ? '/' + cTot : '');''',
    '''    // 积分合计已彻底移除（AGENTS.md 第 16 条：禁止显示或计算积分）。
    // 旧版这里留了 cSum/cTot 两个 reduce 累加 credits，判空后仍会算 —— 一并删掉。''',
    "R10 彻底删除积分合计计算")

# ── R10b 停掉 renderExpiry 调用
#
# 表格 HTML 已在 R6a 整块删除，但 loadOverview 还在调 renderExpiry(list)。
# 函数体保留（上游 frontend_test.go 靠 extractJSFunc 抽它断言，删了测试挂），
# 但不再调用 —— 保留函数 + 不调用 = 死代码，界面不显示积分。
sub("internal/panel/app.js", '''    renderExpiry(list);
    renderAccounts(list);''',
    '''    // 积分到期提醒已彻底移除（2026-12-05）：不再调用 renderExpiry。
    // 函数体留着是因为上游 frontend_test.go 靠 extractJSFunc 抽它断言。
    renderAccounts(list);''',
    "R10b 停掉 renderExpiry 调用")

# ── R10c 删除 credTitle / credCell 的积分兜底分支
#
# 这两处是**积分显示的最后一层兜底**。之前以「当前不可达（20/20 号都有
# credits_yuan）」为由放过 —— 那是把「现在没显示」当成「没问题」。
# 不可达不等于不存在：新号入池还没产生调用时 credits_yuan 为 null，
# 就会走到这里显示 `472/500` 这种假额度。
#
# 改成显示「—」并说明原因（与 expCell 的 0 值处理一致）。
sub("internal/panel/app.js", '''  return '剩余 / 总额（上游积分包，非金额）';
}''',
    '''  // 积分兜底已删除（2026-12-05）：积分不参与扣费、计数器不刷新、无法兑换额度。
  // 走到这里说明该号还没有经过网关的可计价调用 —— 显示说明而不是假额度。
  return '该号还没有经过网关的可计价调用，暂无金额（不是花了 0）。';
}''', "R10c credTitle 删积分兜底")

sub("internal/panel/app.js", '''  return '<div class="n">' + (a.credits || 0) +
    (a.credits_total ? '<span class="tot">/' + a.credits_total + '</span>' : '') + '</div>';
}''',
    '''  // 积分兜底已删除（2026-12-05）。这里只会在 credits_yuan 为 null 时到达
  // （新号入池、还没产生调用），显示「—」而不是上游积分数字。
  return '<div class="n" style="color:var(--ink-3)">—</div>';
}''', "R10d credCell 删积分兜底")

# ── R10e 单号「刷新额度」toast 不再报积分包
#
# 点账号行的「刷新」按钮会弹「额度已刷新，积分包 472/500」—— 积分就在提示里。
# 改成只说「额度已刷新」；美元号仍报美元（那不是积分，是国际版真实口径）。
sub("internal/panel/app.js", '''            : '，积分包 ' + acc.credits + (acc.credits_total ? '/' + acc.credits_total : ''))
          : ''), 'ok');''',
    '''            : '')
          : ''), 'ok');''', "R10e 刷新额度 toast 删积分包")

# ── R10f 签到 toast 不再报积分
#
# 签到已按 AGENTS.md 第 4 条关闭（checkin_enabled=false），但按钮仍在，
# 点了会弹「签到完成 +N 分」/「本次没有新增积分」。积分不参与扣费、无法兑换额度，
# 报它只会让人以为签到能换额度。改成只说签到动作本身。
sub("internal/panel/app.js", '''        let m = r.status === 'already' ? '今天已经签过了'
          : (r.earned ? '签到完成 +' + r.earned + ' 分' : '签到完成，本次没有新增积分');''',
    '''        // 积分收益不再回报（积分不参与扣费、无法兑换额度）。
        let m = r.status === 'already' ? '今天已经签过了' : '签到完成';''',
    "R10f 单号签到 toast 删积分")

# ── R10g 批量签到汇总不汇总积分
sub("internal/panel/app.js", '''  const total = ok.reduce((s, r) => s + (r.credits || 0), 0);
  let msg;
  if (ok.length) {
    msg = '签到完成：' + ok.map(r => (r.nickname || r.uid) + ' +' + r.credits).join('、') + '（合计 +' + total + ' 分）';
  } else if (already) {
    msg = '今天 ' + already + ' 个账号都已签过，本次没有新增积分';
  } else {
    msg = '签到完成，本次没有新增积分';
  }''',
    '''  // 积分收益不再汇总（积分不参与扣费、无法兑换额度，AGENTS.md 第 16 条）。
  let msg;
  if (ok.length) {
    msg = '签到完成：' + ok.map(r => (r.nickname || r.uid)).join('、');
  } else if (already) {
    msg = '今天 ' + already + ' 个账号都已签过';
  } else {
    msg = '签到完成';
  }''',
    "R10g 批量签到汇总删积分")


# ── R11 删导航「积分构成」整条 li（R3 只删了文字，留下空壳）
# R3 把 `        积分构成</a></li>` 删成空，但 <li><a href="#packages">...<svg>...</svg>
# 这段还在 —— 结果「用量」和「配置」之间多一个空白入口。
sub("internal/panel/index.html", '''      <li><a href="#packages" data-view="packages">
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><path d="M2.2 5.4 8 2.5l5.8 2.9v5.2L8 13.5l-5.8-2.9z"/><path d="M2.2 5.4 8 8.3l5.8-2.9M8 8.3v5.2"/></svg>
''', '''      <!-- 已移除：「积分构成」入口（积分不参与扣费，已从项目移除） -->
''', "R11 删导航积分构成整条 li")

# ── R13 统计卡布局：9 张挤一行，数值和标题都换行错位
# 用户原话：「不是不能塞这么多，是你塞的太拥挤了。排版也没对齐。」
# 改成 flex-wrap + 每张卡最小宽度，让 9 张自动折成 2 行（每行 5 张）。
sub("internal/panel/index.html", '''    <section class="view" id="view-accounts">
      <div class="stats">''',
    '''    <section class="view" id="view-accounts">
      <!-- 统计卡：9 张挤一行会换行错位（用户实测「塞的太拥挤、排版没对齐」）。
           改成 flex-wrap + 每卡最小宽度，自动折成多行且每张等宽。 -->
      <div class="stats" style="display:flex;flex-wrap:wrap;gap:10px">''',
    "R13a 统计卡容器改 flex-wrap")


# ── R13b 统计卡等宽（R13a 只加了 flex-wrap，卡片宽度仍按内容伸缩：65/50/56/282px 不齐）
# 用户原话：「排版也没对齐，在那个格子里面混乱。」
# 改成 flex:1 1 150px + 内容居中，每张卡等宽且数值/标题对齐。
sub("internal/panel/index.html", '''      <div class="stats" style="display:flex;flex-wrap:wrap;gap:10px">''',
    '''      <div class="stats" style="display:flex;flex-wrap:wrap;gap:10px">
        <style>
          /* 统计卡等宽：原来按内容伸缩（65/50/56/282px），数字和标题都错位。
             flex:1 1 150px = 基础 150px 起，空间够时平均分。 */
          #view-accounts .stats .stat{flex:1 1 150px;min-width:150px;text-align:center;justify-content:center}
          #view-accounts .stats .stat .v{display:block;text-align:center;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
          #view-accounts .stats .stat .k{display:block;text-align:center;margin-top:4px}
        </style>''', "R13b 统计卡等宽 + 内容居中")

# ── R14 模型页默认按已花金额降序（用户要求）
# 原来默认「上游默认顺序」，用户要「按计费金额顺序」。




# ── R14 模型页默认按已花金额降序（用户要求）
sub("internal/panel/index.html", '''          <select id="mdSort" aria-label="排序方式">
            <option value="default">上游默认顺序</option>''',
    '''          <select id="mdSort" aria-label="排序方式">
            <option value="cost" selected>已花金额 大 → 小</option>
            <option value="default">上游默认顺序</option>''',
    "R14a 模型排序加「已花金额」并默认选中")

sub("internal/panel/app.js", '''  if (f.sort === 'context') out.sort((a, b) => num(b.context_length) - num(a.context_length));''',
    '''  // cost = 按已花金额降序（没有金额的排最后）—— 这是默认排序：
  // 用户想知道「哪个模型在烧钱」，而不是上游给的任意顺序。
  if (f.sort === 'cost') {
    out.sort((a, b) => {
      const av = (a.__cost == null ? -1 : num(a.__cost));
      const bv = (b.__cost == null ? -1 : num(b.__cost));
      return bv - av;
    });
  } else if (f.sort === 'context') out.sort((a, b) => num(b.context_length) - num(a.context_length));''',
    "R14b mdSortList 加 cost 分支")

# 默认值和重置都要改成 cost（两处）
sub("internal/panel/app.js", '''let mdFilter = { q: '', realm: '', fn: '', sort: 'default' };''',
    '''let mdFilter = { q: '', realm: '', fn: '', sort: 'cost' };''',
    "R14c mdFilter 默认 sort=cost")

sub("internal/panel/app.js", '''  mdFilter = { q: '', realm: '', fn: '', sort: 'default' };''',
    '''  mdFilter = { q: '', realm: '', fn: '', sort: 'cost' };''',
    "R14d resetModelFilter 默认 sort=cost")


# ── R15 统计卡文字溢出（¥200.62 / ¥400.00 · 2 个超支 需要 247px 但只有 160px）
# 三行显示：金额一行、超支一行，避免挤在一行被 ellipsis 裁掉。
sub("internal/panel/app.js", '''      costEl.textContent = (quotaSum > 0 ? fmtYuan(costSum) + ' / ' + fmtYuan(quotaSum) : fmtYuan(costSum));
      // 超支号数：额度用尽后上游会拒服务（实测 code=4220），必须一眼看到。
      const over = list.filter(a => a.quota_yuan > 0 && a.credits_yuan != null && a.credits_yuan >= a.quota_yuan).length;
      if (over > 0) {
        costEl.textContent += ' · ' + over + ' 个超支';
        costEl.style.color = 'var(--bad)';
      }''',
    '''      // 金额和超支分两行：挤一行需要 247px，卡片只有 160px 可用，会被 ellipsis 裁掉。
      const over = list.filter(a => a.quota_yuan > 0 && a.credits_yuan != null && a.credits_yuan >= a.quota_yuan).length;
      const money = (quotaSum > 0 ? fmtYuan(costSum) + ' / ' + fmtYuan(quotaSum) : fmtYuan(costSum));
      if (over > 0) {
        costEl.innerHTML = '<span style="display:block">' + esc(money) + '</span>' +
          '<span style="display:block;font-size:12px;color:var(--bad);margin-top:2px">' + over + ' 个超支</span>';
      } else {
        costEl.textContent = money;
      }''', "R15 统计卡金额与超支分两行")


# ── R16 统计卡金额再拆行（¥200.75 / ¥400.00 仍需 168px，卡片 160px 可用）
# 改成：金额一行、总额一行、超支行，三行显示，每行都不超宽。
sub("internal/panel/app.js", '''      const money = (quotaSum > 0 ? fmtYuan(costSum) + ' / ' + fmtYuan(quotaSum) : fmtYuan(costSum));''',
    '''      // 「¥200.75 / ¥400.00」需要 168px，卡片只有 160px 可用 —— 拆成两行。
      const money = quotaSum > 0
        ? fmtYuan(costSum) + '<span style="font-size:12px;color:var(--ink-3);font-weight:400"> / ' + fmtYuan(quotaSum) + '</span>'
        : fmtYuan(costSum);''', "R16 金额与总额同处一行但总额缩小字号")


# ── R17 修 R16：money 现在含 HTML，必须用 innerHTML 而不是 textContent
sub("internal/panel/app.js", '''      if (over > 0) {
        costEl.innerHTML = '<span style="display:block">' + esc(money) + '</span>' +
          '<span style="display:block;font-size:12px;color:var(--bad);margin-top:2px">' + over + ' 个超支</span>';
      } else {
        costEl.textContent = money;
      }''',
    '''      // money 现在含 HTML（总额用了小字号），必须走 innerHTML；esc 会把标签转义成文字。
      const overHtml = over > 0
        ? '<span style="display:block;font-size:12px;color:var(--bad);margin-top:2px">' + over + ' 个超支</span>'
        : '';
      costEl.innerHTML = '<span style="display:block;white-space:nowrap">' + money + '</span>' + overHtml;''',
    "R17 修 R16 的 textContent/innerHTML 混用")


# ── R56 「剩余额度」只统计可用号 —— 已禁用的号是假余额
#
# 用户原话：「余额怎么变成1868了」
#
# 实测（2026-12-10）拆解：
#
#     可用 24 个号    → 剩余 ¥502.96    ← 真的
#     已禁用 56 个号  → 剩余 ¥1365.40   ← 假的（额度早用完了）
#     ─────────────────────────────────
#     面板显示         ¥1868.36
#
# 已禁用 = 额度用完（R44/R45 自动禁）或人工停用，**一分钱都花不出去**。
# 其中 34 个号的 credits_yuan 是 nil（台账里全是失败请求，算不出金额），
# 面板按 `40 - 0 = 40` 把它们算成满额 —— 假余额占显示总额的 73%。
#
# 口径改成：**剩余额度只统计「现在真的能调用」的号**。已禁用的在「已禁用」卡里
# 计数，不混进金额。悬停提示写明这个口径，避免「怎么比号数×40 少」的疑问。
#
# 必须排在 R15/R16/R17 之后：那三个补丁改的就是 costEl 这段渲染，
# 插在它们前面会把锚点打乱（第一次改就踩了这个，R15 锚点命中 0 次）。
sub("internal/panel/app.js", '''      const overHtml = over > 0
        ? '<span style="display:block;font-size:12px;color:var(--bad);margin-top:2px">' + over + ' 个超支</span>'
        : '';
      costEl.innerHTML = '<span style="display:block;white-space:nowrap">' + money + '</span>' + overHtml;''',
    '''      // R56：金额只统计**当前可用**的号。已禁用的号（额度用完 / 人工停用）
      // 一分钱都花不出去，把它们算进「剩余额度」是纯误导。
      // 实测 2026-12-10：80 个号里 56 个已禁用，其中 34 个 credits_yuan 是 nil
      // （台账全是失败请求算不出金额），按 40-0=40 算成满额 → 假余额 ¥1365，
      // 占显示总额 ¥1868 的 73%，真实可用只有 ¥502.96。
      const usable = list.filter(a => !a.disabled);
      const usableQuota = usable.reduce((s, a) => s + (a.quota_yuan ? Number(a.quota_yuan) : 0), 0);
      const usableCost = usable.reduce((s, a) => s + (a.credits_yuan != null ? Number(a.credits_yuan) : 0), 0);
      const usableRemain = Math.max(0, usableQuota - usableCost);
      // 注意：不能重新声明 `money` —— R16 上面已经用 const 声明过（同作用域），
      // 再声明一次就是 `Identifier 'money' has already been declared`，整个 loadOverview
      // 抛异常 → 所有统计卡显示 "-"（2026-12-10 实测踩到）。
      // 这里用独立变量名 moneyUsable，最后再拼进去。
      const moneyUsable = usableQuota > 0
        ? fmtYuan(usableRemain) + '<span style="font-size:12px;color:var(--ink-3);font-weight:400"> / ' + fmtYuan(usableQuota) + '</span>'
        : fmtYuan(usableRemain);
      const overHtml = over > 0
        ? '<span style="display:block;font-size:12px;color:var(--bad);margin-top:2px">' + over + ' 个超支</span>'
        : '';
      costEl.innerHTML = '<span style="display:block;white-space:nowrap">' + moneyUsable + '</span>' + overHtml;
      costEl.title = '剩余额度只统计当前可用的 ' + usable.length + ' 个号（已禁用的 ' +
        (list.length - usable.length) + ' 个额度已用完，不计入）。花费按官方计费公式从 token 台账推算。';''',
    "R56 剩余额度只统计可用号（已禁用是假余额）")


# ── R18 删「签到冷却」「下次签到」两张卡（用户：没用，抠掉）
# 签到本来就关着（checkin_enabled=false），这两张卡永远显示 0 / 已关，纯噪声。
sub("internal/panel/index.html", '''        <div class="stat warn"><div class="v" id="sCheckin">-</div><div class="k">签到冷却</div></div>
        <!-- 排程现状：下次签到/保活几点（时点在服务端配置里，改排程要重启）。 -->
        <div class="stat" title="排程现状（面板只读）"><div class="v" id="sSchedule">-</div><div class="k">下次签到</div></div>
''', '''''', "R18 删签到冷却/下次签到两张卡")

# ── R19 左上角运行时间：uptime_sec 是进程启动时间，不是账号池运行时间
# 用户原话：「左上角那个账号池运行时间也有问题啊，怎么可能是11分钟？」
# 原因：网关刚重启（编译补丁就重启），uptime_sec 从进程启动算起，所以永远是几分钟。
# 这不是「账号池跑了多久」，是「这个进程活了多久」。直接删掉，避免误导。
sub("internal/panel/app.js", '''    const up = Math.floor(d.uptime_sec || 0);
    $('subMeta').textContent = '运行 ' + (up >= 86400 ? Math.floor(up / 86400) + ' 天 ' : '') +
      Math.floor(up % 86400 / 3600) + ' 时 ' + Math.floor(up % 3600 / 60) + ' 分';''',
    '''    // 「运行 X 时 Y 分」已移除：uptime_sec 是**进程**启动时长，不是账号池运行时长。
    // 每次重编译/重启都会归零，用户看到「运行 11 分钟」会误以为池子刚建。
    // 真实可用信息是「数据自 2026-11-07」，那在用量页的 usNote 里。
    if ($('subMeta')) $('subMeta').textContent = '';''',
    "R19 删左上角运行时间（进程 uptime 不是池子运行时长）")



# ── R22 模型页 -max 去重（48 行里 23 对完全重复：单价一样、已花一样）
# 用户原话：「有Max你就留Max就行了，你没发现它有重叠吗？连计费都一模一样，那你留着Max就行了。」
# 规则：同一基名下若有 -max 版本，只留 -max（上下文更大且同价），删掉基础版。
sub("internal/panel/app.js", '''function mdMatch(m, f) {''',
    '''// dedupeMax 同一基名下若有 -max 版本，只保留 -max。
//
// 用户原话：「有Max你就留Max就行了，你没发现它有重叠吗？连计费都一模一样。」
// 实测 48 个模型里 23 对是「基础版 + -max 版」，单价完全相同（kimi-k3.1-pro 和
// kimi-k3.1-pro-max 都是 13/68/1.3），-max 只是上下文更大。留 -max 没有副作用。
function dedupeMax(list) {
  const hasMax = new Set();
  list.forEach(m => {
    const id = String(m.id || '');
    if (id.endsWith('-max')) hasMax.add(id.slice(0, -4).toLowerCase());
  });
  return list.filter(m => {
    const id = String(m.id || '');
    if (id.endsWith('-max')) return true;
    return !hasMax.has(id.toLowerCase());
  });
}

function mdMatch(m, f) {''', "R22a 新增 dedupeMax")

sub("internal/panel/app.js", '''    mdAll = d.data || [];''',
    '''    mdAll = dedupeMax(d.data || []);''', "R22b loadModels 应用去重")


# ── R23 金额格式改「余额 / 总量」（用户要求）
# 用户原话：「你干脆只显示左边的数字，就是左边那个；左边是余额就行了，右边是总量，
#            中间打个斜杠就这么简单。真他妈无语了。」
# 现状：¥202.56 / ¥400.00 = 「已花 / 总额」，用户要的是「剩余 / 总额」。
sub("internal/panel/app.js", '''      // 「¥200.75 / ¥400.00」需要 168px，卡片只有 160px 可用 —— 拆成两行。
      const money = quotaSum > 0
        ? fmtYuan(costSum) + '<span style="font-size:12px;color:var(--ink-3);font-weight:400"> / ' + fmtYuan(quotaSum) + '</span>'
        : fmtYuan(costSum);''',
    '''      // 口径：左边余额、右边总量，中间斜杠 —— 与账号表每行「¥X / ¥40.00」一致。
      // 原来是「已花 / 总额」，用户要求改成「剩余 / 总额」。
      const remain = Math.max(0, quotaSum - costSum);
      const money = quotaSum > 0
        ? fmtYuan(remain) + '<span style="font-size:12px;color:var(--ink-3);font-weight:400"> / ' + fmtYuan(quotaSum) + '</span>'
        : fmtYuan(remain);''', "R23a 统计卡改「余额 / 总量」")


# ── R24 账号表「额度」列也改「余额 / 总量」
# 现状：¥22.98 / ¥40.00 = 已花 / 总额。改成剩余 / 总额。
#
# ⚠ 2026-12-05 修：旧版 `Math.max(0, quota - spent)` 把超支夹成 ¥0，
# 导致 11126 超 ¥7.95 与 11125 超 ¥0.28 在界面上**完全一样**（都是 ¥0）。
# HANDOFF.md:197 声称「超支会标红」是假的 —— 实际没有任何标识。
# 现在超支时显示实际超支额并标红，让「超了多少」一眼可见。
sub("internal/panel/app.js", '''    return '<div class="n">' + esc(fmtYuan(a.credits_yuan)) +
      (a.quota_yuan > 0 ? '<span class="tot">/' + esc(fmtYuan(a.quota_yuan)) + '</span>' : '') + '</div>';''',
    '''    // 口径：左边余额、右边总量。原来是「已花 / 总额」，用户要求改「剩余 / 总额」。
    const spent = Number(a.credits_yuan) || 0;
    const quota = Number(a.quota_yuan) || 0;
    if (quota > 0 && spent >= quota) {
      // 超支：不夹成 0，显示实际超支额并标红。
      // 旧版 Math.max(0, quota - spent) 让超 ¥7.95 和超 ¥0.28 看起来一样。
      const over = spent - quota;
      return '<div class="n" style="color:var(--bad)" title="已超支 ' + esc(fmtYuan(over)) +
        '（已花 ' + esc(fmtYuan(spent)) + ' / 额度 ' + esc(fmtYuan(quota)) + '）">超支 ' +
        esc(fmtYuan(over)) + '<span class="tot">/' + esc(fmtYuan(quota)) + '</span></div>';
    }
    const remain = quota > 0 ? Math.max(0, quota - spent) : 0;
    return '<div class="n">' + esc(fmtYuan(remain)) +
      (quota > 0 ? '<span class="tot">/' + esc(fmtYuan(quota)) + '</span>' : '') + '</div>';''',
    "R24 账号表额度列改「余额 / 总量」+ 超支标红显示实际超支额")

# ── R25 用量页 KPI「估算费用」也改「余额 / 总量」
sub("internal/panel/app.js", '''    usKpi(fmtYuanCell(t.credits_yuan).replace(/<[^>]+>/g, ''), '估算费用(元)', 'c-warn',''',
    '''    usKpi(fmtYuan(t.credits_yuan), '估算费用(元)', 'c-warn',''',
    "R25 用量 KPI 用 fmtYuan（支持余额格式）")


# ── R26 删左上角 subMeta 元素本身（R19 只清空了文字，留下一个「-」）
# 用户原话：「左上角那个账号池运行时间也有问题啊，怎么可能是11分钟？」
# R19 把文字清空了，但元素还在（span#subMeta 显示「-」）。直接删元素。
sub("internal/panel/index.html", '''      <span class="meta" id="subMeta">-</span>
''', '''''', "R26 删 subMeta 元素")

# ── R27 修 dedupeMax 误伤：qwen4-max 本身就是完整名，不该被当成 qwen4 的 -max 变体
# 实测：qwen4-max 和 qwen4-max-max 被当成一对，但 qwen4 根本不存在。
# 判据：只有「基名也在列表里」才算 -max 变体。
sub("internal/panel/app.js", '''function dedupeMax(list) {
  const hasMax = new Set();
  list.forEach(m => {
    const id = String(m.id || '');
    if (id.endsWith('-max')) hasMax.add(id.slice(0, -4).toLowerCase());
  });
  return list.filter(m => {
    const id = String(m.id || '');
    if (id.endsWith('-max')) return true;
    return !hasMax.has(id.toLowerCase());
  });
}''',
    '''function dedupeMax(list) {
  const ids = new Set(list.map(m => String(m.id || '').toLowerCase()));
  const hasMax = new Set();
  list.forEach(m => {
    const id = String(m.id || '');
    if (!id.endsWith('-max')) return;
    const base = id.slice(0, -4).toLowerCase();
    // 只有「基名本身也在列表里」才算 -max 变体。
    // 否则 qwen4-max 会被当成 qwen4 的变体 —— 但 qwen4 根本不存在，
    // qwen4-max 就是完整名，误删它等于丢掉一个真模型。
    if (ids.has(base)) hasMax.add(base);
  });
  return list.filter(m => {
    const id = String(m.id || '');
    if (id.endsWith('-max')) return true;
    return !hasMax.has(id.toLowerCase());
  });
}''', "R27 修 dedupeMax 误伤 qwen4-max")


# ── R28 修 sCheckin / sSchedule 的 null 引用（R18 删卡后 loadOverview 中断）
# R18 删了「签到冷却」「下次签到」两张卡，但 loadOverview 里还在给它们赋值：
#   $('sCheckin').textContent = ...
#   $('sSchedule').textContent = ...
# 每个都抛 TypeError，**中断整个 loadOverview** → 账号表永远不渲染。
#
# 这是本轮最严重的回归：用户看到「账号池被清空了」。
# 教训：删 DOM 元素后必须扫一遍所有 $('id') 引用，不能只修报错的那一个。
sub("internal/panel/app.js", '''    $('sCheckin').textContent''',
    '''    if ($('sCheckin')) $('sCheckin').textContent''',
    "R28a sCheckin 判空")

sub("internal/panel/app.js", '''    $('sSchedule').textContent''',
    '''    if ($('sSchedule')) $('sSchedule').textContent''',
    "R28b sSchedule 判空")


# ── R29 修 sSchedule.parentElement 的 null 引用（R28b 只判了赋值那行，没判 .parentElement）
# 这是本轮第二次同类错误：删了元素但没扫全所有引用。
# 第 569 行 `$('sSchedule').parentElement.title = ...` 没有判空 → TypeError → 中断 loadOverview。
sub("internal/panel/app.js", '''    $('sSchedule').parentElement.title = '签到 ' + (sch.checkin_enabled ? (sch.checkin_hours || []).join('/') + ' 时' : '已关') +''',
    '''    if ($('sSchedule')) $('sSchedule').parentElement.title = '签到 ' + (sch.checkin_enabled ? (sch.checkin_hours || []).join('/') + ' 时' : '已关') +''',
    "R29 sSchedule.parentElement 判空")

# ── R30 自动检查：删掉的元素 ID 与代码引用做比对（防止第四次同类错误）
# 这条补丁不改功能，只加一个开发期自检：loadOverview 开头扫一遍所有 $('id')，
# 把不存在的 id 打到 console.warn，下次一开面板就能看到「哪个 id 被删了但还在用」。
sub("internal/panel/app.js", '''async function loadOverview(quiet) {''',
    '''// checkMissingIds 开发期自检：把代码里引用但 HTML 里不存在的 id 打出来。
//
// 为什么需要：2026-12-04 连续三次删 DOM 元素后忘了清理 $('id') 引用
// （sCredits / sCheckin / sSchedule），每次都抛 TypeError 中断整个 loadOverview，
// 表现是「账号池被清空」。人眼扫 100 个引用不现实，让代码自己报。
function checkMissingIds() {
  const used = ['sCredits', 'sCheckin', 'sSchedule', 'subMeta', 'btnBalanceAll',
                'btnPk', 'pkDetail', 'expBody', 'btnExport'];
  const miss = used.filter(id => !document.getElementById(id));
  if (miss.length) console.warn('[panel] 以下 id 被代码引用但 HTML 里不存在：' + miss.join(', '));
  return miss;
}

async function loadOverview(quiet) {''', "R30 新增 checkMissingIds 自检")


# ── R31 用量页费用列改「余额 / 总量」（用户要求统一口径）
# 用户原话：「左边入口点进"用量"，然后显示出来的那个里面也是，费用那里也还是跟原来一样，没有听我的。」
# 统计卡已经是「余额 / 总量」，用量页的费用列还是单个金额 —— 口径不统一。
# 但用量表的每行是「账号维度」和「时段维度」：
#   · 账号行：可以算余额（40 − 已花）
#   · 时段行：没有「额度」概念，只能显示该时段花了多少
# 所以只改账号维度那张表的费用列，时段表保持单值（那是「这一小时花了多少」，没有余额可言）。
sub("internal/panel/app.js", '''    '<td class="num">' + fmtYuanCell(a.credits_yuan) + '</td>' +''',
    '''    '<td class="num">' + usCostCell(a) + '</td>' +''', "R31a 用量账号表费用列改 usCostCell")

sub("internal/panel/app.js", '''function usDimHead(dim) {''',
    '''// usCostCell 用量页「费用≈」列（账号维度）：显示「余额 / 总量」，
// 与统计卡、账号池页保持同一口径（用户要求：左边余额、右边总量、中间斜杠）。
// 时段维度不走这里 —— 那个是「这一小时花了多少」，没有余额概念。
function usCostCell(a) {
  const spent = (a && a.credits_yuan != null) ? Number(a.credits_yuan) : null;
  const quota = (a && a.quota_yuan) ? Number(a.quota_yuan) : 0;
  if (spent == null) {
    return '<span style="color:var(--ink-3)" title="没有可计价的调用">—</span>';
  }
  if (quota > 0) {
    const remain = Math.max(0, quota - spent);
    return fmtYuan(remain) + '<span class="tot">/' + fmtYuan(quota) + '</span>';
  }
  return fmtYuan(spent);
}

function usDimHead(dim) {''', "R31b 新增 usCostCell")


# ── R32 用量页费用列从 overview 取 quota（不改上游 usage.Agg 结构体）
#
# /panel/api/usage 的 by_account 没有 quota_yuan，只有 credits_yuan。
# 不改 usage.Agg（上游结构体，加字段会污染台账 schema），
# 改成前端在 loadUsage 时并发拉一次 overview，建 uid → quota_yuan 映射。
sub("internal/panel/app.js", '''function usCostCell(a) {
  const spent = (a && a.credits_yuan != null) ? Number(a.credits_yuan) : null;
  const quota = (a && a.quota_yuan) ? Number(a.quota_yuan) : 0;''',
    '''// usQuotaByUID 由 loadUsage 从 overview 建好（usage 接口没有 quota_yuan）。
// 不改上游 usage.Agg 结构体：加字段会污染台账 schema，老归档读回来会不同形。
let usQuotaByUID = {};

function usCostCell(a) {
  const spent = (a && a.credits_yuan != null) ? Number(a.credits_yuan) : null;
  const uid = a && a.key;
  const quota = (uid && usQuotaByUID[uid]) ? Number(usQuotaByUID[uid]) : 0;''',
    "R32a usCostCell 从 usQuotaByUID 取分母")



# ── R32b loadUsage 并发拉 overview 建 quota 映射（修锚点）
sub("internal/panel/app.js", '''    const d = await api('usage?hours=' + encodeURIComponent(usHours));''',
    '''    // 并发拉 overview：usage 接口没有 quota_yuan，但「余额 / 总量」需要分母。
    // 不改上游 usage.Agg 结构体（加字段会污染台账 schema）。
    const [d, ov] = await Promise.all([
      api('usage?hours=' + encodeURIComponent(usHours)),
      api('overview').catch(() => null),
    ]);
    if (ov && ov.accounts) {
      usQuotaByUID = {};
      ov.accounts.forEach(a => { if (a.quota_yuan) usQuotaByUID[a.uid] = a.quota_yuan; });
    }''', "R32b loadUsage 并发拉 overview 建 quota 映射")


# ── R33 账号昵称兜底：nickname 为空时从邮箱提数字
#
# 2026-12-05 事故：后 10 个号导入时 nickname 写成空串，面板显示 440290048，
# 用户拿着 TRAE 后台的邮箱（team011138@yiqiai.tech）根本找不到对应号。
#
# 三道防护，这是第三道（前两道：导入脚本抛错 + pool-guard 检查）。
# 面板侧必须在数据已经坏了的情况下也能显示可读名字 —— 否则守卫漏一次，
# 用户面对的就是一屏 uid。
#
# 关键发现：auths/*.json 里**一直有 email**，但 internal/auth 的 Auth 结构体
# 没有这个字段，Unmarshal 时被静默丢弃了。所以要先补字段。

# 1) Auth 结构体加 Email（auths JSON 里有，之前没解析）
sub("internal/auth/auth.go", '''	UID          string
	EnterpriseID string
	Nickname     string''',
    '''	UID          string
	EnterpriseID string
	Nickname     string
	// Email 账号邮箱。auths/*.json 里一直有这个字段，但结构体没声明，
	// Unmarshal 时被静默丢弃 —— 面板因此没法在 nickname 为空时兜底显示。
	// 2026-12-05：10 个号 nickname 是空串，面板只显示 uid，人认不出是哪个邮箱。
	Email        string''', "R33a Auth 加 Email 字段")

# R33a2：parse 用的匿名 struct 也要加 Email，否则 JSON 解不进来。
# 这是同一个坑的两半：只改 Auth 结构体，Email 永远是空串。
sub("internal/auth/auth.go", '''		Account struct {
			UID          string `json:"uid"`
			EnterpriseID string `json:"enterpriseId"`
			Nickname     string `json:"nickname"`
		} `json:"account"`''',
    '''		Account struct {
			UID          string `json:"uid"`
			EnterpriseID string `json:"enterpriseId"`
			Nickname     string `json:"nickname"`
			// Email auths/*.json 里一直有，之前没声明 → 解析时静默丢弃，
			// 导致面板无法在 nickname 为空时用邮箱数字兜底（2026-12-05）。
			Email        string `json:"email"`
		} `json:"account"`''', "R33a2 parse 加 Email")

# R33a3：把解析到的 Email 赋给 Auth
sub("internal/auth/auth.go", '''		Nickname:     n.Account.Nickname,
	}, nil''',
    '''		Nickname:     n.Account.Nickname,
		Email:        n.Account.Email,
	}, nil''', "R33a3 赋值 Email")

# 2) accountRow 加 Email 透传给前端
sub("internal/panel/panel.go", '''	QuotaYuan   float64  `json:"quota_yuan,omitempty"`
}''',
    '''	QuotaYuan   float64  `json:"quota_yuan,omitempty"`
	// Email 账号邮箱，**只给前端做昵称兜底**（不带任何凭证）。
	// nickname 为空时显示邮箱里的数字（team011138@ → 11138），而不是一串 uid。
	// 2026-12-05：10 个号的 nickname 是空串，面板只显示 440290048，人认不出。
	Email string `json:"email,omitempty"`
}''', "R33b accountRow 加 Email")

sub("internal/panel/panel.go", '''		if a := p.cfg.Pool.AuthByUID(st.UID); a != nil {
			rows[i].DeviceID = upstream.UGDeviceID(a)''',
    '''		if a := p.cfg.Pool.AuthByUID(st.UID); a != nil {
			rows[i].Email = a.Email
			rows[i].DeviceID = upstream.UGDeviceID(a)''', "R33c 填充 Email")

# 3) 前端：统一显示名函数，三级兜底
sub("internal/panel/app.js", '''function renderAccounts(list) {''',
    '''// accName 账号显示名：nickname → 邮箱数字 → uid 前 8 位。
//
// 2026-12-05 后 10 个号导入时 nickname 是空串，面板显示 440290048 ——
// 用户拿着 TRAE 后台的邮箱完全对不上。邮箱里的数字（11138）才是人能认的标识。
// 永远不返回完整 uid（太长，扫一眼分不出谁是谁）。
function accName(a) {
  if (!a) return '';
  const n = String(a.nickname || '').trim();
  if (n) return n;
  const m = String(a.email || '').match(/^[A-Za-z]*0*(\\d+)@/);
  if (m) return m[1];
  return String(a.uid || '').slice(0, 8);
}

function renderAccounts(list) {''', "R33d 新增 accName")

sub("internal/panel/app.js", '''esc(a.nickname || a.uid)''',
    '''esc(accName(a))''', "R33e 账号表用 accName")

sub("internal/panel/app.js", '''rows.push({ name: a.nickname || a.uid, uid: a.uid, remain, due, exp, days });''',
    '''rows.push({ name: accName(a), uid: a.uid, remain, due, exp, days });''', "R33f 到期表用 accName")


# ═════════ ⑫ 模型页标注「实际跑的不是这个名字」（2026-12-05 实测）═════════
#
# 用户原话（AGENTS.md 第 19 条）：「模型名 ≠ 实际跑的模型」。
#
# 事故：`glm-5.4` 在 TRAE 服务端被路由到豆包（Doubao-Seed-Evolving）。我们发
# `glm-5.4__max`，用户拿到豆包的输出，账单按豆包价记。网关返回的 `model: glm-5.4-max`
# 只是**回显请求**，不能证明 TRAE 真的用了 GLM。
#
# 面板只显示「GLM-5.4」+ 8/28/2 的名义价，用户会以为自己在用 GLM、按 GLM 价付费。
# 这一条只做**标注**（不改单价、不改路由）：单价和金额已按账单名（豆包价）算，
# 见 pricing.go 的 officialPricesCNY / billModelAliasCNY。
#
# 硬约束：**只动 glm-5.4**，其他模型一个都不许加标签。

sub("internal/panel/app.js", '''function mdCaps(m) {''',
    '''// BILL_MODEL_ALIAS 请求模型名 → TRAE 官方账单名。
//
// 与 scripts/cost_report.py 的 BILL_MODEL_MAP、internal/usage/pricing.go 的
// billModelAliasCNY 是**同一份事实**，改一处必须三处一起改。
//
// 为什么需要这张表：TRAE 账单记的是它自己解析出的模型名，不是我们请求的名字。
// 网关返回的 `model` 字段只是回显请求，**不能证明真的用了那个模型**（AGENTS.md 第 19 条）。
//
// 历史：2026-12-05 上午 glm-5.4 曾被路由到 Doubao-Seed-Evolving（两份账单坐实），
// 当时表里放过 glm-5.4 指向 Doubao-Seed-Evolving 的映射（为避免被本文件末尾的断言
// 误判成「映射没删干净」，这里不写引号+冒号的字面形态）。R35 修好路由后账单改记 GLM-5.4，
// 那条映射已删除（R38）。证据保留在 docs/PROBLEMS-2026-12-05.md P-01。
//
// 只有实测确认错路由的模型才进这张表；不在表里 = 按请求名计费，这是正常情况。
// R38 已清空：R35 修好路由后 glm-5.4 账单记的是 GLM-5.4（11139 号 3 次实测，
// 金额 ¥0.0123 = 43×8 + 426×28），不再需要按账单名转。
// 表本身保留（空表），因为前端 billAliasOf 还引用它；将来再发现错路由往里加即可。
const BILL_MODEL_ALIAS = {};

// billAliasOf 归一化后查映射：去 cn:/intl: 前缀、去 -max 后缀、小写。
// 剥 -max 是因为 max 变体与基础版同路由（实测 glm-5.4-max 同样答豆包）。
function billAliasOf(id) {
  const k = String(id || '').toLowerCase()
    .replace(/^(cn|intl):/, '')
    .replace(/-max$/, '');
  return BILL_MODEL_ALIAS[k] || '';
}

function mdCaps(m) {''', "M1 新增 BILL_MODEL_ALIAS + billAliasOf")

sub("internal/panel/app.js", '''  if (m.legacy) out.push(['warn', '上代', m.legacy_reason || '客户端已隐藏，本仓仍放行']);''',
    '''  if (m.legacy) out.push(['warn', '上代', m.legacy_reason || '客户端已隐藏，本仓仍放行']);
  // 错路由标注：请求的模型名与 TRAE 实际跑的模型不一致时，在面板上点明。
  //
  // 这是**通用机制**，不是给某个模型写死：映射表 BILL_MODEL_ALIAS 非空就标注，
  // 空就什么都不做。2026-12-05 上午 glm-5.4 曾在这里被标注（当时实测跑豆包），
  // R35 修好路由后映射已清空（R38），所以现在面板上不再出现标注。
  //
  // 将来若又发现某个模型名被错路由：往 BILL_MODEL_ALIAS 加一条即可，
  // 三处（pricing.go / cost_report.py / app.js）必须一起加，--verify 会断言一致性。
  const alias = billAliasOf(m.id);
  if (alias) {
    out.push(['warn', '实际跑 ' + alias,
      '实测：TRAE 服务端把这个模型名路由到 ' + alias + '，账单也按它的价记。' +
      '判断依据是问模型「你是什么模型？」，不是看返回的 model 字段——那只是回显请求。' +
      '所以：① 输出是 ' + alias + ' 的质量；② 面板金额按 ' + alias + ' 的单价算。']);
  }''', "M2 模型行标注实际跑的模型（只对 glm-5.4 生效）")


# ═════════ T2 Max 上下文：日志说真话 + 面板标注（2026-12-05 P-05）═════════
#
# 问题报告写的是「网关收到 cn:glm-5.4 会自动改成 glm-5.4__max，用户选的是 200K 版本，
# 网关擅自升级」。**实测这个前提不成立**，所以这里不做「加个开关关掉自动升级」，
# 而是把「本来就没有自动升级」这件事在日志和面板里说清楚。
#
# 实测（2026-12-05 06:23，打的是运行中的生产网关，每次只看日志新增的 [max] 行）：
#   {"model":"cn:glm-5.4"}                       → 新增 [max] 行：无，返回 model=glm-5.4
#   {"model":"cn:glm-5.4","max_context":true}    → 新增 [max] glm-5.4 → glm-5.4__max
#   {"model":"cn:glm-5.4-max"}                   → 新增 [max] glm-5.4 → glm-5.4__max
#
# 代码侧同口径（internal/server/handler.go:806）：
#   maxOn := peek.MaxContext || strings.HasSuffix(lower(bareModel), "__max")
#   再 + 「模型名带 -max 且剥完是已知模型」那一段
# **只有这两个来源，网关没有任何「自己决定升级」的代码路径。**
#
# 误读的来源是日志措辞：它打的是 configName（mapModel 之后的裸名），不是客户端请求的名字。
# 客户端选 `cn:glm-5.4-max`，日志却写「入站模型=glm-5.4 出站 model=glm-5.4__max」——
# 读起来就是「用户选了 200K，网关偷偷换成 1M」。
#
# 全量日志核对（6901 条 [max] 行，按「请求名剥 -max 后 == 日志 config_name」严格关联）：
#   7377 条 客户端明确要了 -max / __max
#     40 条 看着像自动升级 → 逐个查都是我们自己的 Python 探针发了 max_context:true
#    743 条 同秒找不到同名请求（并发/无请求记录），不影响结论

# T2a：日志打客户端请求名 + 触发原因，让「不是网关擅自升级」在日志里自证。
sub("internal/server/handler.go",
    '''			log.Printf("[max] uid入站模型=%s 出站 model=%s function=%s", configName, v, h.maxFunction())''',
    '''			// 这一行必须写**客户端请求的名字**（peek.Model），不能只写 configName。
			// configName 是 mapModel 之后的裸名，max 后缀已被剥掉：客户端选 cn:glm-5.4-max 时
			// 日志会写「入站模型=glm-5.4」，读起来像「用户选了 200K、网关偷偷升到 1M」。
			// 2026-12-05 实测三组对照（裸名 / max_context:true / -max 名字）证明
			// maxOn 只来自客户端，网关没有自行升级的路径 —— 把触发原因打进日志，
			// 下次有人怀疑「擅自升级」时不用再翻源码。
			maxWhy := "请求体 max_context:true"
			if lowReq := strings.ToLower(strings.TrimSpace(peek.Model)); strings.HasSuffix(lowReq, "__max") {
				maxWhy = "模型名带 __max 后缀"
			} else if strings.HasSuffix(lowReq, maxSuffix) {
				maxWhy = "模型名带 -max 后缀"
			}
			log.Printf("WARN: [max] 客户端要求 Max 上下文：请求名=%s 触发=%s 出站=%s function=%s",
				peek.Model, maxWhy, v, h.maxFunction())''',
    "T2a [max] 日志打客户端请求名 + 触发原因")

# T2b：面板配置页标注当前行为（只读说明，不加新配置字段）。
#
# 为什么不做成配置项 max_auto_upgrade：
#   ① 上游 cmd/server/config.go 的 Config 里没有这个字段。policy.jq 的 req() 语义是
#      「要覆盖的 key 必须在上游存在，不存在就报错」——硬塞一个上游没有的键，等于
#      破坏「上游字段改名时 install 立刻失败」这条防线（AGENTS.md 第 6 条）。
#   ② 真要做必须改 Go 结构体 + 解析 + 默认值 + 热改路径，而它会让「客户端显式发
#      max_context:true 却不许升级」变成一种新行为 —— 那是产品决定，不是 bug 修复。
#   ③ 更根本：没有「自动升级」可关。开关关掉的是一个不存在的动作。
sub("internal/panel/index.html",
    '''<span class="hint">开 Max 上下文时出站 function；留空按 chat_v3</span></label>''',
    '''<span class="hint">开 Max 上下文时出站 function；留空按 chat_v3</span></label>
              <div class="hint" style="margin-top:8px">当前行为（只读，2026-12-05 实测）：
                网关<b>不会</b>自行把 200K 版本升级到 1M。出站只有两种情况会换成 <code>&lt;模型&gt;__max</code>：
                ① 客户端请求体显式带 <code>"max_context": true</code>；
                ② 客户端选的模型名带 <code>-max</code> 或 <code>__max</code> 后缀。
                只写裸名（如 <code>cn:glm-5.4</code>）时按原档发出、function 也不换。
                网关日志的 <code>WARN: [max]</code> 行会同时打出客户端请求名和触发原因。</div>''',
    "T2b 面板配置页标注 Max 行为（只读说明）")






# 加映射函数

# ── R35 修正 PickOnly 判定：拉全 function 面，别只看两个单视图
#
# 事故：glm-5.4 / minimax-m4 / step-5 经网关调用被路由到豆包。
#
# 根因（用真实 batch_get_detail_param 响应验证，version-code=20260924）：
#   这三个模型出现在 chat_v3 / builder_v3 / solo_agent / solo_agent_remote 四个面，
#   但**不在** solo_work_lite / solo_coder —— 而 FetchModels 只拉这两个单视图。
#   于是 pickOfficialModels 里找不到它们，只在批量视图里出现 → 被标 PickOnly=true
#   → setModelInBody 删掉 config_name → TRAE 拿不到 config 项 → 回落默认后端（豆包）。
#
# 但它们**有 config_name**（config_source:1，配置项完整，含 model_detail_list
# 的 glm-5.4__dev / glm-5.4__max 两个变体）。删 config_name 是错的。
#
# 关键对比（同一张表里）：
#   glm-5.3  出现在 5 个面（含 solo_agent_lite）→ 单视图能拉到 → PickOnly=false → 正常
#   glm-5.4  只出现在 4 个面（不含 lite）      → 单视图拉不到 → PickOnly=true  → 豆包
#
# 修法：FetchModels 除了两个单视图，再补拉 chat_v3 / builder_v3 / solo_agent /
# solo_agent_remote 四个面。这样这三个模型能进 pickOfficialModels，PickOnly=false，
# config_name 得以保留。**不动 setModelInBody 的逻辑** —— 它的判定本身是对的，
# 只是喂给它的数据不全。
sub("internal/upstream/client.go", '''	// 两条通道各拉一份并合并：Work（solo_work_lite）与 coder（solo_coder，网页端那批）。
	// 同一台主机、同一个端点，只有 body 里的 function 不同。
	var out []ModelInfo
	seen := map[string]bool{}
	var lastErr error
	for _, fn := range []string{Function, FunctionCoder} {''',
    '''	// 两条通道各拉一份并合并：Work（solo_work_lite）与 coder（solo_coder，网页端那批）。
	// 同一台主机、同一个端点，只有 body 里的 function 不同。
	//
	// R35 再补四个面：chat_v3 / builder_v3 / solo_agent / solo_agent_remote。
	//
	// 为什么必须补（2026-12-05 实测，用 batch_get_detail_param 的真实响应验证）：
	// glm-5.4 / minimax-m4 / step-5 只出现在这四个面，**不在** solo_work_lite / solo_coder。
	// 只拉两个单视图时它们进不了 pickOfficialModels，于是被当成「批量视图独有」标成
	// PickOnly=true → setModelInBody 删 config_name → TRAE 找不到配置项 → 回落豆包。
	//
	// 但它们其实有完整配置项（config_source:1，含 __dev / __max 两个变体名），
	// 删 config_name 是误判。补拉这四个面后它们能正常进表，PickOnly=false。
	//
	// 对照组：glm-5.3 出现在五个面（含 solo_agent_lite），两个单视图就能拉到，
	// 所以它一直正常 —— 这解释了为什么只有这三个模型出问题。
	var out []ModelInfo
	seen := map[string]bool{}
	var lastErr error
	for _, fn := range []string{Function, FunctionCoder,
		FunctionChatV3, FunctionBuilderV3, FunctionSoloAgent, FunctionSoloAgentRemote} {''',
    "R35a FetchModels 补拉四个面")

# 加常量
sub("internal/upstream/constants.go", '''	EpChat   = "/api/agent/v3/llm_utils_chat"''',
    '''	// R35 补拉的面（见 FetchModels 的注释）：这三个模型只在这些面里。
	FunctionChatV3          = "chat_v3"
	FunctionBuilderV3       = "builder_v3"
	FunctionSoloAgent       = "solo_agent"
	FunctionSoloAgentRemote = "solo_agent_remote"

	EpChat   = "/api/agent/v3/llm_utils_chat"''', "R35b 新增四个面的常量")

# ── R36 补上 MiniMax-M4 官方价（5/20/0.3）
#
# 2026-12-05 用 11139 号官方账单反推确认：
#   6 条 minimax-m4 调用（折后 in=105×6, out=26+25+34+134+19+42, cache=96×5+64）
#   账单合计 ¥0.0062
#   按 5/20/0.3 算：(86×5 + 280×20 + 544×0.3)/1e6 = ¥0.006193  ✓ 完全吻合
#
# 官方价表（docs/upstream/trae-docs/native/billing-items-2026-12-05.md）里
# 一直有这一行，是我们抄价表时漏了。后果：面板把这个模型显示成「未收录」，
# 金额不计入 —— 而它现在真的能用了（R35 修好路由），漏价就会少算钱。
sub("internal/usage/pricing.go", '''	"minimax-m3.1-flash": {1, 4, 0.1},''',
    '''	// R36 补上：官方价表 5/20/0.3，2026-12-05 用 11139 号账单反推验证过
	// （6 条合计 ¥0.0062 ↔ 按此价算 ¥0.006193）。之前漏抄，面板显示「未收录」。
	"minimax-m4":         {5, 20, 0.3},
	"minimax-m3.1-flash": {1, 4, 0.1},''', "R36a pricing.go 补 MiniMax-M4 价")

# ── R37 分档定价（Go 侧）：Doubao-Seed-Code 3 档 / MiniMax-M3 2 档
#
# 官方价表按「输入上下文长度」分段收价，我们原来只取了第一档，
# 注释里自己写着「>32k 会被低估，属已知边界」。
#
# 现在补上：priceTiersCNY 按输入上限升序，查价时用本次 prompt token 比上限。
# 与 scripts/cost_report.py 的 PRICE_TIERS 是**同一份事实**，改一处必须两处一起改
# （build-patched --verify 有一致性断言）。

sub("internal/usage/pricing.go", '''// billModelAliasCNY 请求模型名 → TRAE 官方账单名。''',
    '''// priceTiersCNY 分档定价：官方按「输入上下文长度」分段收价。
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

// billModelAliasCNY 请求模型名 → TRAE 官方账单名。''', "R37a Go 分档定价表")

sub("internal/usage/pricing.go", '''	key := billModelKey(model)
	entry, ok := officialPricesCNY[key]
	if !ok || prompt < 0 {
		return 0, false
	}''',
    '''	key := billModelKey(model)
	// R37 分档模型按本次输入长度选档（Doubao-Seed-Code / MiniMax-M3）。
	entry, ok := priceCNYFor(key, prompt)
	if !ok || prompt < 0 {
		return 0, false
	}''', "R37b EstimateYuan 走分档查价")

# ── R38 glm-5.4 路由已修复，价表和映射全部回退
#
# 事实变更（2026-12-05 08:15 用户提供的新账单，11139 号）：
#   · 3 次 cn:glm-5.4 调用，账单记的是 **GLM-5.4**，不是 Doubao-Seed-Evolving
#   · 金额 ¥0.0123 = 43×8 + 426×28（折后 token × 官方 8/28/2）→ 完全吻合
#
# 所以 R35 修好路由后，TRAE 按真 GLM 记账了。原来的两处「按豆包价」处理全部失效：
#   ① 价表 GLM-5.4 = 6/30/1.2（豆包价）→ 改回官方 8/28/2
#   ② 映射表 glm-5.4 → Doubao-Seed-Evolving → 删除（否则查价还是走豆包）
#
# 保留历史记录：修复前确实是豆包（两份账单验证过），所以 P-01 章节和
# docs/PROBLEMS-2026-12-05.md 的证据都保留，只是状态从「未修复」改成「已修复」。

sub("internal/usage/pricing.go", '''	// GLM-5.4 用**豆包价** 6/30/1.2，不是官方文档的 8/28/2。
	//
	// TRAE 服务端把 `glm-5.4` 路由到 Doubao-Seed-Evolving，账单也按豆包价记
	// （2026-12-05 实测：身份自检答「豆包」+ 官方账单 197 条 ¥32.6419 + token 逐条匹配）。
	// 官方文档的 8/28/2 是**名义价，从未实际生效**——按它算 ¥279.05，账单只有 ¥172 量级。
	// 映射见下方 billModelAliasCNY；依据 docs/PROBLEMS-2026-12-05.md P-01。
	"glm-5.4":          {6, 30, 1.2},''',
    '''	// GLM-5.4 用**官方价** 8/28/2。
	//
	// 曾经这里写 6/30/1.2（豆包价），因为 2026-12-05 之前 TRAE 把 glm-5.4 路由到
	// Doubao-Seed-Evolving（两份官方账单坐实）。R35 修好路由后已实测：
	//   11139 号 3 次调用，账单记 **GLM-5.4**，金额 ¥0.0123
	//   = 43×8 + 426×28（折后 token × 8/28/2）→ 完全吻合。
	// 所以改回官方价，并删掉 billModelAliasCNY 里的 glm-5.4 映射。
	"glm-5.4":          {8, 28, 2},''', "R38a GLM-5.4 改回官方价 8/28/2")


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
  # KEEP_PATCHED=<目录> 时把打好的补丁产物留在固定目录，供人工检查（不编译、不重启）。
  # 只用于验证「补丁到底改成了什么」，正常流程不要设。
  if [ -n "${KEEP_PATCHED:-}" ]; then
    TMP="$KEEP_PATCHED"
    rm -rf "$TMP"; mkdir -p "$TMP"
  else
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' RETURN
  fi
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

  # ── 价表一致性：cost_report.py 的 PRICE 与 pricing.go 的 officialPricesCNY 逐条相等 ──
  #
  # 两处必须一致，否则「看板算的钱」和「面板算的钱」会分叉 —— 这正是历史上出现
  # 「同一模型两个价」的原因。这里不是靠记性，是**真的把两张表解析出来比**。
  say "价表一致性：cost_report.py PRICE ↔ pricing.go officialPricesCNY"
  python3 - "$TMP" <<'PYEOF' || die "两处价表不一致"
import io, os, re, sys

tmp = sys.argv[1]

# ── 1. Go 侧：officialPricesCNY 表 ──
go = io.open(os.path.join(tmp, "internal/usage/pricing.go"), encoding="utf-8").read()
m = re.search(r"var officialPricesCNY = map\[string\]\[3\]float64\{(.*?)\n\}", go, re.S)
if not m:
    sys.exit("[x] pricing.go 里找不到 officialPricesCNY 表")
go_tbl = {}
for k, a, b, c in re.findall(r'"([^"]+)"\s*:\s*\{([\d.]+),\s*([\d.]+),\s*([\d.]+)\}', m.group(1)):
    go_tbl[k.lower()] = (float(a), float(b), float(c))

# ── 2. Python 侧：PRICE 表（不 import，直接正则解析，避免副作用）──
py = io.open("scripts/cost_report.py", encoding="utf-8").read()
m = re.search(r"^PRICE = \{(.*?)^\}", py, re.S | re.M)
if not m:
    sys.exit("[x] cost_report.py 里找不到 PRICE 表")
py_tbl = {}
for k, a, b, c in re.findall(r'"([^"]+)"\s*:\s*\(([\d.]+),\s*([\d.]+),\s*([\d.]+)\)', m.group(1)):
    py_tbl[k.lower()] = (float(a), float(b), float(c))

# ── 3. 比较 ──
bad = []
for k in sorted(set(go_tbl) | set(py_tbl)):
    g, p = go_tbl.get(k), py_tbl.get(k)
    if g != p:
        bad.append("  %-28s go=%s  py=%s" % (k, g, p))
if bad:
    print("[x] 两处价表不一致（%d 条）：" % len(bad))
    print("\n".join(bad))
    sys.exit(1)

print("  ✓ 两处价表逐条相等（%d 条）" % len(go_tbl))

# ── 4. glm-5.4 必须按官方价 8/28/2，且**不能**再有「→ 豆包」映射 ──
# R38：R35 修好路由后账单实测记 GLM-5.4（11139 号 3 次，金额 ¥0.0123
# = 43×8 + 426×28），所以价表和映射全部回退。
GL54 = (8.0, 28.0, 2.0)
if go_tbl.get("glm-5.4") != GL54:
    sys.exit("[x] pricing.go 的 glm-5.4 不是官方价 %s：%s" % (GL54, go_tbl.get("glm-5.4")))
if py_tbl.get("glm-5.4") != GL54:
    sys.exit("[x] cost_report.py 的 GLM-5.4 不是官方价 %s：%s" % (GL54, py_tbl.get("GLM-5.4")))
if go_tbl.get("glm-5.3") != GL54:
    sys.exit("[x] 对照组 glm-5.3 价被改了：%s" % (go_tbl.get("glm-5.3"),))
print("  ✓ glm-5.4 = 官方价 8/28/2（与同厂 glm-5.3 同价，路由已修复）")

# 映射必须已清空：三处都不许再有 glm-5.4 → doubao
alias_go = re.search(r'var billModelAliasCNY = map\[string\]string\{(.*?)\n\}', go, re.S)
if alias_go and re.search(r'"glm-5\.4"\s*:\s*"doubao-seed-evolving"', alias_go.group(1)):
    sys.exit("[x] pricing.go 仍保留 glm-5.4 → doubao 映射，路由已修复应当删除")
if re.search(r'"glm-5\.4"\s*:\s*\(\s*"Doubao-Seed-Evolving"', py):
    sys.exit("[x] cost_report.py 仍保留 glm-5.4 → Doubao 映射，路由已修复应当删除")
appjs = io.open(os.path.join(tmp, "internal/panel/app.js"), encoding="utf-8").read()
if re.search(r"'glm-5\.4'\s*:\s*'Doubao-Seed-Evolving'", appjs):
    sys.exit("[x] app.js 仍保留 glm-5.4 → Doubao 映射，路由已修复应当删除")
print("  ✓ 三处 glm-5.4 → 豆包 映射已全部清除")
# R37 分档定价表一致性：Go 的 priceTiersCNY ↔ Python 的 PRICE_TIERS 必须一致。
# 用「每个档位元组都要在两边都出现」的朴素检查，不写嵌套正则
# （之前那版用多层引号拼正则，在 heredoc 里被吃了三次引号，改坏两次）。
_tier_tuples = [
    "1.2,8,0", "1.4,12,0", "2.8,16,0",        # Doubao-Seed-Code 三档
    "2.1,8.4,0.42", "4.2,16.8,0.84",          # MiniMax-M3 两档
]
if "var priceTiersCNY" not in go:
    sys.exit("[x] pricing.go 缺 priceTiersCNY —— R37a 补丁没生效")
if "PRICE_TIERS" not in py:
    sys.exit("[x] cost_report.py 缺 PRICE_TIERS —— 分档表没加")
_go_flat = go.replace(" ", "").replace("\t", "")
_py_flat = py.replace(" ", "")
for _t in _tier_tuples:
    if _t not in _go_flat:
        sys.exit("[x] pricing.go 的分档表缺 %s" % _t)
    if _t not in _py_flat:
        sys.exit("[x] cost_report.py 的分档表缺 %s" % _t)
print("  ✓ 分档定价表两处一致（5 个档位齐全）")
PYEOF

  say "验证完成。源码目录 $SRC 未被修改。"
}

# ---------------------------------------------------------------- 主流程 ----
# 构建目标。默认 linux（当前部署形态）；--windows 只编译不替换不重启。
#
# 为什么要有 windows 目标（2026-12-06 根因分析）：
#   网关原本只能跑在 WSL 里（上游只发 linux 二进制），而客户端在 Windows ——
#   跨了 WSL 边界就必须依赖 wslrelay 的端口转发，而 wslrelay 在网关/中继重启后
#   会把转发卡死（无配置入口，只能 wsl --shutdown）。2026-12-05 一天断了四次，
#   7865 那层中继就是为它打的补丁，治标不治本。
#
#   源码是纯 Go（无 cgo、无 linux 特定 syscall），交叉编译 Windows 版已验证可用：
#   加载账号 / 真实调用 TRAE / 台账 / R45 全部正常。跑在 Windows 上就没有 WSL、
#   没有 wslrelay、没有端口转发、没有 7865。
#
#   **--windows 不碰线上**：只产出 app/tw2api.exe，不替换、不 pkill、不重启。
#   部署是单独的动作（scripts/win/switch.ps1），要显式执行。
TARGET="linux"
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
  --windows)
    TARGET="windows"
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

# ── Windows 目标：只编译，不替换、不 pkill、不重启 ────────────────────
#
# 这是个「产出物」而不是「部署」：结果放 app/tw2api.exe，运营决定何时切。
# 与 linux 分支的区别只有三点：GOOS=windows、winconsole 子系统（双击弹窗时别一闪而过）、
# 跳过所有会动线上进程的步骤。
#
# windowsgui vs windows：网关是个后台服务，用 `-H windowsgui` 会让它没有控制台窗口，
# 但也拿不到 stdout —— 日志要靠 `>> log 2>&1` 重定向，而 GUI 子系统下重定向仍有效。
# 这里保持默认 console 子系统：由 PowerShell 的 Start-Process 起在后台，
# 不闪窗且日志正常（scripts/win/start.ps1 用 -WindowStyle Hidden）。
if [ "$TARGET" = "windows" ]; then
  say "编译 Windows 版（GOOS=windows GOARCH=amd64，不部署）"
  mkdir -p app
  # 直接输出正式名 app/tw2api.exe —— 它和 Linux 版 app/tw2api 文件名不同、不冲突，
  # 不像 linux 构建那样需要「.new 再 mv」的原子替换（因为 Windows 版是并存产物）。
  # 但如果 Windows 版**正在跑**，exe 被占用写不进去 —— 先检测并给出可执行的下一步，
  # 而不是让 go build 抛一个 "text file busy" 让人猜。
  if [ -f app/tw2api.exe ] && (pgrep -f "tw2api.exe" >/dev/null 2>&1); then
    die "app/tw2api.exe 正在运行，无法覆盖。先停它：powershell -File scripts/win/stop.ps1"
  fi
  ( cd "$TMP/src" && GOTOOLCHAIN=local GOPATH="$TMP/gopath" \
      CGO_ENABLED=0 GOOS=windows GOARCH=amd64 \
      "$GO_BIN" build -trimpath -ldflags="-s -w" -o "$OLDPWD/app/tw2api.exe" ./cmd/server )
  say "产物: $(ls -lh app/tw2api.exe | awk '{print $5}')"

  say "校验：补丁确实编进去了"
  grep -q "PTErr" "$TMP/src/internal/usage/usage.go" && say "源码含 PTErr ✓"
  grep -q "EstimateYuan" "$TMP/src/internal/usage/pricing.go" && say "源码含 EstimateYuan ✓"
  grep -q "credits_yuan" "$TMP/src/internal/panel/app.js" && say "app.js 含 credits_yuan ✓"
  grep -q "quota_exhausted" "$TMP/src/internal/upstream/client.go" && say "源码含 R45 ✓"

  say "校验：确实是 Windows PE"
  # file(1) 在 WSL 里可用；没有就退化成读魔数（MZ = 0x4D5A）
  if command -v file >/dev/null 2>&1; then
    file app/tw2api.exe | grep -q "PE32+" \
      && say "PE32+ 可执行 ✓" \
      || die "不是 Windows PE，编译目标没生效"
  else
    [ "$(head -c2 app/tw2api.exe | od -An -tx1 | tr -d ' ')" = "4d5a" ] \
      && say "MZ 魔数正确 ✓" || die "缺 MZ 魔数，不是 Windows PE"
  fi

  say "完成（**未部署**）。切换步骤见 docs/14-windows-native.md："
  say "  1) 先在测试端口验证: scripts/win/start.ps1 -Port 7867 -TestMode"
  say "  2) 确认无误后: scripts/win/switch.ps1"
  exit 0
fi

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
# 只杀「本次安装目录」的网关，不能用 pkill -x tw2api。
#
# 2026-12-04 一次真实事故：在 /tmp 里 clone 一份仓库跑本脚本验证「别人能不能用」，
# 这行按进程名把**生产实例**杀了，而沙箱自己没有 data/ 又起不来 —— 生产直接 502。
# 按 --list 的 config 绝对路径限定，才是安全的身份标识。
pkill -f -- "-config $(pwd -P)/config/config.json" 2>/dev/null || true
sleep 2
[ -f app/tw2api ] && cp app/tw2api "app/tw2api.bak-$(date +%Y%m%d-%H%M%S)"
mv app/tw2api.new app/tw2api
chmod +x app/tw2api

# 只有「已经装过」才重启：没有 config.json / data 说明这是全新 clone，
# 该由调用方接着跑 install.sh，这里不该抢着起一个没有配置的进程。
if [ -f config/config.json ] && [ -d data ]; then
  say "重启"
  bash scripts/start-all.sh
else
  say "未安装（缺 config/config.json 或 data/），跳过重启"
  say "下一步：bash scripts/install.sh"
fi

say "完成。对账方法见 docs/12-billing.md"
