<!-- source: https://docs.trae.cn/enterprise_get-mcp-usage-ranking-for-members -->
<!-- crumb: API 参考/数据分析/获取成员的 MCP 使用排行 -->
<!-- fetched: 2026-12-04T00:58:47+0800 -->

# 获取成员的 MCP 使用排行

复制页面

获取指定时间范围内，指定成员的 MCP 使用排行。

## 所需权限

statistics:read

## 请求说明

- 请求方式：POST

- 请求地址：{域名}/openapi/v1/statistics/user-mcp

## 注意事项

- 时间跨度最长为 180 天。

- user_ids 与 emails 至少传入一个。系统会分别去除重复的成员 ID 和邮箱；去重后，两个数组的元素总数不得超过 100。同一成员同时通过 ID 和邮箱传入时，仍按两个元素计数，但响应中该成员只返回一次。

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

|
Content-Type |
是 |
固定取值为 application/json。 |

### 请求体参数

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

user_ids
 |

string[]
 |

条件必填
 |

-
 |

成员的 ID。与 emails 至少传一个。

成员的 ID 可以通过 “获取成员列表” 接口获取。
 |

|

emails
 |

string[]
 |

条件必填
 |

-
 |

成员的邮箱。与 user_ids 至少传一个。

成员的邮箱可以通过 “获取成员列表” 接口获取。
 |

|
top_n |
int |
否 |
20 |
指定返回使用量排行前 top_n 的 MCP。取值范围：[1, 100]。 |

## 响应参数

该接口独有的响应参数如下，参数位于 data 对象中。通用响应参数参考此文档。

|
参数 |
类型 |
描述 |

|
user_mcp_list |
array |
按成员组织的 MCP 使用排行列表。 |

|
user_mcp_list[].user_id |
string |
成员的 ID。 |

|
user_mcp_list[].email |
string |
成员的邮箱。 |

|
user_mcp_list[].account_type |
int |
成员的账号类型，1 表示全端账号，2 表示 Work 专属账号。 |

|
user_mcp_list[].mcp_list |
array |
该成员的 MCP 使用排行数据。 |

|
user_mcp_list[].mcp_list[].name |
string |
MCP 的名称。 |

|
user_mcp_list[].mcp_list[].use_count |
int64 |
MCP 被调用的次数。 |

## 示例

### 请求示例

curl -X POST "${HOST}/openapi/v1/statistics/user-mcp" \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{
    "start_date": "2026-08-01",
    "end_date": "2026-08-02",
    "emails": [
      "alice@example.com"
    ],
    "top_n": 10
  }'

### 响应示例

{
  "code": 0,
  "message": "success",
  "request_id": "req_xxx",
  "data": {
    "user_mcp_list": [
      {
        "user_id": "123456",
        "email": "alice@example.com",
        "account_type": 1,
        "mcp_list": [
          {
            "name": "search",
            "use_count": 120
          }
        ]
      }
    ]
  }
}

## 错误码

若该接口的请求返回错误码，参考错误码文档进行排查。
