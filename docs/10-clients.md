# 10 客户端接入


**两个端口都能用，Base URL 用哪个都行**：

| 端口 | 角色 | 说明 |
|---|---|---|
| **7865** | **兼容入口（推荐给既有客户端）** | `scripts/port-alias.py` 纯 TCP 中继到 7864。DSH 等既有客户端配的都是这个，**不用改** |
| 7864 | 规范入口 | 网关本体，面板也在这（`/panel/`） |

7865 原本是 `scripts/tenant-shim.py`（发 `session_id` 的壳）。2026-12-04 该功能编进
`app/tw2api` 后壳被删，但客户端配置全指向 7865，删了就连不上 —— 所以现在用中继接回来。
**7865 只是转发，不参与任何业务逻辑；出问题看 7864 的日志即可。**

## 先记住两行

```
Base URL : http://<主机>:7865/v1     ← 7865 和 7864 都行
API Key  : config/config.json 的 api_key
```

`7864` 是网关本体（面板、内部调用），**客户端不要直连**：企业号缺 `session_id` 会被上游拒成 `4001`。
个人号直连 7864 能通，但没有缓存。

远程访问（tailnet）时把主机换成 `<主机名>.ts.net`，端口仍是 7865（或 7864）。

## 支持的协议

| 协议 | 端点 | 鉴权头 |
|---|---|---|
| OpenAI Chat Completions | `POST /v1/chat/completions` | `Authorization: Bearer` |
| OpenAI Responses（Codex） | `POST /v1/responses` | `Authorization: Bearer` |
| Anthropic Messages（Claude Code） | `POST /v1/messages` 或 `/messages` | `x-api-key` |
| 模型列表 | `GET /v1/models` | 同上 |

## 各客户端填法

### Cherry Studio / ChatBox / ChatWise

- 类型：OpenAI 兼容
- Base URL：`http://127.0.0.1:7864/v1`
- API Key：`config/config.json` 里的 `api_key`
- 模型：点「获取模型列表」，选 `cn:` 开头的

### Cline / Roo Code（VS Code 插件）

- Provider：OpenAI Compatible
- Base URL：`http://127.0.0.1:7864/v1`
- Model ID：`cn:DeepSeek-V4.1-Flash`（或其他企业池模型）

### Claude Code

```bash
export ANTHROPIC_BASE_URL="http://127.0.0.1:7865"
export ANTHROPIC_API_KEY="<你的 api_key>"
claude
```

注意 base 填到根（不带 `/v1`），Claude Code 自己拼 `/v1/messages`。

### Codex CLI

`~/.codex/config.toml`：

```toml
[model_providers.trae]
name = "trae"
base_url = "http://127.0.0.1:7864/v1"
wire_api = "responses"        # Codex 0.84+ 只认 responses
env_key = "TRAE_API_KEY"
```

```bash
export TRAE_API_KEY="<你的 api_key>"
```

### DSH（Desktop / CLI）

`profiles/<profile>/cordis.patch.yml` 的 provider 段：

```yaml
      trae:
        apiKeyEnv: TRAE_API_KEY
        api: openai-completions
        compat:
          promptCacheKeyMode: enabled      # 让 DSH 发 prompt_cache_key（会话粘性用）
          sendSessionAffinityHeaders: true
          sessionAffinityFormat: openai
        baseURL: http://localhost:7864/v1
        models:
          - id: cn:DeepSeek-V4.1-Flash-1017-max
            name: DeepSeek-V4.1-Flash-1017
            contextWindow: 1000000
            maxTokens: 32000
```

`compat` 那三行是可选的，但加上之后 DSH 会带 `prompt_cache_key`，会话粘性更准。

### curl / 脚本

```bash
KEY="$(jq -r .api_key config/config.json)"

curl -s http://127.0.0.1:7864/v1/chat/completions \
  -H "Authorization: Bearer $KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"cn:DeepSeek-V4.1-Flash","messages":[{"role":"user","content":"你好"}]}' \
  | jq -r '.choices[0].message.content'
```

## 模型怎么选

`GET /v1/models` 返回企业池 46 个模型。常用：

| 模型 | 上下文 | 特点 |
|---|---|---|
| `cn:DeepSeek-V4.1-Flash` | 200k | 便宜、快，适合日常 |
| `cn:DeepSeek-V4.1-Flash-1017-max` | 1M | 长上下文 |
| `cn:Doubao-Seed-2.1-pro` | 256k | 综合能力 |
| `cn:kimi-k3.1-pro` | 200k | 长文本 |
| `cn:glm-5.3` | 200k | 通用 |
| `cn:minimax-m3.1-flash` | 200k | **唯一能调思考档位的之一** |
| `cn:step-5-preview` | 200k | 另一个能调档的 |

模型名**必须带 `cn:` 前缀**（或完全按 `/v1/models` 返回的写）。手写消费池名（如 `deepseek-v4.1-flash`）在企业池不存在。

## 常见接入问题

| 现象 | 原因 | 处置 |
|---|---|---|
| `4001 param is invalid` | 二进制没打 `session_id` 补丁 | 用发布方给的二进制，或 `bash scripts/build-patched.sh` |
| `invalid_api_key` | Key 不对 | 从 `config/config.json` 复制 |
| `unknown model` | 模型名不在企业池 | 用 `/v1/models` 的 id |
| 流式无输出但 200 | 上游拒绝帧被包成 200 | 查 `data/tw2api.log` |
| 缓存命中 0 | 前缀总在变 / 换号 | 见 [`08-thinking-effort.md`](08-thinking-effort.md) 与 [`07-local-operation.md`](07-local-operation.md) |
| Claude Code 报 404 | base URL 多写了 `/v1` | 填 `http://host:7865` |

## 给多人用

上游只有一个 `api_key`（源码里没有多 Key 机制），所以所有使用者共用同一个 Key。

- 走 tailnet，不开公网端口
- 每个使用者装自己的 tailscale 设备
- 面板地址只给管理员
