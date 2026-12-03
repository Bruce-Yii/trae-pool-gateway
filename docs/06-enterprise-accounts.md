# 06 企业 / 团队版账号（CN SaaS）

> 2026-12-02 实测：企业团队版账号可以像个人号一样反代，**模型推理走的是同一套 `llm_raw_chat` 端点**。
> 本文记录唯一一次跑通的完整路径，以及三个必须知道的坑。

## 结论先行

| 问题 | 答案 |
|---|---|
| 企业号能用现有网关吗 | **能**，实测 `200 success`，正常扣 credit |
| 需要企业专属域吗 | **不需要**。`console.enterprise.trae.cn` 只是控制台/agent 编排；模型推理仍走 `api5-normal.mchost.guru` |
| 需要复刻字节签名吗 | **不需要**。那是控制台类接口的要求，模型端点用 `Authorization: Bearer <accessToken>` |
| 网页能企业登录吗 | 不能。企业登录只在桌面端（含 SSO 专属域名） |

## 为什么第一次会失败

三个坑，按踩的顺序：

1. **字段名写错**：网关要 `accessToken` / `uid`，写成 `token` / `userId` 会被判成"只有 refreshToken"，随后走刷新链路失败。
2. **健康探测打错接口**：网关默认会查 `/trae/api/v2/ug/*`（积分/签到），**企业号没有这些端点**，返回 401 后被标记 `session_dead`，账号直接不可用。
3. **误判成"企业独立协议"**：看到 `saasBootConfig.apiHost = console.enterprise.trae.cn` 就以为模型也走这里。实际上模型推理在日志里是 `llm_raw_chat_v2`，打到 `api5-normal.mchost.guru` 返回 400（body 问题）而不是 401，说明鉴权早通过。

## 完整流程

### 1. 桌面端保持企业登录

客户端：`%APPDATA%\Trae CN\User\globalStorage\storage.json` 里的
`iCubeAuthInfo://icube.cloudide` 是加密的登录态（AES-128-CBC，前 6 字节头 + 32 字节随机块）。

用现成提取器（复用成熟项目，不自己写解密）：

```bash
# 来源：Echoqili/multi-checkin-dashboard/scripts/export_creds.js
# 该脚本 require 了 ./lib.js，主路径用不到，删掉那行即可
node export_creds.js --client "Trae CN" --out creds.json
```

输出字段：`token`(JWT) / `refreshToken` / `userId` / `host` / `deviceId` / `machineId` / `ideVersion`。

### 2. 转成网关的 auth 文件

网关 schema（来自上游 `internal/auth`）：

```json
{
  "account": { "uid": "<userId>", "enterpriseId": "<tenant_id>", "nickname": "enterprise" },
  "auth": {
    "accessToken": "<token>",
    "refreshToken": "<refreshToken>",
    "expiresAt": 1797407650,
    "domain": "trae.cn",
    "apiHost": "https://api5-normal.mchost.guru",
    "machineId": "<machineId>",
    "deviceId": "<deviceId>"
  }
}
```

- `expiresAt` 取 JWT 的 `exp`（`creds.json` 里没有，需自己解 JWT 第二段）
- `enterpriseId` 取 `storage.json` 解密后 `account.tenant_id`
- 存为 `auths/trae-<userId>.json`，权限 600

### 3. 关掉会打 ug 接口的三个定时任务

```bash
jq '.schedule.checkin_enabled=false |
    .schedule.balance_refresh_enabled=false |
    .schedule.keepalive_enabled=false' config/config.json > /tmp/c.json && mv /tmp/c.json config/config.json
```

> 不关的后果：启动即 401 → 账号被标 `session_dead` → 面板看得到、请求全失败。
> 代价：企业号面板里看不到积分显示（本来也没有对应口径）。

### 4. 启动并验证

```bash
pkill -x tw2api; nohup ./app/tw2api -config config/config.json > data/tw2api.log 2>&1 &
sleep 5

# 模型列表
curl -s -H "Authorization: Bearer $(jq -r .api_key config/config.json)" \
  http://127.0.0.1:7864/v1/models | jq '.data | length'     # 实测 55

# 真实对话
curl -s -X POST http://127.0.0.1:7864/v1/chat/completions \
  -H "Authorization: Bearer $(jq -r .api_key config/config.json)" \
  -H 'Content-Type: application/json' \
  -d '{"model":"cn:Doubao-Seed-2.1-Turbo","messages":[{"role":"user","content":"只回复两个字：你好"}],"max_tokens":16}'
```

实测返回：`finish_reason=stop`、正文「你好」、`usage.total_tokens=89`，网关日志 `200 | credit=0.0280 | out=success`。

## 坑

| 坑 | 说明 |
|---|---|
| refreshToken 会被桌面端轮换 | 桌面端一直开着时会不断刷新，你导出的那份可能已过期。**要么关掉客户端再导出，要么每次导最新**。同一账号不要在多处同时刷新 |
| token 有效期 | JWT 约 14 天（实测 12-02 签发 → 12-16 到期）。到期后需重新导出，没有自动续期保障 |
| 企业隐私模式 | `saas_privacy_mode: on` 时管理员可见会话内容。若为本人企业可忽略，否则注意 |
| 模型命名 | 企业号返回的模型 id 带 `cn:` 前缀（如 `cn:Doubao-Seed-2.1-Turbo`），客户端填模型名时保持一致 |
| 不要开 keepalive | 保活会调企业号没有的接口，导致账号被判死。token 有效期内直接跑即可 |

## 与个人号的区别

| 项 | 个人号 | 企业/团队版 |
|---|---|---|
| 登录方式 | 网页 OAuth（手机号/邮箱） | 仅桌面端（企业登录/SSO） |
| 凭证来源 | 面板 OAuth 回调 | 桌面端 storage.json 解密 |
| 积分/签到接口 | 有 | **无**（需关闭相关定时任务） |
| 模型推理端点 | `api5-normal.mchost.guru` | **同一个** |
| 计费 | 积分 | 企业套餐额度（网关记 credit 数值正常） |

## 批量登录（实测通过，2026-12-02）

每个企业号在网页端可直接用「邮箱 + 密码」登录，无需验证码。已实现自动化：

```
Playwright 打开 console.enterprise.trae.cn/authorization?...loginScope=tob&code_challenge=...
  → 跳 /login：input[name=email] + input[type=password] + 勾 div.toc-checkbox-wrapper
  → 点 div.toc-btn-base「登录」→ 授权页点「继续使用此账号」
  → 本地回调 127.0.0.1:18200/authorize?...&userJwt={"Token","RefreshToken","TokenExpireAt"}
  → 直接写 auths/trae-<uid>.json（uid 取 JWT.data.user_id，企业 ID 取 userInfo.RoleInfo.TenantID）
```

单号约 20 秒。每号独立浏览器上下文 + 独立 device_id/machine_id/PKCE。

建议节奏：**一次 20 个，号间 delay 15~20 秒**（连续快速登录会被风控打回登录页）。
550 个约 28 批、累计 4~5 小时，可挂机；失败号自动记 `failed.txt` 下轮重试。

## 续期：走不通，靠定期重登

实测：网页登录拿到的 refreshToken 拿去调 `/trae/api/v3/oauth/ExchangeToken`（带 DeviceProof 签名）
返回 `20101 refresh token is invalid`——服务端把它绑在登录设备/会话上，换环境不可用。
桌面客户端导出的 refreshToken 同样失败（被客户端轮换掉）。

**结论**：accessToken 14 天到期后，重新批量登录一轮即可（脚本幂等，覆盖同名文件）。
建议每 **13 天**跑一次，留 1 天缓冲。

## 策略会被上游面板覆盖（重要）

实测发现：面板保存配置后，`config/config.json` 会被重写成上游默认值
（`max_in_flight` / `breaker_threshold` 从 2 变回 3），策略静默失效。
发现 `pool-guard` 报错时跑：

```bash
./scripts/apply-policy.sh
```
## 池子规模和滚动重登（不是"一次登 550 个"）

**库存 ≠ 并发。** 550 个号是库存，实际进池的只需要覆盖峰值并发：

- 每号 `max_in_flight=2`，20 个号 ≈ 40 并发，够十几个人重度用
- 建议池子 20~40 个，库存长期留存，用完一批换一批
- 池子上限可配：`TRAE_POOL_MAX=40 ./scripts/pool-guard.sh`（默认 12）

**滚动重登**（`work/relogin-due.js`，实测）：

```bash
node work/relogin-due.js --csv accounts.csv --cycle 13 --max 20
```

规则：状态文件里没有记录、或上次登录超过 13 天的号才会被挑出来，每次最多 20 个。
把账号清单分成 13 组，**每天跑一组**，token 到期时间自然错峰，永远不会出现"全员同时失效"。

运行记录在 `work/login-state.json`（email → 上次登录时间 / uid / 到期），gitignored。
## 隐私模式（租户级，必须保持开启）

`saas_privacy_mode` 是**租户设置**，不是按号开关：企业控制台开了，底下所有席位（含后续新登录的号）自动继承。

项目要求：**始终保持开启**。落地方式：

- `batch-login.js` 登录后解析回调里的 `userInfo.PrivacyMode`，不是 `true` 就**拒绝写 auths**（除非显式 `--allow-privacy-off`，不建议）
- `pool-guard.sh` 逐号检查 `auths/*.json` 的 `account.privacyMode`：为 `false` 直接判策略不通过；老文件没记录会给警告，重登一次补上
- 客户端/网关都改不了这个设置，只有企业管理员在 `console.enterprise.trae.cn` 能切换
## 企业网关 + 缓存（2026-12-03 实测）

**结论：企业号的缓存只挂在企业租户网关 `console.enterprise.trae.cn` 上，消费端 `api5-normal.mchost.guru` 恒 0%。**

实测（同一账号、同一 body、28k prompt）：

| 入口 | 第二次 cache_read | 扣费 |
|---|---|---|
| 消费端 | 0 | 0.78 |
| 企业租户端 | 28032 / 28044（99.9%） | 0.084 |

落地需要三件事：

1. `upstream.agent_host = "https://console.enterprise.trae.cn"`、`host_discovery = false`（已写进 `config/policy.jq`）
2. 模型名用**企业名录拼写**（`DeepSeek-V4.1-Flash`，大写；消费池是小写 `deepseek-v4.1-flash`）。企业名录可从客户端库 `model_config_cache` 表解出
3. 每请求必须带 `session_id`——企业网关缺失直接 4001，但内容不重要（随机 UUID 即可，缓存按前缀命中）。网关不发送这个字段，所以在它前面加了一个注入壳（`scripts/tenant-shim.py`，监听 7865 → 转发 7864；面板与 `/cost` 再转发到 7866 的 `panel-proxy.py`）

客户端（DSH 等）应指到 **7865** 而不是 7864。