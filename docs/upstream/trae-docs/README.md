# TRAE 企业版文档本地镜像

来源：https://docs.trae.cn/sitemap.xml
抓取：2026-12-04，web_fetch / urllib 直连，未消耗 Firecrawl 额度
总计：**164 页**，0 失败，无空壳

## 三套分类（对应官网「企业版」Tab 下的三个部分）

| 目录 | 内容 | 页数 | 大小 |
|---|---|---:|---|
| [`native/`](native/_INDEX.md) | **用户指南（TRAE 原生版）** | 72 | 560K |
| [`doubao/`](doubao/_INDEX.md) | **用户指南（豆包飞书账号融合版）** | 53 | 380K |
| [`openapi/`](openapi/_INDEX.md) | **API 参考（OpenAPI）** | 39 | 232K |

## 怎么区分两套用户指南

看页面面包屑（每个文件第 2 行 `<!-- crumb: ... -->`）：

```
native/  →  用户指南/AI 配置/模型
doubao/  →  用户指南（豆包飞书融合版）/TRAE 企业版介绍/系统要求
```

两套**内容不同**，不是重复：
- `native` 产品矩阵四类（TRAE / Plugin / CLI / TraeWork），有「套餐类型」章节
- `doubao` 产品矩阵三类（无 TraeWork），概览里没有「套餐类型」

## 重点文件

### 计费相关

| 文件 | 内容 |
|---|---|
| `native/enterprise_billing-items.md` | **官方计费公式 + 22 个模型价格表** |
| `native/enterprise_subscription-rules.md` | 订阅体系（三层计费：席位/加量包/按量） |
| `native/enterprise_billing-overview-for-trae-enterprise.md` | 套餐类型（团队版/旗舰版） |
| `native/enterprise_pooled-usage.md` | **共享额度池** |
| `native/enterprise_pay-as-you-go.md` | 按量计费 |
| `native/enterprise_set-usage-limits.md` | 用量限额 |

### API 参考（本次新增）

| 文件 | 内容 |
|---|---|
| `openapi/enterprise_trae-cn-enterprise-api.md` | 概览（仅旗舰版？限流 5/3 QPS） |
| `openapi/enterprise_authentication.md` | **鉴权：app_id/app_secret → access_token（7200s）** |
| `openapi/enterprise_general-response-schema.md` | 通用响应格式（含分页） |
| `openapi/enterprise_query-usage-details-by-session-id.md` | **按会话查用量，含 total_cost 金额** |
| `openapi/enterprise_query-usage-details-by-member.md` | 按成员查用量 |
| `openapi/enterprise_get-ai-usage-statistics-for-the-enterprise.md` | 企业级统计 |
| `openapi/enterprise_error-codes.md` | 错误码 |

详见 [`../OFFICIAL-API-FINDINGS.md`](../OFFICIAL-API-FINDINGS.md)。

## 抓取方式

用 `urllib` 直连 + 自写 `strip_html()` 提取正文，**不走 Firecrawl**（0 额度）。

每个文件头三行是元数据：

```html
<!-- source: 原文 URL -->
<!-- crumb: 面包屑路径（用于确认归属哪套） -->
<!-- fetched: 抓取时间 -->
```
