package panel

import (
	"os"
	"regexp"
	"os/exec"
	"strings"
	"testing"
)

// extractJSFunc 从 app.js 源码里抠出顶层函数体（收尾大括号顶格那一行）。
// 只给本文件用：图表的三个函数是纯函数，抠出来喂 node 就能断言。
//
// 先把 CRLF 归一成 LF：Windows 检出（core.autocrlf）下文件是 CRLF，
// 而下面找的是 "\n}\n"，不归一会**每条前端断言都失败**——那是检出格式的锅，不是代码的锅。
func extractJSFunc(t *testing.T, src, name string) string {
	t.Helper()
	// 13=CR 10=LF，写成码点而不是转义字面量：这段源码本身要过好几层转义，
	// 直写字面量容易被转义层吃掉（写坏过一次）。
	src = strings.ReplaceAll(src, string(rune(13))+string(rune(10)), string(rune(10)))
	i := strings.Index(src, "function "+name+"(")
	if i < 0 {
		t.Fatalf("app.js 里找不到 function %s", name)
	}
	j := strings.Index(src[i:], "\n}\n")
	if j < 0 {
		t.Fatalf("%s 的收尾大括号没找到", name)
	}
	return src[i : i+j+3]
}

// TestUsageChartSVG 时序图的断言：三个函数都只吃参数、只返字符串，所以能在 node 里直接跑。
// 抓的是**算错会图不画**的那几件事：空态、坏时间点丢弃、堆叠柱数量、网格/刻度、y 轴取最大值。
// 没有 node 的环境跳过——这条是给改图的人兜底，不是 CI 硬依赖。
func TestUsageChartSVG(t *testing.T) {
	node, err := exec.LookPath("node")
	if err != nil {
		t.Skip("无 node，跳过图表断言")
	}
	raw, err := os.ReadFile("app.js")
	if err != nil {
		t.Fatal(err)
	}
	src := string(raw)
	driver := `
const assert = require('assert');
` + extractJSFunc(t, src, "usagePointTime") + "\n" +
		extractJSFunc(t, src, "fmtShortTok") + "\n" +
		extractJSFunc(t, src, "usageChartSVG") + `
assert.strictEqual(fmtShortTok(1234), '1.2k');
assert.strictEqual(fmtShortTok(1000000), '1.0M');
assert.ok(usageChartSVG([]).includes('us-empty'), '空数据要出空态');
assert.ok(usageChartSVG([{ t: 'bad' }]).includes('us-empty'), '时间解析不出来的点必须被丢掉，不能画出 NaN 图');
assert.strictEqual(usagePointTime('2026-09-25T15').label, '09-25 15:00');
assert.strictEqual(usagePointTime('2026-09-25').label, '09-25');
assert.strictEqual(usagePointTime('nope'), null);
const svg = usageChartSVG([
  { t: '2026-09-25T15', prompt_tokens: 100, completion_tokens: 50, total_tokens: 150 },
  { t: '2026-09-25T16', prompt_tokens: 200, completion_tokens: 80, total_tokens: 280 },
]);
assert.strictEqual((svg.match(/<rect/g) || []).length, 4, '两个时间片 → 4 根柱（输入+输出各一）');
assert.strictEqual((svg.match(/class="ax"/g) || []).length, 4, '3 条网格 + 1 条基线');
assert.ok(svg.includes('>09-25 15:00<') && svg.includes('>09-25 16:00<'), '首尾要有时间刻度');
assert.ok(svg.includes('>280<'), 'y 轴上限取最大时间片');
assert.ok(!svg.includes('NaN') && !svg.includes('undefined'), '图里不许出现 NaN/undefined');
// 柱子必须夹在绘图区内（PL=46 / 右边距 PR=12）：首尾柱半个柱宽探出去会压住 y 轴刻度。
for (const m of svg.matchAll(/<rect[^>]*x="([\d.]+)"[^>]*width="([\d.]+)"/g)) {
  const x = Number(m[1]), w = Number(m[2]);
  assert.ok(x >= 46, '柱子左沿探进 y 轴刻度区: x=' + x);
  assert.ok(x + w <= 748, '柱子右沿探出绘图区: x+w=' + (x + w));
}
// 缓存命中率：上游没报 → 不画线；报了 → 100% 贴顶、0% 贴底、空档断开成多段。
const noCache = usageChartSVG([{ t: '2026-09-25T15', prompt_tokens: 10, completion_tokens: 1, total_tokens: 11 }]);
assert.ok(!noCache.includes('hitline') && !noCache.includes('hitdot'),
  '上游没报缓存字段时不该出现命中率线/点（不能拿 0 当 0%）');
const half = usageChartSVG([
  { t: '2026-09-25T15', prompt_tokens: 100, completion_tokens: 1, total_tokens: 101, cache_hit_tokens: 100, cache_samples: 1 },
  { t: '2026-09-25T16', prompt_tokens: 100, completion_tokens: 1, total_tokens: 101, cache_hit_tokens: 0, cache_samples: 1 },
]);
assert.strictEqual((half.match(/<polyline class="hitline"/g) || []).length, 1, '两个有数据的点成一段线');
assert.ok(half.includes('cy="12.0"'), '100% 命中贴顶线 (PT=12): ' + half.match(/cy="[\d.]+"/g));
assert.ok(half.includes('cy="152.0"'), '0% 命中贴基线 (PT+ih=152)');
assert.ok(half.includes('缓存命中率 100%') && half.includes('缓存命中率 0%'), '圆点要带命中率提示');
const broken = usageChartSVG([
  { t: '2026-09-25T15', prompt_tokens: 10, completion_tokens: 1, total_tokens: 11, cache_hit_tokens: 5, cache_samples: 1 },
  { t: '2026-09-25T16', prompt_tokens: 10, completion_tokens: 1, total_tokens: 11 },
  { t: '2026-09-25T17', prompt_tokens: 10, completion_tokens: 1, total_tokens: 11, cache_hit_tokens: 5, cache_samples: 1 },
]);
assert.strictEqual((broken.match(/<polyline class="hitline"/g) || []).length, 0, '被空档隔开的点不成线');
assert.strictEqual((broken.match(/hitdot/g) || []).length, 2, '但每个有数据的点各留一个圆点');
`
	out, err := exec.Command(node, "-e", driver).CombinedOutput()
	if err != nil {
		t.Fatalf("node 断言失败: %v\n%s", err, out)
	}
}

// extractJSConst 从 app.js 里抠出 `const NAME = ...;` 单行常量声明。
//
// 为什么需要：某些被测试的函数引用了模块级常量（如 mdCaps → billAliasOf →
// BILL_MODEL_ALIAS），不带上就会在 node 里 ReferenceError。
// extractJSFunc 只抠函数，常量得单独来。
//
// 支持：单行 `const X = {...};` / `const X = [...];` / `const X = "str";`
// 不支持多行 —— 遇到多行会 Fatal，逼调用方改用别的办法（不静默抠一半）。
func extractJSConst(t *testing.T, src, name string) string {
	t.Helper()
	src = strings.ReplaceAll(src, string(rune(13))+string(rune(10)), string(rune(10)))
	prefix := "const " + name + " = "
	i := strings.Index(src, prefix)
	if i < 0 {
		t.Fatalf("app.js 里找不到 %s%s", prefix, name)
	}
	// 找到该行结尾的分号
	lineEnd := strings.Index(src[i:], "\n")
	if lineEnd < 0 {
		t.Fatalf("%s 没有行尾", name)
	}
	line := src[i : i+lineEnd]
	if !strings.HasSuffix(strings.TrimSpace(line), ";") {
		t.Fatalf("%s 是多行声明，extractJSConst 不支持（请改用 extractJSFunc 或手工复刻）", name)
	}
	return line
}

// extractJSDeps 从种子函数/常量出发，递归抠出它们引用的同文件函数与常量。
//
// ## 为什么需要
//
// 这些测试把 app.js 的函数抠到 node 里跑，函数之间互相引用时必须把整条
// 依赖链都带上，否则 ReferenceError。原来靠手工维护依赖列表 ——
// 每次 app.js 加一层调用（如 usRow → usCostCell → moneyState），
// 测试就挂一次，而挂的原因是「测试没跟上」，不是代码有 bug。
//
// 2026-12-10 一天内因为缺依赖修了 5 次测试（billAliasOf / accName /
// priceCell / costCell / moneyState），全部是这个原因。
//
// ## 实现
//
// 从 seeds 出发，扫描每个函数体里出现的标识符，若该标识符在 app.js 里
// 有 `function X(` 或 `const X = ` 定义，就加入待抠集合，递归直到收敛。
//
// 只跟**调用形态**（`X(`）和**裸引用**（在 const 定义里出现），
// 不跟属性访问（`obj.X`）—— 那多半不是同文件定义。
func extractJSDeps(t *testing.T, src string, seeds ...string) string {
	t.Helper()
	src = strings.ReplaceAll(src, string(rune(13))+string(rune(10)), string(rune(10)))

	// 建立「名字 → 是否为函数」索引
	funcNames := map[string]bool{}
	for _, m := range regexp.MustCompile(`(?m)^(?:async )?function ([A-Za-z_][A-Za-z0-9_]*)`).FindAllStringSubmatch(src, -1) {
		funcNames[m[1]] = true
	}
	constNames := map[string]bool{}
	for _, m := range regexp.MustCompile(`(?m)^const ([A-Za-z_][A-Za-z0-9_]*) =`).FindAllStringSubmatch(src, -1) {
		constNames[m[1]] = true
	}

	// 已知的浏览器/JS 内建，不当依赖
	builtin := map[string]bool{
		"Number": true, "String": true, "Boolean": true, "Object": true, "Array": true,
		"Math": true, "JSON": true, "Date": true, "RegExp": true, "Error": true,
		"parseInt": true, "parseFloat": true, "isNaN": true, "isFinite": true,
		"encodeURIComponent": true, "decodeURIComponent": true, "setTimeout": true,
		"clearTimeout": true, "setInterval": true, "clearInterval": true,
		"document": true, "window": true, "console": true, "localStorage": true,
		"if": true, "for": true, "while": true, "switch": true, "return": true,
		"function": true, "var": true, "let": true, "const": true, "new": true,
		"typeof": true, "instanceof": true, "in": true, "of": true, "catch": true,
		"try": true, "throw": true, "delete": true, "void": true, "await": true,
		"async": true, "yield": true, "this": true, "super": true, "class": true,
		"max": true, "min": true, "abs": true, "round": true, "floor": true,
		"ceil": true, "toFixed": true, "join": true, "map": true, "filter": true,
		"reduce": true, "forEach": true, "slice": true, "split": true,
		"replace": true, "includes": true, "push": true, "some": true, "every": true,
		"find": true, "sort": true, "trim": true, "test": true, "match": true,
	}

	// 抠一个定义（函数或常量）的完整源码
	extract := func(name string) string {
		if funcNames[name] {
			return extractJSFunc(t, src, name)
		}
		if constNames[name] {
			return extractJSConst(t, src, name)
		}
		return ""
	}

	done := map[string]bool{}
	var order []string
	queue := append([]string{}, seeds...)

	for len(queue) > 0 {
		name := queue[0]
		queue = queue[1:]
		if done[name] || builtin[name] {
			continue
		}
		body := extract(name)
		if body == "" {
			continue
		}
		done[name] = true
		order = append(order, body)

		// 找 body 里的标识符引用：X( 形态 + 裸引用（const 值里）
		for _, m := range regexp.MustCompile(`\b([A-Za-z_][A-Za-z0-9_]*)\s*\(`).FindAllStringSubmatch(body, -1) {
			cand := m[1]
			if (funcNames[cand] || constNames[cand]) && !done[cand] && !builtin[cand] {
				queue = append(queue, cand)
			}
		}
		// const 定义里可能裸引用别的常量（如 BILL_MODEL_ALIAS）
		for _, m := range regexp.MustCompile(`\b([A-Z][A-Z0-9_]{2,})\b`).FindAllStringSubmatch(body, -1) {
			cand := m[1]
			if constNames[cand] && !done[cand] {
				queue = append(queue, cand)
			}
		}
	}
	return strings.Join(order, "\n")
}
