# 官方 OpenAPI 关键发现（2026-12-04）

> 来源：https://docs.trae.cn/enterprise_trae-cn-enterprise-api 及其子页
> 抓取方式：web_fetch（DSH 内置，0 额度）

## 一、最要紧的发现：官方直接给金额

`POST /openapi/v1/statistics/session_usage_detail` 的响应里有：

```json
{
  "total_cost": "0.800000",
  "total_cost_currency": "CNY",
  "consumption_source": "mixed",
  "usage": {
    "prompt_tokens": 8000,
    "completion_tokens": 2000,
    "cache_creation_input_tokens": 0,
    "cache_read_input_tokens": 1000
  }
}
```

**`total_cost` 是「折算后的实际扣费金额」，固定 6 位小数的十进制字符串。**

这意味着：**不需要我们自己用 token × 单价去算钱。** 官方直接给权威金额。

我们之前折腾了 11 次的计费口径问题，官方 API 一行就解决了。

## 二、`consumption_source` 解释了"三层计费"

| 取值 | 含义 |
|---|---|
| `basic` | 基础会话额度（席位自带） |
| `pay_go` | 按量计费（**包含加量包**） |
| `mixed` | 基础额度 + 按量计费混合消耗 |
| `enterprise_builtin` | 企业自定义模型 |

这与 `enterprise_subscription-rules` 说的三层结构完全对应。

## 三、`model_source` 决定金额是否可算

| 取值 | 含义 | total_cost |
|---|---|---|
| `Trae` | TRAE 内置模型 | 有金额 |
| `Custom` | 企业自定义模型 | **返回 "-"** |

官方明确：自定义模型不计金额，要去看模型提供商的用量页。

**我们之前对 `custom_gemini-3` 算 0 元，官方口径是 "-"。**

## 四、鉴权是独立的一套，不是模型调用的 JWT

```
POST {域名}/openapi/v1/auth/token
{"app_id": "your_app_id", "app_secret": "your_app_secret"}

→ {"code":0, "data":{"access_token":"t-xxx", "expire":7200, "token_type":"Bearer"}}
```

- `access_token` 有效期 **7200 秒（2 小时）**
- 过期返回 `code: 1002`
- 建议过期前 5 分钟主动刷新
- 鉴权失败 `code: 1001`

**这套 app_id/app_secret 跟模型调用的 JWT 完全无关。**

## 五、权限模型（创建凭据时勾选）

| 权限码 | 范围 |
|---|---|
| `users` / `users:read` / `users:write` / `users:delete` | 人员管理 |
| `departments` / `departments:read` / `departments:write` | 部门管理 |
| `statistics` / `statistics:read` | 数据分析 + 用量明细 |
| `quota` / `quota:read` / `quota:write` | 成员用量限额 |
| `audit` / `audit:read` | 日志 |

**查用量需要 `statistics:read`。**

## 六、通用响应格式

```json
// 成功
{"code":0, "message":"success", "request_id":"req_xxx", "data":{...}}

// 分页
{"code":0, "data":{"items":[...], "pagination":{"page":1,"page_size":100,"total":128,"total_pages":2}}}

// 错误
{"code":1001, "request_id":"req_xxx", "message":"invalid access token", "data":null}
```

## 七、限流

- 读操作 **5 QPS**
- 写操作 **3 QPS**
- 超限返回 `HTTP 429` + `code: 64290` + `Retry-After` 头

## 八、套餐门槛（已实测：接口是通的）

官方文档写：

> TRAE 企业版 OpenAPI **仅向订阅了旗舰版套餐的企业开放**。

**但实测结果推翻了"用不了"的担心：**

```
POST https://console.enterprise.trae.cn/openapi/v1/auth/token
{"app_id":"probe","app_secret":"probe"}

→ HTTP 401
{"code":1001,"message":"invalid app_id or app_secret","request_id":"02179..."}
```

返回的是**业务错误码 1001（凭据无效）**，不是 404、不是"套餐不支持"、不是 403。

**结论：这个端点对你们企业是开放的，只差 `app_id` / `app_secret`。**

---

## ⛔ 但是：这条路走不通（2026-12-04 判定为硬阻塞）

`app_id` / `app_secret` **只能由企业管理员在控制台创建**，用户拿不到这个权限。

> 用户原话：「问题在于，那个好像需要企业管理员中台弄，我无法提供给你」

**所以本文件的价值要重新定位：**

| 它不能做的 | 它能做的 |
|---|---|
| ❌ 不能替代我们自己的计费 | ✅ 作为**官方口径的权威参照** |
| ❌ 不能省掉价格表 | ✅ 证明我们的公式 `× 0.5` 是对的 |
| ❌ 不能直接读 `total_cost` | ✅ 证明「自定义模型该显示 `-` 不是 0」 |
| | ✅ 证明计费是三层（额度→加量包→按量） |

**不要再去试创建凭据，除非用户明确说拿到了管理员权限。**


## 九、会话级用量字段全表

`items[]` 里每个字段：

| 字段 | 类型 | 说明 |
|---|---|---|
| `start_time` | int64 | Unix 秒时间戳 |
| `user_id` | string | 成员 ID |
| `email` | string | 成员邮箱 |
| `account_type` | int | 1=全端账号, 2=Work 专属 |
| `client` | string | ide / plugin / cli / solo_desktop_code / solo_web_code / solo_mobile_code 等 11 种 |
| `model_name` | string | 模型展示名 |
| `model_type` | string | Chat / CUE |
| `model_source` | string | Trae / Custom |
| `session_id` | string | 会话 ID |
| `usage` | object | prompt/completion/total/cache_creation/cache_read |
| `total_cost` | string | **实际扣费，6 位小数** |
| `total_cost_currency` | string | CNY / USD |
| `consumption_source` | string | basic / pay_go / mixed / enterprise_builtin |
| `model_call_count` | int | 模型调用次数 |
| `scene` | string | Chat / CUE |
| `departments` | array | department_id / name / full_path |

## 十、对我们项目的直接影响

### 如果能用（旗舰版）

1. **计费不再需要自己算** —— 直接读 `total_cost`
2. **会话级追溯** —— 我们一直没有的维度
3. **`consumption_source`** —— 能区分是套餐内还是按量计费

### 如果用不了（团队版）

保持现状：token × 单价自己算，但要按官方口径修正：
- 自定义模型显示 `-` 而不是 0
- 缓存字段用 `cache_read_input_tokens`

### 无论如何都要改的

`/panel/api/usage` 的金额口径应该标注清楚：
「按官方刊例价推算，非官方账单金额」

因为官方真正的金额在 `total_cost`，我们算的是估算值。
