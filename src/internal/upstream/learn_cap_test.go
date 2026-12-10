package upstream

import "testing"

// TestLearnCapAutoDetect 验证「未登记的截断上限」能被运行时自动学习。
//
// 前提（2026-12-10 收紧后）：**模型表必须也确认这个上限**。
// 光凭「停在整千 + stop」不够 —— 裸名 glm-5.3 实测能出 21569，
// 正常长回复停在 16000 会被误判成截断并续写（白烧上下文）。
func TestLearnCapAutoDetect(t *testing.T) {
	// 模型表声明 minimax-m4 = 16000，但手写表漏登记 → cutCap 回落 32000
	SetCatalog([]ModelInfo{{ID: "minimax-m4", MaxTokens: 16000}})

	r := &ContinueReader{
		cutCap:    soloCutCapDefault, // 32000
		segTok:    16000,             // 实测截断点，与模型表一致
		segBudget: maxContinueSegments,
		body:      []byte(`{"model":"minimax-m4"}`),
	}

	if r.hitCap() {
		t.Fatalf("学习前 hitCap 应为 false（cutCap=%d, segTok=%.0f）", r.cutCap, r.segTok)
	}
	if !r.learnCap("stop") {
		t.Fatalf("learnCap 应返回 true（整千 + stop + 低于 cap + 模型表一致）")
	}
	if r.cutCap != 16000 {
		t.Errorf("learnCap 后 cutCap = %d, want 16000", r.cutCap)
	}
	if !r.hitCap() {
		t.Errorf("学习后 hitCap 应为 true（cutCap=%d, segTok=%.0f）", r.cutCap, r.segTok)
	}
}

// TestLearnCapRejectsCatalogMismatch 验证「模型表不一致就不学」。
//
// 反例来源：原测试 TestContinueReaderVariantCap —— 裸名 glm-5.3 能输出 21569，
// 停在 16000 不是硬上限。如果模型表没声明 16000，学了就是误判。
func TestLearnCapRejectsCatalogMismatch(t *testing.T) {
	cases := []struct {
		name      string
		catalog   []ModelInfo
		model     string
		segTok    float64
		wantLearn bool
		why       string
	}{
		{
			name:      "模型表没这个模型",
			catalog:   nil,
			model:     "glm-5.3",
			segTok:    16000,
			wantLearn: false,
			why:       "模型表没声明，不能凭整千就学（裸名可能能出更多）",
		},
		{
			name:      "模型表声明 32000 但停在 16000",
			catalog:   []ModelInfo{{ID: "DeepSeek-V4.1-Flash-1017", MaxTokens: 32000}},
			model:     "DeepSeek-V4.1-Flash-1017",
			segTok:    16000,
			wantLearn: false,
			why:       "模型表说 32000，16000 不是它声明的上限 —— 这种情况只能靠手写表",
		},
		{
			name:      "模型表声明 16000 且停在 16000",
			catalog:   []ModelInfo{{ID: "minimax-m4", MaxTokens: 16000}},
			model:     "minimax-m4",
			segTok:    16000,
			wantLearn: true,
			why:       "两边一致，可信",
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			SetCatalog(c.catalog)
			r := &ContinueReader{
				cutCap:    soloCutCapDefault,
				segTok:    c.segTok,
				segBudget: maxContinueSegments,
				body:      []byte(`{"model":"` + c.model + `"}`),
			}
			got := r.learnCap("stop")
			if got != c.wantLearn {
				t.Errorf("learnCap = %v, want %v（%s）", got, c.wantLearn, c.why)
			}
			if !c.wantLearn && r.cutCap != soloCutCapDefault {
				t.Errorf("不该学习时 cutCap 不该变：%d", r.cutCap)
			}
		})
	}
}

// TestLearnCapRejects 验证不该学习的基本情况（与模型表无关的判据）。
func TestLearnCapRejects(t *testing.T) {
	SetCatalog([]ModelInfo{{ID: "m", MaxTokens: 16000}})
	cases := []struct {
		name   string
		finish string
		segTok float64
		cutCap int
		why    string
	}{
		{"非 stop 收尾", "length", 16000, 32000, "上游已明说截断，不需要猜"},
		{"非整千", "stop", 15347, 32000, "自然收尾，不是硬上限"},
		{"太小", "stop", 5000, 32000, "低于 8000 不当作 cap"},
		{"等于现有 cap", "stop", 32000, 32000, "没有新信息"},
		{"高于现有 cap", "stop", 40000, 32000, "超过已知 cap 不是「下调」"},
	}
	for _, c := range cases {
		r := &ContinueReader{
			cutCap:    c.cutCap,
			segTok:    c.segTok,
			segBudget: maxContinueSegments,
			body:      []byte(`{"model":"m"}`),
		}
		if r.learnCap(c.finish) {
			t.Errorf("%s：不该学习（finish=%s segTok=%.0f cutCap=%d），但返回 true",
				c.name, c.finish, c.segTok, c.cutCap)
		}
		if r.cutCap != c.cutCap {
			t.Errorf("%s：cutCap 不该变（%d → %d）", c.name, c.cutCap, r.cutCap)
		}
	}
}

// TestLearnCapRecalcsSegBudget 验证 cap 变小后段数预算按新 cap 重算。
func TestLearnCapRecalcsSegBudget(t *testing.T) {
	SetCatalog([]ModelInfo{{ID: "m", MaxTokens: 16000}})
	r := &ContinueReader{
		cutCap:    32000,
		limitTok:  32000,
		segTok:    16000,
		segBudget: 1, // 原 cap=32000 时 ceil(32000/32000)=1
		body:      []byte(`{"model":"m"}`),
	}
	if !r.learnCap("stop") {
		t.Fatalf("应该学习（模型表一致）")
	}
	if r.segBudget < 2 {
		t.Errorf("cap 降到 16000 后段数预算应 >= 2，实际 %d", r.segBudget)
	}
}
