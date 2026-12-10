package upstream

import "testing"

// TestCutCapPriority 验证「手写表优先于模型表」这个判定顺序。
//
// 背景（2026-12-10）：TRAE 的 max_output_tokens **不可信** ——
// 声明 32000 的模型实际截在 16000。所以实测攒出来的手写表是权威，
// 模型表只在手写表没登记时兜底。
func TestCutCapPriority(t *testing.T) {
	SetCatalog([]ModelInfo{
		{ID: "minimax-m4", MaxTokens: 16000},
		{ID: "DeepSeek-V4.1-Flash-1017", MaxTokens: 32000}, // 声明 32000
		{ID: "glm-5.4", MaxTokens: 16000},
		{ID: "unregistered-model", MaxTokens: 8000}, // 手写表没有，走模型表
	})
	cases := []struct {
		model string
		want  int
		why   string
	}{
		// 手写表有 → 用手写表（实测值），**无视模型表声明**
		{"minimax-m4__max", 16000, "手写表登记 16000"},
		{"minimax-m4", 16000, "手写表登记 16000"},
		{"DeepSeek-V4.1-Flash-1017__max", 16000, "手写表登记 16000，模型表说 32000 是虚高"},
		{"glm-5.3__max", 16000, "手写表登记 16000"},
		// 手写表没有 → 用模型表，但不超过默认
		{"unregistered-model", 8000, "模型表 8000 < 默认 32000，取 8000"},
		{"totally-unknown", 32000, "两边都没有 → 默认"},
	}
	for _, c := range cases {
		body := []byte(`{"model":"` + c.model + `"}`)
		got := cutCapFor(body)
		if got != c.want {
			t.Errorf("cutCapFor(%s) = %d, want %d（%s）", c.model, got, c.want, c.why)
		}
	}
}

// TestCapFromCatalogExactMatch 验证模型表匹配不做前缀匹配。
// `DeepSeek-V4.1-Flash-1017` 和 `DeepSeek-V4.1-Flash` 是不同模型，串了会拿错上限。
func TestCapFromCatalogExactMatch(t *testing.T) {
	SetCatalog([]ModelInfo{
		{ID: "DeepSeek-V4.1-Flash", MaxTokens: 8000},
		{ID: "DeepSeek-V4.1-Flash-1017", MaxTokens: 32000},
	})
	if got := capFromCatalog("DeepSeek-V4.1-Flash-1017"); got != 32000 {
		t.Errorf("精确匹配失败：got %d, want 32000", got)
	}
	if got := capFromCatalog("DeepSeek-V4.1-Flash"); got != 8000 {
		t.Errorf("精确匹配失败：got %d, want 8000", got)
	}
	if got := capFromCatalog("DeepSeek-V4.1"); got != 0 {
		t.Errorf("前缀不该命中：got %d, want 0", got)
	}
}
