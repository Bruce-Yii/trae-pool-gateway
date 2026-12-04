# 官方文档抓取记录

| 抓取时间 | 页面 | 本地文件 | 变化 |
|---|---|---|---|
| 2026-12-05 05:39:50 | https://docs.trae.cn/enterprise_billing-items | `billing-items-2026-12-05.md` | 价格表全量重抓，确认 GLM-5.4 = 8/28/2 |
| 2026-12-05 05:39:50 | https://docs.trae.cn/enterprise_model-settings-for-trae-enterprise | （见原抓取文件） | 新增「默认模型」章节；「思考强度」仍只讲 UI |

## 2026-12-05 抓取时的新发现

1. **企业可以设「默认模型」，且一旦设定无法禁用** —— 这解释了为什么某些模型名
   在服务端会回落到固定模型（`glm-5.4` → 豆包，见 docs/PROBLEMS.md P-13）。

2. **「思考强度」官方仍只描述 UI 操作**（悬浮模型 → 选档），没有给 API 字段名。
   实测 `reasoning_effort` / `thinking.budget_tokens` 在 `llm_utils_chat` 上全部无效。

3. **计费公式确认**：`(输入−缓存)×输入价 + 输出×输出价 + 缓存×缓存价`，
   5 折通过「token 减半」实现（官方导出里折前 = 折后 × 2）。

4. **模型列表**：24 个系统内置模型，含 GLM-5.4 和 Doubao-Seed-Evolving 两个**独立**条目，
   价格不同（8/28/2 vs 6/30/1.2），说明它们本应是两个不同模型。
