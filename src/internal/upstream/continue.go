// continue.go 上游截断自动续写（SOLO 版）：同一账号同一模型，把多段上游流
// 拼成一条客户端可见的连续 SSE。
//
// 背景：SOLO 对单次响应有输出 token 硬上限，且**按变体不同**（实测 cn:deepseek-v4.1-flash
// 在 32000 处截断、cn:glm-5.3-max 在 16000 处截断，裸 glm-5.3 则不截——两者 done 事件
// 都仍报 finish_reason:"stop"，截断信号被上游伪装），Codex 这类不带输出限额的客户端
// 写大文件/长分析会在半途被截而毫无察觉。
//
// 这里挂在 SOLO 帧层（StreamWithError 之下、上游 body 之上）：识别「截断特征」
// （token_usage.completion_tokens >= 该变体的 cap 且正常 stop 收尾）后，
// 用「已输出内容作 assistant + 续写指令」补发同模型请求（实测：模型从中断处
// 无缝接续），后续事件直接接进同一条流；本段的 done 被吞、usage 跨段合成为
// 累计值、客户端只看到一次连续输出。
//
// 第二种截断形态：上游**一个字都不说就干净 EOF**（没有 done 事件）。solosse 的
// 「幂等兜底」会给这种流补一个 [DONE]，而 responses 适配器见到 sawDone 就报
// response.completed —— 半个回答被伪装成完整答复（wb 版线上实测 2 天内 27 次
// 「Codex 莫名中断、要手动继续」就是这个）。这里先用同样的续写体盲重试一次
// （幂等：assistant 前缀带着已输出内容），再失败就如实补 finish_reason=length，
// 让 responses/messages 各自按既有映射报 incomplete / max_tokens。
//
// ponytail: 只续纯文本段（有 tool_calls 分片不续——残缺参数拼接风险大）；每请求段数
// 默认 maxContinueSegments，显式限额 ≥ cap 时按 ceil(限额/cap) 扩容（硬顶
// maxContinueSegmentsHard），续写体的限额按剩余额度下发；限额 < cap 则尊重意图不续。
//
// 没照搬 wb 的两块：① thinking 吃光预算的「关思考续写」——SOLO 侧没有可靠的关思考
// 开关（README「全模型全档实测」：reasoning_effort 各档 reasoning_tokens 中位数与
// 「不发」基本同量级，关不掉），续写只会再烧一份同额度的思考；② 累计输出上限按档位
// 下限 ×4 ——SOLO 没有档位下限概念，段数预算已经是硬闸门。
package upstream

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"log"
	"strings"
	"sync"

	"traework2api/internal/auth"
)

const (
	// soloCutCapDefault 单次输出硬上限的默认值（实测 2026-10-02，cn:deepseek-v4.1-flash）。
	// 用 >= 判定，上游将来抬高上限时本特性自动静默。
	soloCutCapDefault = 32000

	// maxContinueSegments 单请求最多上游段数（1 段原生 + 最多 2 次续写），防失控级联。
	maxContinueSegments = 3

	// maxContinueSegmentsHard 显式限额扩容段数的硬顶。每段都整段重发「原对话 + 已输出
	// 内容」，输入 token 近二次增长：4 段封顶，再大就把账单放大十几倍。
	maxContinueSegmentsHard = 4

	// continueNudge 续写指令：线上实测该措辞能让模型从断点无缝接续（不重头、不道歉）。
	continueNudge = "你上一条回复因达到输出长度上限被截断。请从中断处继续输出剩余内容；不要重复已输出过的部分，不要道歉或解释，直接继续。"
)

// soloCutCaps 按模型实测的单次输出硬上限。**键是出站变体名**：实测（2026-11-03）
// 裸 glm-5.3 能输出 21569 个 completion token 不截断，而 glm-5.3__max 恰在 16000 处
// 被切且 done 仍报 stop。裸名不登记 = 回落默认。
var soloCutCaps = map[string]int{
	"glm-5.3__max": 16000,
	// R51：2026-12-09 登记。实测 completion_tokens 恰好 16000 且 finish=stop，
	// 与 glm-5.3__max 同一个硬上限。未登记时 cutCapFor 回落 32000，
	// 「>= cap」永远不成立 → 不续写 → 假 stop 原样转发给 DSH（用户看到「死掉了」）。
	// 证据：日志 WARN 出现 10 次（2026-12-08 20:37 ~ 2026-12-09 02:39），
	// 外加一次独立复现（从 1 数到 20000，completion_tokens=16000 finish=stop）。
	"minimax-m4__max": 16000,
	// R58：2026-12-10 登记。**模型表声明 32000，实际截在 16000** ——
	// 这是关键教训：TRAE 的 max_output_tokens 不可信。
	// 证据：日志 WARN 2 次 + 独立复现（写 1..12000，completion_tokens=16000 停在 5359）。
	// 同样的问题 glm-5.3__max 早就有（见文件头注释）。
	"DeepSeek-V4.1-Flash-1017__max": 16000,
	"DeepSeek-V4.1-Flash-1017":      16000,
}

// cutCapFor 出站请求体 → 该模型的单次输出硬上限。
//
// ## 判定顺序（2026-12-10 第二次修正）
//
//  1. **手写表 soloCutCaps**（实测值，权威）
//  2. 模型表里 TRAE 给的值（ModelInfo.MaxTokens）
//  3. 默认 soloCutCapDefault
//
// ## 为什么手写表优先（第一版搞反了）
//
// 第一版让模型表优先，结果 DeepSeek-V4.1-Flash-1017 仍然不续写 ——
// **模型表声明 32000，实际截在 16000**：
//
//	模型表 max_output_tokens = 32000
//	实测 completion_tokens  = 16000（停在 5359，内容明显没写完）
//
// 同样的事 glm-5.3__max 早就有（见文件头注释：「glm-5.3-max 在 16000 处截断，
// 裸 glm-5.3 则不截」）。**TRAE 的 max_output_tokens 是「能力声明」，
// 不等于「实际单次能出多少」。**
//
// 所以：手写表（实测攒出来的）是权威，模型表只在手写表没登记时兜底。
// 模型表兜底时取 min(声明值, soloCutCapDefault) —— 宁可早判截断（多续写一次），
// 也不要漏判（用户看到半句话）。
func cutCapFor(body []byte) int {
	var obj struct {
		Model      string `json:"model"`
		ConfigName string `json:"config_name"`
	}
	if json.Unmarshal(body, &obj) != nil {
		return soloCutCapDefault
	}

	// ① 手写表（实测值，权威）。变体名优先于裸名：config_name 恒是裸 ID，
	//    排前面会把变体键遮住。
	keys := []string{obj.Model}
	if i := strings.Index(obj.Model, "__"); i > 0 {
		keys = append(keys, obj.Model[:i])
	}
	keys = append(keys, obj.ConfigName)
	for _, k := range keys {
		if v, ok := soloCutCaps[k]; ok && v > 0 {
			return v
		}
	}

	// ② 模型表兜底：声明值不可信（可能虚高），取 min(声明, 默认)。
	//    这样「声明 32000 实际 16000」的模型仍会按 16000 判（因为默认是 32000，
	//    取 min 还是 32000 —— 所以这条只能兜住「声明值比默认小」的情况）。
	//    真正的保护是 ③ 那条 WARN：漏判时日志会喊，喊了就补进手写表。
	if v := capFromCatalog(obj.Model); v > 0 {
		if v > soloCutCapDefault {
			return soloCutCapDefault
		}
		return v
	}
	if i := strings.Index(obj.Model, "__"); i > 0 {
		if v := capFromCatalog(obj.Model[:i]); v > 0 {
			if v > soloCutCapDefault {
				return soloCutCapDefault
			}
			return v
		}
	}

	return soloCutCapDefault
}

// capFromCatalog 从已拉取的模型表里查该出站名的 max_output_tokens。
//
// 数据源是 Client 缓存的 ModelInfo（TRAE 的 model_detail_list[].max_tokens）。
// 拿不到返回 0，让调用方走兜底 —— 不猜。
//
// 匹配规则：先精确，再忽略大小写。**不做前缀匹配** ——
// `DeepSeek-V4.1-Flash-1017` 和 `DeepSeek-V4.1-Flash` 是不同模型，前缀匹配会串。
func capFromCatalog(name string) int {
	if name == "" || catalogModels == nil {
		return 0
	}
	catalogModels.mu.RLock()
	defer catalogModels.mu.RUnlock()
	for _, mi := range catalogModels.list {
		if mi.ID == name && mi.MaxTokens > 0 {
			return int(mi.MaxTokens)
		}
	}
	for _, mi := range catalogModels.list {
		if strings.EqualFold(mi.ID, name) && mi.MaxTokens > 0 {
			return int(mi.MaxTokens)
		}
	}
	return 0
}

// catalogCache 模型表快照（FetchModels 成功后写入，供 cutCapFor 查上限）。
//
// 为什么用全局变量：cutCapFor 在流处理热路径上，签名里没有 Client。
// 传 Client 进来要改 5 个调用点，而这份数据本身是进程级只读的。
var catalogModels = &catalogCache{}

type catalogCache struct {
	mu   sync.RWMutex
	list []ModelInfo
}

// SetCatalog 由 FetchModels 成功后调用，更新快照。
func SetCatalog(list []ModelInfo) {
	catalogModels.mu.Lock()
	catalogModels.list = list
	catalogModels.mu.Unlock()
}

// ContinueReader 读 SOLO SSE 并做事件级续写拼接。上层（StreamWithError/
// Aggregate 消费方）看到的永远是「一条完整且恰好一个 done 的流」。
type ContinueReader struct {
	c    *Client
	acct *auth.Auth
	body []byte // 出站请求体（OpenAI 方言，ChatStream 内部再 PrepareBody）

	cur io.ReadCloser
	br  *bufio.Reader
	out []byte

	seg       int
	segBudget int
	limitTok  int64 // 客户端显式输出限额；-1 = 没声明
	cutCap    int

	// 事件组装（对齐 solosse 的 event:/data: 跨行累积）。
	evEvent string
	evData  strings.Builder
	pend    []string // 当前事件的原始行（含 \n），决定转发/改写/吞掉

	text   strings.Builder
	reason strings.Builder
	usage  map[string]any // 跨段累计（数字叶子求和），下游记账用
	segTok float64        // 本段 token_usage 的 completion_tokens（截断判定用）

	toolSeen bool
	errSeen  bool
	// blindTried 断流盲重试已用（每请求一次，防打断流-重试-再断流的套娃）。
	blindTried bool
	// narrationTried 预告句救援已用（每请求一次，防「续写段又停在预告句」套娃）。
	narrationTried bool
	done           bool
	// readErr 上游读取错误（非 EOF）。吞掉它，中途断连就会被当成「正常收尾」——
	// 补一个 [DONE]、token_usage 已有就记成功，客户端拿到一条看似完整实则截断的回复。
	// 这正是本文件要防的事（截断不可见，见文件头注释）。Read 把已写出的字节交完后再返回它。
	readErr error
}

// NewContinueReader 包装一段 SOLO 上游 body：截断自动续写（同账号同模型）。
func NewContinueReader(c *Client, a *auth.Auth, body []byte, rc io.ReadCloser) *ContinueReader {
	r := &ContinueReader{c: c, acct: a, body: body, cur: rc}
	r.br = bufio.NewReaderSize(rc, 64*1024)
	r.cutCap = cutCapFor(body)
	r.limitTok = bodyOutputLimit(body)
	r.segBudget = segBudgetFor(r.limitTok, r.cutCap)
	return r
}

// segBudgetFor 段数预算：没声明限额用默认 3 段；限额 ≥ cap 时按 ceil(限额/cap) 扩容
// （硬顶 maxContinueSegmentsHard）。限额 < cap 的不扩容——本来就不续。
func segBudgetFor(limit int64, cutCap int) int {
	segs := maxContinueSegments
	// R52：limit == cutCap 是「能力声明」（见 canContinue 的注释），
	// 不是「客户端要这么多就够」。ceil(cap/cap)=1 会让 segBudget=1，
	// 而 canContinue 要求 seg < segBudget-1 → 永远不续写。
	// 这种情况按「没声明限额」处理，用默认段数。
	if limit == int64(cutCap) {
		return segs
	}
	if limit >= int64(cutCap) {
		if n := int((limit + int64(cutCap) - 1) / int64(cutCap)); n > segs {
			segs = n
		}
	}
	if segs > maxContinueSegmentsHard {
		segs = maxContinueSegmentsHard
	}
	return segs
}

// bodyOutputLimit 客户端显式输出限额（三个字段取最小正数）；没声明或解析失败返回 -1。
// 语义是「上限而非目标」：比 cap 大不代表客户端想在 cap 处被截。
func bodyOutputLimit(body []byte) int64 {
	var obj map[string]any
	if json.Unmarshal(body, &obj) != nil {
		return -1
	}
	limit := int64(-1)
	for _, k := range []string{"max_tokens", "max_completion_tokens", "max_output_tokens"} {
		v, ok := obj[k].(float64)
		if !ok || v <= 0 {
			continue
		}
		if limit < 0 || int64(v) < limit {
			limit = int64(v)
		}
	}
	return limit
}

func (r *ContinueReader) Read(p []byte) (int, error) {
	for len(r.out) == 0 && !r.done {
		r.step()
	}
	if len(r.out) > 0 {
		n := copy(p, r.out)
		r.out = r.out[n:]
		return n, nil
	}
	// 已写出的字节先交完，错误最后再抛：上游中途断连必须让上层看见（否则会补 [DONE]
	// 并按成功记账），而不是伪装成 io.EOF 的正常结束。
	if r.readErr != nil {
		return 0, r.readErr
	}
	return 0, io.EOF
}

func (r *ContinueReader) Close() error {
	if r.cur != nil {
		return r.cur.Close()
	}
	return nil
}

// step 处理一行：累积当前事件的原始行，事件边界（空行）时按类型处理。
func (r *ContinueReader) step() {
	line, err := sseLine(r.br)
	trimmed := strings.TrimRight(line, "\r\n")
	switch {
	case trimmed == "":
		if len(r.pend) == 0 {
			r.emitRaw("\n")
			break
		}
		r.flushEvent()
	case strings.HasPrefix(trimmed, "event:"):
		r.evEvent = strings.TrimSpace(strings.TrimPrefix(trimmed, "event:"))
		r.pend = append(r.pend, line)
	case strings.HasPrefix(trimmed, "data:"):
		r.evData.WriteString(strings.TrimPrefix(trimmed, "data:"))
		r.pend = append(r.pend, line)
	case strings.HasPrefix(trimmed, ":"):
		r.pend = append(r.pend, line) // 注释行原样保留
	default:
		r.pend = append(r.pend, line)
	}
	if err != nil {
		// EOF 或读错误：收尾当前事件；未见的 done 走 canContinue 抉择。
		// 读错误要记住（EOF 不算）：正常收尾由 handleDone 清掉，没清掉就说明这段流是断的。
		if err != io.EOF {
			r.readErr = err
		}
		if len(r.pend) > 0 {
			r.flushEvent()
		}
		if !r.done {
			r.endSegment(false)
		}
	}
}

// flushEvent 一个完整事件（event:/data: 块）到达边界时的处置。
func (r *ContinueReader) flushEvent() {
	pend := r.pend
	r.pend = nil
	data := r.evData.String()
	ev, perr := ParseSOLOLine(r.evEvent, data)
	r.evEvent = ""
	r.evData.Reset()
	if perr != nil || ev == nil {
		r.emitBlock(pend)
		return
	}
	switch ev.Event {
	case "output":
		if ev.Response != "" {
			r.text.WriteString(ev.Response)
		}
		if ev.Reasoning != "" {
			r.reason.WriteString(ev.Reasoning)
		}
		if len(ev.ToolCalls) > 0 && string(ev.ToolCalls) != "null" {
			r.toolSeen = true
		}
		// 续写段的思考对客户端剥离：续写只在「已写出正文」时发生（canContinue 要求
		// text 非空），所以这里恒有正文在场，删掉 reasoning 不会造成协议问题；反过来
		// 留着会让 responses 侧在 message item 已打开时再开第二个 reasoning item，
		// codex 后续文本 delta 全报 "OutputTextDelta without active item"（wb 实测 12332 条）。
		// 剥离后「续写段纯思考期」的静默由 solosse 的 15s keepalive 注释帧兜住
		// （responses 适配器对注释帧原样透传），不需要像 wb 那样把思考漏给客户端。
		if r.seg > 0 && ev.Reasoning != "" {
			var obj map[string]any
			if json.Unmarshal([]byte(data), &obj) == nil {
				delete(obj, "reasoning_content")
				if raw, err := json.Marshal(obj); err == nil {
					r.emitBlock(rewriteDataLine(pend, string(raw)))
					return
				}
			}
		}
		r.emitBlock(pend)
	case "token_usage":
		if ev.Usage != nil {
			if v, ok := ev.Usage["completion_tokens"].(float64); ok {
				r.segTok = v
			}
			if r.usage == nil {
				r.usage = map[string]any{}
			}
			mergeUsageInto(r.usage, ev.Usage)
			// total_tokens 按「末段 prompt + 累计 completion」重算，保持口径自洽：
			// 直接求和会把每段的 prompt（都含整段上下文）累加成 N 倍。
			if p, ok := r.usage["prompt_tokens"].(float64); ok {
				if c, ok := r.usage["completion_tokens"].(float64); ok {
					r.usage["total_tokens"] = p + c
				}
			}
			// 改写为跨段累计值再下发：下游（StreamWithError 的 lastUsage →
			// handler 记账）拿到的就是合计，不重写只会记到最后一段。
			if raw, err := json.Marshal(r.usage); err == nil {
				r.emitBlock(rewriteDataLine(pend, string(raw)))
				return
			}
		}
		r.emitBlock(pend)
	case "done":
		r.handleDone(pend)
	default:
		// 流内 error 事件：原样下发给客户端，同时记一笔——canContinue 靠它别在报错之后
		// 再续写一段正文（客户端已收到 error+[DONE]，后面又冒出内容就是协议错乱）。
		if ev.Event == "error" {
			r.errSeen = true
		}
		r.emitBlock(pend)
	}
}

// handleDone 最终段 done 的处理：能续 → 吞掉（客户端等最终段的 done）；否则原样回放。
func (r *ContinueReader) handleDone(pend []string) {
	if r.done {
		r.emitBlock(pend)
		return
	}
	if r.canContinue() && r.switchSegment(segContinue) {
		return
	}
	// 撞 cap 之外还有第二种「上游认为说完了」：正文停在预告句上（见 narration.go）。
	// 放在 canContinue 之后：真截断时先把长度续完，别拿救援指令去接一段被切断的输出。
	if r.canNarrate(doneFinishOf(pend)) && r.switchSegment(segNarrate) {
		return
	}
	// R59：未登记的截断上限 —— **先自动学习，再重新判定**。
	//
	// 原来是只打一条 WARN 就放弃（把假 stop 原样转发）。用户为此在 12-08 和 12-10
	// 各经历一次「输出到一半突然停」，都要等人查日志补表。
	//
	// 现在：learnCap 把本段实测值记为 cap，然后**立刻重试续写判定**。
	// 学到的值只在本请求内生效（并发安全），同时打 INFO 提示补表。
	if r.learnCap(doneFinishOf(pend)) {
		if r.canContinue() && r.switchSegment(segContinue) {
			return
		}
	}
	// R53：本段撞了 cap 却续不下去 —— 内容仍是被截断的，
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
			out = append(out, "data:"+string(b)+"\n")
			continue
		}
		out = append(out, l)
	}
	return out
}

// doneFinishOf 从 done 块的 data 行里取 finish_reason（只用于日志）。
func doneFinishOf(pend []string) string {
	for _, l := range pend {
		if !strings.HasPrefix(strings.TrimSpace(l), "data:") {
			continue
		}
		var obj struct {
			FinishReason string `json:"finish_reason"`
		}
		if json.Unmarshal([]byte(strings.TrimPrefix(strings.TrimSpace(l), "data:")), &obj) == nil {
			return obj.FinishReason
		}
	}
	return "?"
}

// capPlateau 疑似「收尾在整千 token 边界」上（见 handleDone 的日志用途）。
func capPlateau(tok float64) bool {
	if tok < 8000 || tok != float64(int(tok)) {
		return false
	}
	return int(tok)%1000 == 0
}

// endSegment 无 done 的 EOF 收尾：能续就换段，否则盲重试一次，再否则如实补截断终态。
//
// 三种收尾必须区分开（否则就是「截断不可见」的第二种形态）：
//   - 本段撞 cap：续写（同账号同模型，见文件头）；
//   - 干净 EOF（无 done、无读错误）且已产出内容：盲重试一次。上游偶发这么收尾，
//     旧行为下 solosse 会补 [DONE]、responses 报 completed，半个回答被当完整答复；
//   - 仍不行：补一条 finish_reason=length 的 done，让下游按截断处理。
//
// 传输层读错误（readErr 非 nil）不在这里救：它已经会被 Read 上抛，上层按失败换号，
// 硬补一条 done 反而把「上游故障」伪装成「截断的正常结束」。
func (r *ContinueReader) endSegment(sawDone bool) {
	if r.done {
		return
	}
	if r.canContinue() && r.switchSegment(segContinue) {
		return
	}
	if r.canBlindRetry() && r.switchSegment(segBlind) {
		return
	}
	r.emitTruncated()
	r.done = true
}

// canBlindRetry 断流盲重试资格：已产出内容、没见工具分片/error 帧、不是传输层读错误、
// 每请求一次、且还有段数预算。
func (r *ContinueReader) canBlindRetry() bool {
	switch {
	case r.blindTried, r.errSeen, r.toolSeen:
		return false
	case r.readErr != nil:
		return false
	case r.seg >= r.segBudget-1:
		return false
	case r.text.Len() == 0 && r.reason.Len() == 0:
		return false
	}
	return true
}

// emitTruncated 补一条截断终态（finish_reason=length）事实帧。
//
// 补在这一层而不是三个适配器里各写一份：本层是 chat / responses / messages 共用的
// 唯一接缝，它们各自早已把 length 映射正确（responses → response.incomplete +
// max_output_tokens，messages → stop_reason=max_tokens），此前缺的只是「这段没正常
// 收尾」这个事实没被任何一层说出口。零输出段不补：空流仍要走 ErrEmptyStream 换号。
func (r *ContinueReader) emitTruncated() {
	// errSeen：上游发过 event:error，solosse 已经写过 error 帧 + [DONE] 收尾。这里再补
	// 一条 done 就是第二套终态帧，客户端按 SSE 解析会拿到两个终止（Codex 直接报错）。
	if r.errSeen {
		return
	}
	if r.text.Len() == 0 && r.reason.Len() == 0 && !r.toolSeen {
		return
	}
	r.emitBlock([]string{"event:done\n", `data:{"finish_reason":"length"}` + "\n"})
	log.Printf("WARN: [continue] seg=%d model=%s text=%dB 无 done 收尾 → 如实补 finish_reason=length",
		r.seg, modelOfBody(r.body), r.text.Len())
}

// canContinue 续写资格：本段真的撞了**该模型**的 cap 且是纯文本段，且没违背客户端的
// 显式限额——限额比 cap 还小（客户端本来就不想要更多）不续；跨段累计到限额也不续。
func (r *ContinueReader) canContinue() bool {
	switch {
	case r.seg >= r.segBudget-1:
		return false
	case r.errSeen || r.toolSeen:
		return false
	case r.text.Len() == 0:
		return false
	case !r.hitCap():
		return false
	// R52：limitTok == cutCap 视为「能力声明」而不是「输出意图」。
	//
	// 依据：DSH 的 maxTokens 文档（config-catalog.zh.md:2177-2183）说它是
	// 「Maximum output tokens ... also makes it this model's per-request default」，
	// 即**能力上限**，DSH 每次请求都如实带上。而 cutCap 就是上游的硬上限，
	// 两者相等说明客户端在描述能力，不是想限制输出。
	//
	// 严格小于 cutCap 的限额仍然尊重（客户端真的要少一点）。
	case r.limitTok >= 0 && r.limitTok != int64(r.cutCap) &&
		(r.limitTok < int64(r.cutCap) || r.cumTok() >= float64(r.limitTok)):
		return false
	}
	return true
}

// whyNoContinue 说明 canContinue 是被哪一条拦下的（**只用于日志**）。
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

// hitCap 本段的 completion_tokens 落在「该模型 cap」上（不是随便超过它）。
//
// 上界不能省：cap 表只有实测过的几个变体，没登记的大 cap 模型（如上游表声明 64000 的
// __max 条目）用默认 32000 判定时，一个**自然收尾**在 45000 的长回答会落进「>= cap」，
// 于是把完整的 done 吞掉、再烧一次上下文去续写——花的钱和上下文都和截断无关。
// 实测的截断值都是正好压线（32000 / 32003 / 16000），留 5% 余量足够吸收分片计数误差。
func (r *ContinueReader) hitCap() bool {
	capv := float64(r.cutCap)
	return r.segTok >= capv && r.segTok <= capv*1.05
}

// learnCap 运行时自动学习截断上限 —— 未登记的模型不再需要人肉补表。
//
// ## 为什么需要
//
// `soloCutCaps` 是手写表，靠「用户抱怨 → 查日志 → 补一行」维护。
// 2026-12-08 ~ 12-10 三天补了两次（minimax-m4__max、DeepSeek-V4.1-Flash-1017__max），
// 每次用户都先经历一次「输出到一半突然停」。
//
// ## 判据（为什么可信）
//
// 上游硬截断的 completion_tokens 是**整数上限**（实测 16000 / 32000），
// 自然收尾几乎不会正好落在整千上。所以：
//
//   本段 segTok 落在整千（>= 8000）且 finish_reason=stop
//   且 segTok < 当前 cutCap（说明我们以为的 cap 太高）
//   → 真实 cap 就是 segTok
//
// ## 学到的值只影响本次请求
//
// 不改全局表（并发请求会互相污染，且不同账号的上限可能不同）。
// 本请求内后续段用新 cap 判定，立刻能续写。
//
// 同时打一条 INFO 日志说明「已自动学习」，方便运维决定要不要补进手写表
// （补表能让**下次**请求第一段就判对，不用先浪费一段）。
func (r *ContinueReader) learnCap(finish string) bool {
	if finish != "stop" || !capPlateau(r.segTok) {
		return false
	}
	v := int(r.segTok)
	if v <= 0 || v >= r.cutCap {
		return false
	}

	// ## 关键约束：不能光凭「停在整千」就学（2026-12-10 踩到）
	//
	// 原测试 `TestContinueReaderVariantCap` 的反例：裸名 `glm-5.3` 实测能输出
	// **21569** 个 token 不截断。如果一个正常的长回复恰好停在 16000（整千），
	// 光凭「整千 + stop」就学成 cap=16000，会把**正常回复误判成截断并续写** ——
	// 白烧一次上下文，还可能让模型重复输出。
	//
	// 所以只在「模型表也确认了这个上限」时才学：
	//   - 模型表 max_output_tokens == 实测值 → 两边一致，可信
	//   - 模型表没给（0）→ 不学（宁可漏判，等手写表补）
	//
	// 这条约束让 learnCap 只兜「模型表说 16000、手写表漏登记」这一类
	// （正是 12-10 DeepSeek 的情况：模型表 32000 但实际 16000 —— 那种反而学不到，
	//  仍要靠手写表。所以 learnCap 是**补充**，不是替代）。
	catalogCap := capFromCatalog(modelOfBody(r.body))
	if catalogCap <= 0 || catalogCap != v {
		return false
	}

	old := r.cutCap
	r.cutCap = v
	// 段数预算按新 cap 重算：cap 变小 → 能续更多段（上限仍是 maxContinueSegmentsHard）
	r.segBudget = segBudgetFor(r.limitTok, r.cutCap)
	log.Printf("INFO: [continue] 自动学习截断上限 model=%s %d → %d（模型表一致，finish=%s）"+
		" —— 建议补进 soloCutCaps 让下次请求第一段就判对",
		modelOfBody(r.body), old, v, finish)
	return true
}

// cumTok 跨段累计的 completion_tokens（usage 合并帧口径，与记账同源）。
func (r *ContinueReader) cumTok() float64 {
	if v, ok := r.usage["completion_tokens"].(float64); ok {
		return v
	}
	return 0
}

// segMode 换段的原因，决定续写指令与记账（日志区分三条救援）。
type segMode int

const (
	segContinue segMode = iota // 撞该模型的输出 cap
	segBlind                   // 无 done 的干净 EOF（盲重试一次）
	segNarrate                 // 停在预告句上（见 narration.go）
)

// nudge nudge 该模式使用的续写指令。
func (m segMode) nudge() string {
	if m == segNarrate {
		return narrationNudge
	}
	return continueNudge
}

// switchSegment 用「已输出内容 + 续写指令」补发同模型请求；成功则换段并清本段判定位。
// 注意：done 块已由调用方暂存（未 emitBlock），续写成功即隐式吞掉。
func (r *ContinueReader) switchSegment(mode segMode) bool {
	body, err := r.continuationBody(mode.nudge())
	if err != nil {
		log.Printf("WARN: [continue] 续写请求体构造失败: %v", err)
		return false
	}
	r.cur.Close()
	rc, status, _, terr := r.c.ChatStream(r.acct, body)
	if terr != nil || status >= 400 || rc == nil {
		if rc != nil {
			rc.Close()
		}
		log.Printf("WARN: [continue] seg=%d 续写失败（status=%d err=%v）→ 降级为截断终态", r.seg+1, status, terr)
		return false
	}
	r.seg++
	switch mode {
	case segBlind:
		r.blindTried = true
	case segNarrate:
		r.narrationTried = true
	}
	r.cur, r.br = rc, bufio.NewReaderSize(rc, 64*1024)
	r.segTok = 0 // 本段判定重置；usage/文本/工具位跨段保留
	// 上一段的读错误到此已被续写救回：不清掉的话，下面整段流最后会拿这个陈旧错误
	// 把「已拼完整的回复」上报成传输失败（用量记失败 + 解绑会话粘性）。
	r.readErr = nil
	note := ""
	switch mode {
	case segBlind:
		note = "（断流盲重试）"
	case segNarrate:
		note = "（预告句救援）"
	}
	log.Printf("[continue] seg=%d model=%s text=%dB → 续写%s", r.seg, modelOfBody(r.body), r.text.Len(), note)
	if mode == segNarrate {
		log.Printf("WARN: [narration] model=%s 正文停在预告句上（尾 60B=%q）→ 已补一次救援续写",
			modelOfBody(r.body), tailText(r.text.String(), 60))
	}
	return true
}

// tailText 取正文尾部 n 个字节（日志用，别把整段回答打进日志）。
func tailText(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return "…" + s[len(s)-n:]
}

// continuationBody 原请求 messages + assistant（已输出正文）+ 续写指令 nudge。
// ponytail: 实测形状只有纯 content（P2 探针验证无缝接续）；不带 reasoning_content，
// 避免上游对 assistant 附带字段的兼容性未知数。其余字段（model/function/参数）原样保留。
func (r *ContinueReader) continuationBody(nudge string) ([]byte, error) {
	var obj map[string]any
	if err := json.Unmarshal(r.body, &obj); err != nil {
		return nil, err
	}
	msgs, _ := obj["messages"].([]any)
	msgs = append(msgs,
		map[string]any{"role": "assistant", "content": r.text.String()},
		map[string]any{"role": "user", "content": nudge})
	obj["messages"] = msgs
	// 限额必须按剩余额度下发：原样沿用客户端的 max_tokens，段 2 自己就能再吐一个 cap，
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
	}
	return json.Marshal(obj)
}

// errLimitSpent 跨段累计已到客户端限额，不再续写（上层按截断终态处理）。
var errLimitSpent = errors.New("continue: 已达客户端输出限额")

func (r *ContinueReader) emitRaw(s string) {
	r.out = append(r.out, s...)
}

// emitBlock 原样写出事件块（各行已带 \n，块尾补一个空行分隔）。
func (r *ContinueReader) emitBlock(lines []string) {
	for _, l := range lines {
		r.out = append(r.out, l...)
	}
	r.out = append(r.out, '\n')
}

// rewriteDataLine 把块里的 data: 行换成新载荷（保留 event: 等其余行原样）。
func rewriteDataLine(lines []string, payload string) []string {
	out := make([]string, 0, len(lines))
	for _, l := range lines {
		if strings.HasPrefix(strings.TrimSpace(l), "data:") {
			out = append(out, "data:"+payload+"\n")
			continue
		}
		out = append(out, l)
	}
	return out
}

// mergeUsageInto 跨段累计 usage：
//   - 输出侧（completion_tokens / reasoning_tokens / 各种积分）数字叶子求和；
//   - 输入侧（prompt_* / cache_*）取末段值——续写段的 prompt 天然已包含整个上下文，
//     求和会把上下文重复计入 N 段倍，客户端按 usage 判上下文占用时会虚高到提前全量压缩；
//   - 结构取并集（同 wb 版口径）。
func mergeUsageInto(dst, src map[string]any) {
	for k, v := range src {
		if usageTakesLast(k) {
			dst[k] = v
			continue
		}
		switch sv := v.(type) {
		case float64:
			if dv, ok := dst[k].(float64); ok {
				dst[k] = dv + sv
			} else {
				dst[k] = sv
			}
		case map[string]any:
			if dm, ok := dst[k].(map[string]any); ok {
				mergeUsageInto(dm, sv)
			} else {
				nm := map[string]any{}
				mergeUsageInto(nm, sv)
				dst[k] = nm
			}
		case []any:
			dst[k] = sv // 数组（如 completion_tokens_details 之外的列表）没有求和语义，取末段
		default:
			dst[k] = v
		}
	}
}

// usageTakesLast 该 usage 键跨段取「末段值」而不是求和：输入侧的所有键。
// SOLO 的缓存命中量报在 cache_read_input_tokens（见表头 token_usage 样例）。
func usageTakesLast(k string) bool {
	return strings.HasPrefix(k, "prompt") || strings.HasPrefix(k, "cache_")
}

func modelOfBody(body []byte) string {
	var obj struct {
		Model string `json:"model"`
	}
	if json.Unmarshal(body, &obj) != nil {
		return "?"
	}
	return obj.Model
}
