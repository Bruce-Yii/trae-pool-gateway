package upstream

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
