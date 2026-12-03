<!-- source: https://docs.trae.cn/enterprise_get-mcp-usage-ranking-for-specified-department -->
<!-- crumb: API 参考/数据分析/获取部门的 MCP 使用排行 -->
<!-- fetched: 2026-12-04T00:58:48+0800 -->

# 获取部门的 MCP 使用排行

复制页面

获取指定时间范围内，指定部门的 MCP 使用排行。

## 所需权限

statistics:read

## 请求说明

- 请求方式：POST

- 请求地址：{域名}/openapi/v1/statistics/department-mcp

## 注意事项

- 每个部门的 MCP 列表按 use_count 降序排列；调用次数相同时按 name 升序排列。

- 时间跨度最长为 180 天。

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

department_ids
 |

array
 |

是
 |

-
 |

目标部门的 ID 列表。范围为 1 至 100 个。

部门 ID 可以通过 “获取单个父部门的子部门” 接口或 ”按关键词搜索部门“ 接口获取。
 |

|

include_subtree
 |

bool
 |

否
 |

true
 |

是否返回目标部门的所有后代部门的数据：

- true / null / 省略：包含目标部门的所有后代部门的数据

- false：仅包含目标部门的数据

 |

|
top_n |
int |
否 |
20 |
指定返回使用量排行前 top_n 的 MCP。取值范围：1 ~ 100。 |

## 响应参数

该接口独有的响应参数如下，参数位于 data 中。通用响应参数参考此文档。

|
参数 |
类型 |
描述 |

|
department_mcp_list |
array |
部门维度的结果列表。 |

|
department_mcp_list[].department_id |
string |
部门的 ID。 |

|
department_mcp_list[].department_name |
string |
部门的名称。 |

|
department_mcp_list[].full_path |
string |
部门的完整归属路径。各级部门名称以 / 分隔。 |

|
department_mcp_list[].mcp_list |
array |
按部门组织的 MCP 使用排行列表。 |

|
department_mcp_list[].mcp_list[].name |
string |
MCP 的名称。 |

|
department_mcp_list[].mcp_list[].use_count |
int |
MCP 被调用的次数。 |

## 示例

### 请求示例

curl -X POST "${HOST}/openapi/v1/statistics/department-mcp" \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{
    "start_date": "2026-08-01",
    "end_date": "2026-08-02",
    "department_ids": [
      "20001"
    ]
  }'

### 响应示例

{
  "code": 0,
  "message": "success",
  "request_id": "req_xxx",
  "data": {
    "department_mcp_list": [
      {
        "department_id": "20001",
        "department_name": "研发一部",
        "full_path": "示例企业/研发一部",
        "mcp_list": [
          {
            "name": "search",
            "use_count": 900
          }
        ]
      }
    ]
  }
}

## 错误码

若该接口的请求返回错误码，参考错误码文档进行排查。
