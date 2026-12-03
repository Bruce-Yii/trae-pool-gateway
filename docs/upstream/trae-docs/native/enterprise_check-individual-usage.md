<!-- source: https://docs.trae.cn/enterprise_check-individual-usage -->
<!-- crumb: 用户指南/用量管理/查看个人用量 -->
<!-- fetched: 2026-12-04T00:57:51+0800 -->

# 查看个人用量

复制页面

在 TRAE 企业版控制台中，进入 账户中心 > 个人用量 面板，在 用量管理 页签中，你可以查看个人用量统计数据。

## 按模型查看用量

在 TRAE 内置模型 和 企业内置模型 部分，你可以按模型维度查看用量。

|
类别 |
数据 |
描述 |

|
TRAE 内置模型 |
基础用量 |
TRAE 内置模型从套餐的基础会话额度中消耗的金额。该统计包含总用量，并支持查看各模型的独立用量。 |

|
超额用量 |
TRAE 内置模型在套餐会话额度外消耗的金额。该统计包含总用量，并可查看各模型的独立用量。 |

|
企业内置模型 |
- |
企业自行接入的第三方模型的 Token 用量。该统计包含总用量，并可查看各模型的独立用量。 |

## 查看 CUE 用量

在 CUE 用量 部分，你可以查看 CUE 功能消耗的 Token 总量。

## 按会话查看用量明细

在底部的用量明细表中，你可以按会话维度查看指定时间范围内的用量明细。

当前仅支持统计以下两类模型的用量明细：

- TRAE 内置模型

- 接口返回格式符合 OpenAI Chat Completions 协议的企业内置模型，且响应内容满足以下任一格式要求：

{
....
"usage": {
    "completion_tokens": 0,
    "prompt_tokens": 0,
    "prompt_cache_hit_tokens": 0,
    "prompt_cache_miss_tokens": 0,
    "total_tokens": 0,
    "completion_tokens_details": {
      "reasoning_tokens": 0
    }
...
}

{
....
    "usage": {
        "input_tokens": 0,
        "output_tokens": 0
    }
...
}

字段说明如下：

|
字段 |
描述 |

|
时间 |
会话发生的时间。 |

|
客户端 |
会话发生的客户端，包括 TRAE、TRAE Plugin、TRAE CLI、TraeWork 桌面版和网页版、TRAE 移动端。 |

|
模型名称 |
会话中被调用的 TRAE 内置模型或企业内置模型。 |

|
Session ID |
每次完整会话的唯一标识，可在对话流中双击 TRAE 头像查看详细信息。 |

|
消耗来源 |
Token 和金额消耗的来源，包括基础会话、加量包、按量计费、企业内置模型。 |

|
Token 消耗 |
每次完整会话消耗的总 Token 数量。如需查看详细输入和输出数据，需导出数据。 |

|
模型调用次数 |
每次完整会话中调用模型的总次数。 |
