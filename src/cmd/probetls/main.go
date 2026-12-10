package main

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"time"

	utls "github.com/refraction-networking/utls"
)

func main() {
	raw, _ := os.ReadFile(os.Args[1])
	var af struct {
		Auth struct {
			AccessToken string `json:"accessToken"`
			DeviceID    string `json:"deviceId"`
			MachineID   string `json:"machineId"`
		} `json:"auth"`
		Account struct{ Nickname string `json:"nickname"` } `json:"account"`
	}
	json.Unmarshal(raw, &af)
	tok := af.Auth.AccessToken

	body, _ := json.Marshal(map[string]any{
		"model": "DeepSeek-V4.1-Flash-1017",
		"messages": []any{map[string]any{"role": "user", "content": []any{map[string]any{"type": "text", "text": "hi"}}}},
		"max_tokens": 16, "stream": false,
		"session_id": fmt.Sprintf("probe-%d", time.Now().UnixNano()),
		"function": "chat_v3",
	})

	// uTLS 伪造指纹（与网关同一机制：UTLSIdToSpec + ALPN 收窄成 http/1.1）
	dial := func(network, addr string) (net.Conn, error) {
		tcp, err := net.DialTimeout(network, addr, 20*time.Second)
		if err != nil {
			return nil, err
		}
		spec, err := utls.UTLSIdToSpec(utls.HelloChrome_133)
		if err != nil {
			return nil, err
		}
		// ALPN 换成 http/1.1（照抄网关 specWithALPN 的做法）
		found := false
		for i := range spec.Extensions {
			if _, ok := spec.Extensions[i].(*utls.ALPNExtension); ok {
				spec.Extensions[i] = &utls.ALPNExtension{AlpnProtocols: []string{"http/1.1"}}
				found = true
			}
		}
		if !found {
			spec.Extensions = append(spec.Extensions, &utls.ALPNExtension{AlpnProtocols: []string{"http/1.1"}})
		}
		cfg := &utls.Config{ServerName: "api5-normal.mchost.guru", MinVersion: tls.VersionTLS12}
		u := utls.UClient(tcp, cfg, utls.HelloCustom)
		if err := u.ApplyPreset(&spec); err != nil {
			return nil, err
		}
		if err := u.Handshake(); err != nil {
			return nil, err
		}
		return u, nil
	}
	tr := &http.Transport{DialTLS: dial, ForceAttemptHTTP2: false}
	client := &http.Client{Transport: tr, Timeout: 60 * time.Second}

	req, _ := http.NewRequest("POST", "https://api5-normal.mchost.guru/api/agent/v3/llm_utils_chat", bytes.NewReader(body))
	h := req.Header
	h.Set("Content-Type", "application/json"); h.Set("Accept", "*/*")
	h.Set("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) TraeCN/1.107.1 Chrome/142.0.7444.235 Electron/39.2.7 Safari/537.36")
	h.Set("Authorization", "Cloud-IDE-JWT "+tok); h.Set("X-Ide-Token", tok)
	h.Set("X-App-Id", "6eefa01c-1036-4c7e-9ca5-d891f63bfcd8")
	h.Set("X-App-Version", "3.4.11"); h.Set("X-App-Version-Code", "20260924")
	h.Set("X-Ide-Version", "3.4.11"); h.Set("X-Ide-Version-Code", "20260924")
	h.Set("X-Ide-Version-Type", "stable"); h.Set("X-Device-Type", "windows")
	h.Set("X-Device-Cpu", "Intel"); h.Set("X-OS-Version", "Windows 11 Pro"); h.Set("X-Device-Brand", "83DG")
	if af.Auth.DeviceID != "" { h.Set("X-Device-Id", af.Auth.DeviceID) }
	if af.Auth.MachineID != "" { h.Set("X-Machine-Id", af.Auth.MachineID) }
	h.Set("X-Harness", "1"); h.Set("X-Agent-Host-Type", "0")
	h.Set("X-Bridge-Transport", "aha"); h.Set("X-Lgw-Req-Sdk-Type", "3")
	h.Set("Package-Type", "stable_cn"); h.Set("X-User-Region", "CN")
	h.Set("X-Lscbd-Aid", "787976"); h.Set("X-Lscbd-Platform", "windows"); h.Set("X-SS-DP", "787976")
	h.Set("App-Version", "3.4.11")
	h.Set("Referer", "https://trae-api-cn.mchost.guru/api/agent/v3/llm_utils_chat")
	h.Set("Accept-Encoding", "gzip")

	fmt.Printf("账号 %s  uTLS HelloChrome_133\n", af.Account.Nickname)
	resp, err := client.Do(req)
	if err != nil { fmt.Fprintln(os.Stderr, "请求失败:", err); os.Exit(1) }
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	txt := string(b)
	fmt.Printf("HTTP %d  %d 字节\n", resp.StatusCode, len(b))
	if strings.Contains(txt, "event:error") {
		fmt.Printf("业务错误: %s\n", strings.ReplaceAll(txt[:min(300,len(txt))], "\n", " "))
	} else if strings.Contains(txt, "event:output") {
		fmt.Println("结果: 能调通")
	} else {
		fmt.Printf("响应: %s\n", strings.ReplaceAll(txt[:min(300,len(txt))], "\n", " "))
	}
}
func min(a,b int) int { if a<b {return a}; return b }
