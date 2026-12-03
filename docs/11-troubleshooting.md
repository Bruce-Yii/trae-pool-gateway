# 11 排障手册

按**症状**查。每条都给：怎么确认 → 原因 → 怎么修。

## 一、按 HTTP 状态码

### 4001 `We're sorry, the param is invalid`

**历史上出现过三种原因，按概率排：**

| # | 原因 | 确认方法 | 修复 |
|---|---|---|---|
| 1 | **请求走了 7864**（缺 `session_id`） | `curl` 打 7865 返回 200 而 7864 返回 4001 | 客户端 Base URL 改 7865 |
| 2 | 模型名不是企业池名录 | `GET /v1/models` 里搜这个名字，搜不到就是错的 | 用返回的 id |
| 3 | `config_name` 带了 `cn:` 前缀直连上游 | 只有自己写脚本直连才会遇到 | 上游要裸名（`DeepSeek-V4.1-Flash`） |

验证命令：

```bash
KEY="$(jq -r .api_key config/config.json)"
# 必须 200
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://127.0.0.1:7865/v1/chat/completions \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d '{"model":"cn:DeepSeek-V4.1-Flash","messages":[{"role":"user","content":"hi"}],"max_tokens":8}'
```

### 401 `invalid_api_key`

Key 没带或不对。用 `jq -r .api_key config/config.json` 取，注意别复制到引号。

### 429 `upstream_rejected`

不是限速，是**网关把上游错误包成了 429**。看响应里的 `message`：

- 含 `4001` → 见上条
- 含 `1005` → 额度不足，该号进冷却
- 含 `4008` → 上游限流，软冷却

### 502

注入壳连不上网关（7864 挂了）。`bash scripts/healthcheck.sh` 看进程；`bash scripts/start-all.sh` 拉起。

如果只有 `/panel/*` 502 而 `/v1/*` 正常 → 是 7866（面板代理）挂了，不是网关。
重启面板代理即可，模型不受影响：`bash scripts/start-all.sh --restart-panel`。

## 二、按现象

### `/healthz` 200，但一问就错

说明网关活着、上游拒绝。99% 是端点或模型名问题，见 4001 一节。

### Windows 上 `localhost:7865` 连不上（7864 正常）

WSL localhost 转发偶发失效（本机实测过两次）。

```powershell
wsl --shutdown
# 然后重新触发启动项，或手动跑：
wsl -e bash /mnt/d/.../scripts/start-all.sh
```

### 面板打不开 / 看板打不开

**先分清是哪个端口。** 面板走 **7866**（面板代理），7865 只是把它转发过去：

```
7864  网关本体，自带上游原版面板（没有补丁：显示积分、无免登录、倍率列全 —）
7865  注入壳，/panel/* 与 /cost* 转发给 7866
7866  面板代理 panel-proxy.py —— 面板补丁 + /cost 看板都在这里
```

按顺序查：

```bash
# 1) 面板代理在不在（这是"面板打不开"的第一嫌疑人）
curl -s -o /dev/null -w '7866/panel/ -> %{http_code}\n' http://127.0.0.1:7866/panel/
curl -s -o /dev/null -w '7866/cost   -> %{http_code}\n' http://127.0.0.1:7866/cost

# 2) 转发层在不在
curl -s -o /dev/null -w '7865/panel/ -> %{http_code}\n' http://127.0.0.1:7865/panel/

# 3) 网关本体在不在
curl -s -o /dev/null -w '7864/healthz -> %{http_code}\n' http://127.0.0.1:7864/healthz
```

| 结果 | 结论 | 修 |
|---|---|---|
| 7866 000、7865/7864 200 | **面板代理挂了**（`healthcheck.sh` 不查它，所以会全绿） | `bash scripts/start-all.sh --restart-panel` |
| 7866 200、7865 502 | 7865 转发失败（7866 刚好在这一刻挂/重启） | 再打一次；仍 502 → 重启面板代理 |
| 7866 000、7865 000 | 7865 也挂了 | `bash scripts/start-all.sh` |
| 7864 000 | 网关本体挂了，7865 的 `/v1` 也会 502 | `bash scripts/start-all.sh` |
| 7866/panel/ 200 但页面没样式/没补丁 | 面板 JS 注入失败 | 看 `data/panel-proxy.log` |
| 全部 200 但浏览器打不开 | 浏览器问题，或用了 `https`（面板是 http） | 换 http |

⚠ **不要用 `7866/healthz` 判断面板是否正常**：那个路径会被代理回 7864，
7864 的 200 会原样返回，看起来「正常」但其实补丁链路没验到。要测就测 `7866/panel/`。

**改完面板相关代码只重启 7866**，别重启 7865——那会打断正在跑的模型请求：

```bash
bash scripts/start-all.sh --restart-panel
```

### 缓存命中一直是 0

先确认三件事：

1. 走的是不是 7865（7864 在企业网关上必然 0）
2. 模型是不是企业池名录
3. 前缀是否稳定（同一会话、同一 system、同一历史）

验证：

```bash
KEY="$(jq -r .api_key config/config.json)"
BODY='{"model":"cn:DeepSeek-V4.1-Flash","max_tokens":8,"messages":[{"role":"user","content":"'$(printf 'x%.0s' {1..3000})'"}]}'
for i in 1 2; do
  curl -s -X POST http://127.0.0.1:7865/v1/chat/completions \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' -d "$BODY" \
  | jq -c '{prompt:.usage.prompt_tokens, cached:.usage.cached_tokens}'
done
```

第二次 `cached` 应接近 `prompt`（实测 28k 时 99.9%）。仍为 0 → 查 [`07-local-operation.md`](07-local-operation.md) 的验证口径。

### 模型列表是空的 / 少了模型

网关启动时拉名录失败（网络或上游变更）。

```bash
# 看启动日志里 domains 与 models 相关行
grep -E 'domains|models' data/tw2api.log | tail -20
```

名录来自企业网关 `batch_get_detail_param`，网络不通就空。重启网关重试。

### 开机后服务没起来

1. 启动项是否存在：`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\trae-pool-gateway.vbs`
2. 是否登录了 Windows（没登录不会跑）
3. 手动跑一次 `wsl -e bash .../scripts/start-all.sh` 看输出

### 号池里某个号一直失败

```bash
bash scripts/healthcheck.sh          # 看池子
# 面板 → 账号池 → 该号 状态/错误数
```

- 额度耗尽（1005）→ 从库存补
- 401 → token 过期，重新登录该号
- 4001 且其它号正常 → 这个号的凭证坏了，重登

### 面板保存配置后策略回退

上游面板会写默认值（`max_in_flight` 变 3 等）。

```bash
bash scripts/apply-policy.sh
bash scripts/pool-guard.sh
```

## 三、自检顺序（永远先跑这个）

```bash
bash scripts/healthcheck.sh
```

输出五段：服务 / 注入壳 / 池子 / 策略 / 提示。哪段 ✗ 就从哪查。

⚠ **`healthcheck.sh` 不检查 7866（面板代理）**，面板挂了它可能全绿。跑完再补一句：

```bash
curl -s -o /dev/null -w 'panel(7866) -> %{http_code}\n' http://127.0.0.1:7866/panel/
```

## 四、收集现场

出问题时要留的证据：

```bash
tail -100 data/tw2api.log            # 请求日志（含 rid/model/credit）
tail -50 data/tenant-shim.log        # 壳日志（7865）
tail -50 data/panel-proxy.log        # 面板代理日志（7866）—— 面板问题先看这个
bash scripts/healthcheck.sh > /tmp/hc.txt 2>&1
jq -c '.agent_host, .listen' config/config.json
```
