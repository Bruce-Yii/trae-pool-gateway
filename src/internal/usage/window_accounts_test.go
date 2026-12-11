package usage

import (
	"testing"
	"time"
)

// TestSnapshotIncludesAccountsOutsideWindow 验证「窗口外有消费的账号」也出现在
// ByAccount 里，且 Life 带着全历史金额。
//
// ## 这是 2026-12-11 查出来的真实 bug
//
// 症状：账号池面板 44 个号显示「没花过钱」（credits_yuan=null → 前端按满额 ¥40 渲染），
// 但台账里每个都花了近 ¥40。面板「剩余额度 ¥2014」虚高，真实可用接近 ¥0。
//
// 根因：ByAccount 只含窗口内有记录的账号，72 小时内没调用的号压根不在列表里，
// panel.go 的 rows 循环找不到它 → CreditsYuan 保持 nil。
//
// 修法：把全历史里有记录的账号补进 ByAccount（Agg 零值，Life 有值）。
func TestSnapshotIncludesAccountsOutsideWindow(t *testing.T) {
	r := New("")
	now := time.Now()

	// u1 最近有调用（窗口内）
	r.Add(now, "u1", "glm-5.2", delta(100, 50, 150, 100), true)
	// u2 只有 100 小时前的调用（窗口外）—— 这正是漏掉的那类
	r.Add(now.Add(-100*time.Hour), "u2", "glm-5.2", delta(1000, 500, 1500, 200), true)

	win := r.Snapshot(72, nil)

	// 窗口内应该只有 u1 有 Agg 数据
	var u1, u2 *KeyedAgg
	for i := range win.ByAccount {
		switch win.ByAccount[i].Key {
		case "u1":
			u1 = &win.ByAccount[i]
		case "u2":
			u2 = &win.ByAccount[i]
		}
	}

	if u1 == nil {
		t.Fatal("u1 应出现在 ByAccount 里")
	}
	if u2 == nil {
		t.Fatal("u2 虽在窗口外，但有全历史消费，必须出现在 ByAccount 里" +
			"（否则面板把它当新号，显示满额 ¥40）")
	}

	// u2 的窗口内 Agg 应为零（它 72 小时内没调用）
	if u2.Requests != 0 {
		t.Errorf("u2 窗口内请求数应为 0，实际 %d", u2.Requests)
	}
	// u2 的 Life 必须带着全历史数据
	if u2.Life == nil {
		t.Fatal("u2 的 Life 必须非 nil（全历史口径）")
	}
	if u2.Life.Requests != 1 {
		t.Errorf("u2 全历史请求数应为 1，实际 %d", u2.Life.Requests)
	}
	if u2.Life.TotalTokens != 1500 {
		t.Errorf("u2 全历史 token 应为 1500，实际 %d", u2.Life.TotalTokens)
	}

	// u1 两个口径都该有值
	if u1.Life == nil || u1.Life.Requests != 1 {
		t.Errorf("u1 的 Life 应为 1 次请求，实际 %+v", u1.Life)
	}
}
