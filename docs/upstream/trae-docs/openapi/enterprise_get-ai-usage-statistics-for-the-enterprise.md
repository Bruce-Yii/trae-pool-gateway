<!-- source: https://docs.trae.cn/enterprise_get-ai-usage-statistics-for-the-enterprise -->
<!-- crumb: API 参考/数据分析/获取企业的 AI 使用数据 -->
<!-- fetched: 2026-12-04T00:58:46+0800 -->

# 获取企业的 AI 使用数据

复制页面

获取指定时间范围内，企业整体的 AI 使用数据汇总与逐日数据。

## 所需权限

statistics:read

## 请求说明

- 请求方式：GET

- 请求地址：{域名}/openapi/v1/statistics/core-metrics

## 注意事项

时间跨度最长为 180 天。

## 请求参数

### 请求头参数

|
Header 参数 |
是否必填 |
描述 |

|
Authorization |
是 |
固定取值为 Bearer {access_token}。关于如何获取访问令牌，参考鉴权。 |

### 查询参数

|
参数 |
类型 |
是否必填 |
默认值 |
描述 |

|
start_date |
string |
是 |
- |
开始日期。格式：YYYY-MM-DD。 |

|
end_date |
string |
是 |
- |
结束日期。格式：YYYY-MM-DD。 |

|
timezone |
string |
否 |
"Asia/Shanghai" |
时区。需使用 IANA 时区名称。 |

|

use_git_ai
 |

bool
 |

否
 |

false
 |

是否按 Git AI 统计口径返回代码贡献数据：

- true：按 Git AI 统计口径返回数据

- false：按原有统计口径返回数据

 |

## 响应参数

该接口独有的响应参数如下，参数位于 data 中。通用响应参数参考此文档。

|
参数 |
类型 |
描述 |

|
metrics |
object |
时间范围内的整体汇总数据。 |

|
daily_trend |
array |
按天拆分的逐日数据。 |

metrics 对象和 daily_trend 数组中的每个对象共同包含以下参数：

|
参数 |
类型 |
描述 |

|

ai_generation_rate
 |

float64
 |

AI 生成代码在总代码产出中的占比（%）。

计算公式：（ai_generated_code_lines ÷ 期间内生成的总代码行数）× 100%。

数据来源：TRAE、TRAE Plugin。
 |

|

ai_contribution_rate
 |

float64
 |

AI 代码贡献率。表示最终提交到仓库的代码中，AI 生成代码的占比（%）。

计算公式：（ai_commit_lines ÷ total_commit_lines）× 100%。

数据来源：TRAE、TRAE Plugin。
 |

|

ai_generated_code_lines
 |

int64
 |

在问答和自动补全功能中，AI 生成的代码总行数。

数据来源：TRAE、TRAE Plugin。
 |

|

chat_code_gen_lines
 |

int64
 |

在问答功能中，AI 生成的总代码行数。

数据来源：TRAE、TRAE Plugin。
 |

|

chat_code_accept_lines
 |

int64
 |

在问答功能中，AI 生成的代码被采纳的总行数。

数据来源：TRAE、TRAE Plugin。
 |

|

cue_recommend_count
 |

int64
 |

CUE 提供代码建议的总次数。

数据来源：TRAE、TRAE Plugin。
 |

|

cue_recommend_accepted
 |

int64
 |

CUE 提供的代码建议被采纳的总次数。

数据来源：TRAE、TRAE Plugin。
 |

|

cue_code_gen_lines
 |

int64
 |

CUE 提供的代码建议所包含的总代码行数。

数据来源：TRAE、TRAE Plugin。
 |

|

cue_code_accept_lines
 |

int64
 |

CUE 提供且被采纳的代码建议所包含的总代码行数。

数据来源：TRAE、TRAE Plugin。
 |

|

ai_commit_lines
 |

int64
 |

AI 生成的代码被提交到仓库的总行数。

数据来源：TRAE、TRAE Plugin。
 |

|

non_ai_commit_lines
 |

int64
 |

非 AI 生成的代码被提交到仓库的总行数。

数据来源：TRAE、TRAE Plugin。
 |

|

total_commit_lines
 |

int64
 |

提交到仓库的总代码行数。

数据来源：TRAE、TRAE Plugin。
 |

|

total_code_gen_lines
 |

int64
 |

TRAE、TRAE Plugin 中 Agent 和 CUE 推荐的代码行数，加上 TRAE CLI 采纳的代码行数。

计算公式：agent_code_gen_lines + cue_code_gen_lines + cli_code_accept_lines。

数据来源：TRAE、TRAE Plugin、TRAE CLI（0.218.0 及以上版本）。
 |

|

total_code_accept_lines
 |

int64
 |

TRAE、TRAE Plugin 中 Agent 和 CUE 推荐且被采纳的代码行数，加上 TRAE CLI 采纳的代码行数。

计算公式：agent_code_accept_lines + cue_code_accept_lines + cli_code_accept_lines。

数据来源：TRAE、TRAE Plugin、TRAE CLI（0.218.0 及以上版本）。
 |

|

agent_code_gen_lines
 |

int64
 |

在 Agent 问答功能中，AI 提供的代码建议所包含的总代码行数。

数据来源：TRAE、TRAE Plugin。
 |

|

agent_code_accept_lines
 |

int64
 |

在 Agent 问答功能中，AI 提供且被采纳的代码建议所包含的总代码行数。

数据来源：TRAE、TRAE Plugin。
 |

|

chat_requests
 |

int64
 |

与内置智能体 “Chat” 产生的总问答次数。

数据来源：TRAE、TRAE Plugin。
 |

|

agent_requests
 |

int64
 |

与 Agent 产生的总问答次数，包含以下两部分：

- 在 TRAE 中，与内置智能体 “Agent” 与 “SOLO Agent”，以及自定义智能体产生的问答次数。

- 在 TRAE Plugin 中，与内置智能体 “Agent” 与自定义智能体产生的问答次数。

 |

|

agent_accepted_requests
 |

int64
 |

Agent 输出被采纳的总次数，包含以下两部分：

- 在 TRAE 中，内置智能体 “Agent” 与 “SOLO Agent”，以及自定义智能体的输出被采纳的次数。

- 在 TRAE Plugin 中，内置智能体 “Agent” 与自定义智能体的输出被采纳的次数。

 |

|
cli_requests |
int64 |
在 TRAE CLI 中产生的总问答次数。 |

|

cli_code_accept_lines
 |

int64
 |

在 TRAE CLI 中，AI 生成的代码被采纳的总行数。CLI 中推荐即采纳，因此该值也等于 CLI 推荐的代码行数。

数据来源：TRAE CLI（0.218.0 及以上版本）。
 |

|
work_requests |
int64 |
在 TraeWork 桌面版与网页版，以及 TRAE 移动端中产生的总问答次数。 |

ai_commit_lines、non_ai_commit_lines 和 total_commit_lines 按以下规则统计：

- 查询时间范围内仅包含按原有口径上报的数据时，按原有口径计算。

- 查询时间范围内同时包含两种口径的数据时，聚合后再计算。例如，前三天按原有口径上报、从第四天起按 Git AI 口径上报时，响应结果会聚合整个查询时间范围内的数据。

除上述参数外，daily_trend 数组中额外包含以下参数：

|
参数 |
类型 |
描述 |

|
date |
string |
日期。格式：YYYY-MM-DD。 |

|

total_requests
 |

int64
 |

总问答次数。

数据来源：TRAE、TRAE Plugin、TRAE CLI、TraeWork 桌面版与网页版、TRAE 移动端。
 |

## 示例

### 请求示例

curl -X GET "${HOST}/openapi/v1/statistics/core-metrics?start_date=2026-10-20&end_date=2026-10-21&use_git_ai=true" \
  -H "Authorization: Bearer ${ACCESS_TOKEN}"

### 响应示例

以下示例查询 2026-10-20 至 2026-10-21 的数据。metrics 为该时间范围内的整体汇总数据，daily_trend 为每天的数据。

{
  "code": 0,
  "message": "success",
  "request_id": "req_xxx",
  "data": {
    "metrics": {
      "ai_generation_rate": 98.78636729930253,
      "ai_contribution_rate": 2.007646727292114,
      "ai_generated_code_lines": 59406,
      "chat_code_gen_lines": 287896,
      "chat_code_accept_lines": 284402,
      "cue_recommend_count": 43,
      "cue_recommend_accepted": 6,
      "ai_commit_lines": 1318,
      "non_ai_commit_lines": 64331,
      "total_commit_lines": 65649,
      "total_code_gen_lines": 288001,
      "total_code_accept_lines": 284426,
      "chat_requests": 1,
      "agent_requests": 395,
      "agent_accepted_requests": 357,
      "agent_code_gen_lines": 287896,
      "agent_code_accept_lines": 284402,
      "cli_requests": 0,
      "cli_code_accept_lines": 0,
      "work_requests": 8,
      "cue_code_gen_lines": 105,
      "cue_code_accept_lines": 24
    },
    "daily_trend": [
      {
        "date": "2026-10-20",
        "ai_generation_rate": 97.50470029750542,
        "ai_contribution_rate": 1.8592013676883623,
        "ai_generated_code_lines": 29745,
        "chat_code_gen_lines": 138821,
        "chat_code_accept_lines": 135357,
        "cue_recommend_count": 20,
        "cue_recommend_accepted": 3,
        "ai_commit_lines": 1218,
        "non_ai_commit_lines": 64294,
        "total_commit_lines": 65512,
        "total_requests": 264,
        "chat_requests": 1,
        "agent_requests": 257,
        "agent_accepted_requests": 231,
        "cli_requests": 0,
        "cli_code_accept_lines": 0,
        "work_requests": 6,
        "total_code_gen_lines": 138883,
        "total_code_accept_lines": 135374,
        "agent_code_gen_lines": 138821,
        "agent_code_accept_lines": 135357,
        "cue_code_gen_lines": 62,
        "cue_code_accept_lines": 17
      },
      {
        "date": "2026-10-21",
        "ai_generation_rate": 99.9798759013919,
        "ai_contribution_rate": 72.99270072992701,
        "ai_generated_code_lines": 29661,
        "chat_code_gen_lines": 149075,
        "chat_code_accept_lines": 149045,
        "cue_recommend_count": 23,
        "cue_recommend_accepted": 3,
        "ai_commit_lines": 100,
        "non_ai_commit_lines": 37,
        "total_commit_lines": 137,
        "total_requests": 140,
        "chat_requests": 0,
        "agent_requests": 138,
        "agent_accepted_requests": 126,
        "cli_requests": 0,
        "cli_code_accept_lines": 0,
        "work_requests": 2,
        "total_code_gen_lines": 149118,
        "total_code_accept_lines": 149052,
        "agent_code_gen_lines": 149075,
        "agent_code_accept_lines": 149045,
        "cue_code_gen_lines": 43,
        "cue_code_accept_lines": 7
      }
    ]
  }
}

## 错误码

若该接口的请求返回错误码，参考错误码文档进行排查。
