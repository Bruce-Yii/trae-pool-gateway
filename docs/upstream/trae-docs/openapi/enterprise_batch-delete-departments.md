<!-- source: https://docs.trae.cn/enterprise_batch-delete-departments -->
<!-- crumb: API 参考/部门管理/批量删除部门 -->
<!-- fetched: 2026-12-04T00:58:41+0800 -->

# 批量删除部门

复制页面

批量删除部门。

## 所需权限

departments:write

## 请求说明

- 请求方式：DELETE

- 请求地址：{域名}/openapi/v1/departments

## 注意事项

- 单次请求最多传入 100 个部门 ID。重复的部门 ID 会自动去重。

- 仅可删除没有子部门且没有直属成员的部门。

- 根部门无法删除。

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
描述 |

|

department_ids
 |

array
 |

是
 |

待删除的部门的 ID 列表。范围为 1 至 100 个。

部门 ID 可以通过 “获取单个父部门的子部门” 接口或 ”按关键词搜索部门“ 接口获取。
 |

## 响应参数

该接口独有的响应参数如下，参数位于 data 对象中。通用响应参数参考此文档。

|
参数 |
类型 |
描述 |

|
success |
bool |
是否删除成功。成功时为 true，失败时为 false。 |

## 示例

### 请求示例

curl -X DELETE "${HOST}/openapi/v1/departments" \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{
    "department_ids": [
      "10001",
      "10002"
    ]
  }'

### 响应示例

{
  "code": 0,
  "message": "success",
  "request_id": "req_xxx",
  "data": {
    "success": true
  }
}

## 错误码

若该接口的请求返回错误码，参考错误码文档进行排查。
