# 08 思考强度（reasoning effort）：能力边界与抓包结论

结论先行：**官方客户端能调，我们这条反代链路不能。原因是协议通道不同，不是配置问题。**

## 一、客户端确实能调（2026-12-03 抓包确认）

Trae CN 客户端在模型卡片里提供「思考强度」三档：**轻 / 高 / 极高**。

客户端本地库（解密后的 `plain_main.db`）里存着用户选择：

```
chat_turn.context                  → "reasoning_effort_level":"high"
chat_message.user_message_context  → "reasoning_effort_level":"high"
```

字段名是 **`reasoning_effort_level`**（带 `_level`），不是 `reasoning_effort`。

同一模型在不同档位下 `reasoning_tokens` 差异明显（客户端 9 轮记录：254 / 85 / 474 / 1221 / 1855 / 1590 / 1240），证明档位真实生效。

## 二、为什么反代拿不到

frida hook 网络进程（pid 加载 `aha_net.dll` / `sscronet.dll`）抓到主聊天请求：

```
URL            : https://console.enterprise.trae.cn/api/agent/v3/create_agent_task
Method         : POST
Content-Length : 40392            ← 40KB 请求体
Content-Type   : application/json
X-Request-Pin  : 39d8610208670dae  ← 加密载荷伴随头
X-Requested-At : 1796234826        ← 同上
User-Agent     : TraeClient/TTNet
```

**`X-Request-Pin` + `X-Requested-At` 意味着请求体是加密的**（X-Medusa / X-Helios）。上游网关源码对此有明确注释：

> 故意不发 x-request-pin / x-requested-at：这两个是客户端**加密载荷**的伴随头。本仓发明文 body，带上它们上游会按密文去解 → `base64 decode failed`。

所以：

| | 官方客户端 | 我们的反代 |
|---|---|---|
| 通道 | `create_agent_task`（agent 协议） | `llm_utils_chat`（明文 chat 协议） |
| 请求体 | **加密**（40KB 密文） | 明文 JSON |
| 思考档位 | ✅ 在密文里，服务端解密后生效 | ❌ 链路不解析该字段 |

## 三、实测排除过程（避免后人重做）

对 `llm_utils_chat`（`solo_work_lite` / `solo_work_remote` 两个 function）做过：

1. **非法值探针**：`reasoning_effort` / `reasoning_effort_level` / `thinking` / `reasoning` 全部传 `INVALID_XYZ` → 上游一律 **200 不报错**，说明这些字段在这条链路上不被解析。
2. **重复测量**：同一题目各档 3 次，`reasoning_tokens` 中位数 58~63，差异在噪声内。
3. **直连企业网关**：绕过本仓网关，同样无效。

结论：不是网关丢字段，是 `llm_utils_chat` 通道本身不支持档位。

## 四、目前能用的档位

只有**模型详情里带 `options` 的模型**才能调，企业池 46 个模型里只有 4 个：

| 模型 | 可选档位 | 映射 |
|---|---|---|
| `cn:minimax-m3.1-flash` / `-max` | light / high / extra_high | DSH: low→light, high→high, xhigh→extra_high |
| `cn:step-5-preview` / `-max` | light / high | DSH: low→light, high→high |

实测（minimax）：`extra_high` 的 reasoning_tokens 是默认的 **2.3 倍**（229 vs 100），档位真实生效。

DSH 里已按上表配好 `reasoningEfforts`（`cordis.patch.yml` 的 `trae` provider）。

## 五、想要 V4.1 档位怎么办

只能复刻加密 + agent 协议。现成项目：

- `ProjectEio/trae2api`（Go，11★，2026-07 停更）：README 明说实现了与客户端一致的 AES-256-GCM 加密、`create_agent_task` / `commit_toolcall_result`、history_id 复用与缓存命中。风险：停更、只支持 Anthropic Messages、企业号未验证。
- 自研：数天工作量，不推荐。

**当前决定（2026-12-03）：接受现状。** 网关侧固定默认档；需要深思考时用官方客户端跑。

## 六、抓包方法（可复现）

```bash
# Windows 需要 frida 16.x（17.x 在本机 Cabinet.dll 注入失败）
python -m pip install "frida==16.5.9" "frida-tools==13.7.0"

# 1. 找加载 aha_net.dll 的网络进程
#    通常是 --type=utility --utility-sub-type=network.mojom.NetworkService
# 2. hook AhaNet_fetch（aha_net.dll 导出），dump 参数指针两层
# 3. 在客户端发一条消息，观察 Content-Length 与 X-Request-Pin 头
```

脚本见 `work/frida-hook-both.py`（不进仓库，含 hook 逻辑）。

**注意**：frida 降级会影响其它使用 frida 17 API 的 Python 项目，恢复用 `python -m pip install -U frida frida-tools`。
