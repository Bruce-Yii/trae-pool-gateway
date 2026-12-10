// 复现网关的出站请求（用网关自己的 internal 包），打印真实 body。
//
// 目的：定位「网关 4220、直连 200」的差异。之前已排除 TLS 指纹（Python / Go std /
// uTLS Chrome_133 三种都能通），所以差异一定在请求内容本身。
//
// 用法（在 work/upstream-src 下）：
//   go run ./cmd/probebody ../../auths/trae-440287232.json "DeepSeek-V4.1-Flash-1017"
package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"time"

	"traework2api/internal/auth"
	"traework2api/internal/upstream"
)

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "用法: probebody <authfile> <model>")
		os.Exit(2)
	}
	raw, err := os.ReadFile(os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, "读文件失败:", err)
		os.Exit(2)
	}
	a, err := auth.Parse(raw)
	if err != nil {
		fmt.Fprintln(os.Stderr, "解析 auth 失败:", err)
		os.Exit(2)
	}
	model := os.Args[2]

	// 构造和 handler 一样的 body（OpenAI 格式）
	body, _ := json.Marshal(map[string]any{
		"model": model,
		"messages": []any{
			map[string]any{"role": "user", "content": []any{
				map[string]any{"type": "text", "text": "hi"},
			}},
		},
		"max_tokens": 16,
		"stream":     false,
	})

	// R42 复刻：**不加 config_name**（走积分通道），其余与网关照常
	prepared := upstream.PrepareBody(body)

	var obj map[string]any
	json.Unmarshal(prepared, &obj)
	fmt.Println("=== PrepareBody 之后的 body ===")
	fmt.Println(string(prepared))
	fmt.Println()
	fmt.Printf("=== 关键字段 ===\n")
	for _, k := range []string{"model", "config_name", "function", "stream", "session_id"} {
		v, has := obj[k]
		if has {
			fmt.Printf("  %-14s = %v\n", k, v)
		} else {
			fmt.Printf("  %-14s = <不存在>\n", k)
		}
	}
	fmt.Println()

	c := upstream.New()
	// 打印实际出站基址：网关 DBG 日志显示它连 console.enterprise.trae.cn，
	// 而这里如果连 api5-normal.mchost.guru，两个「同代码不同结果」就有了解释。
	cn, intl, src, at := c.AgentHosts()
	fmt.Printf("agentHosts: cn=%s intl=%s source=%s at=%s\n", cn, intl, src, at.Format("15:04:05"))
	rc, status, respBody, err := c.ChatStream(a, prepared)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ChatStream 传输错误: %v\n", err)
		os.Exit(1)
	}
	if rc != nil {
		defer rc.Close()
	}
	fmt.Printf("=== 响应 ===\nHTTP %d  body=%d 字节\n", status, len(respBody))
	if rc != nil {
		b, _ := io.ReadAll(io.LimitReader(rc, 1200))
		fmt.Printf("SSE 前 1200 字节:\n%s\n", string(b))
	} else {
		fmt.Printf("响应体: %s\n", string(respBody))
	}
	_ = time.Now
}
