# 待办清单

> 这是**要做的事**，不是问题描述。
> 每完成一条就勾掉，不留"以后再处理"的模糊状态。

**更新：2026-12-04**

---

## P0 · 可能推翻地基，先做

### [x] 1. 确认额度是不是「每号 40 元」✅ 已完成（2026-12-04）

**结论：是。不是池化。**

依据：

| 检查 | 结果 |
|---|---|
| 官方文档 `enterprise_pooled-usage` | 共享额度池**仅旗舰版**，团队版没有 |
| 我们套餐 | `saas_product_type=221` = **团队版** |
| 实测 10 个号的 `credits_total` | `[500,500,500,500,500,500,500,500,500,500]` |

**每个号 500 积分独立，不是全企业一个池。** 计费地基成立，不用重做。

**但有个新发现**：文档说池化是"所有席位额度汇总"，而我们是团队版没有这功能。**如果哪天升级到旗舰版，这个假设会立刻失效**——要记着。

---

### [ ] 2. 确认能否创建 OpenAPI 凭据

**为什么**：官方 API 直接返回 `total_cost`（真实扣费金额）。如果能用，我们所有计费问题一次性消失。

**怎么做**：
```
https://console.enterprise.trae.cn/
→ 企业配置 → 开放平台 → 应用凭据 → 创建
```

**判据**：按钮能不能点。能点就创建，勾 `statistics:read`。

**已知**：接口实测是通的（返回 `code:1001 invalid app_id`，不是 404/403），只差凭据。

---

## P1 · 计费三个 bug，一起修

### [ ] 3. 让 `panel-proxy.py` 不再自带价格表

**为什么**：现在有三份价格表（panel-proxy JS / panel-proxy PY / cost_report PY），且已漂移。`DeepSeek-V4-Pro-Official` 在 cost_report 有价、在 panel-proxy 没有 → 一边算 9 元，一边静默算 0。

**怎么做**：
1. `panel-proxy.py` 删掉自己的 `PRICE` / `_price_of` / `_cost_of`
2. 改成 `from cost_report import price_of, cost_of`
3. JS 补丁不再自带价格表，从 API 拿；拿不到显示 `—`

**改完**：改价格表从 3 处变 1 处，面板和看板永远一致。

---

### [ ] 4. 修 `-max` 剥离 bug

**为什么**：`price_of()` 里 `name.replace("-max", "")` 把 `qwen4-max` 剥成 `qwen4`，但价格表里是 `Qwen4-Max` → 查不到 → **静默算 0**。

受影响 4 个 id：`cn:qwen4-max`、`cn:qwen4-max-max`、`cn:qwen3.8-max`、`cn:qwen3.8-max-max`。

**怎么做**：先精确匹配（大小写不敏感），匹配不上才剥 `-max` 重试。

---

### [ ] 5. 补 `Doubao-Seed-Code` 分段计价

**为什么**：官方价格表有它，我们没录。用了就静默算 0。

官方价（元/百万 tokens）：

```
输入 [0, 32k]       1.2 / 8
输入 (32k, 128k]    1.4 / 12
输入 (128k, 256k]   2.8 / 16
缓存                无
```

**怎么做**：价格表加条目，`cost_of` 加分段判断。

---

### [ ] 6. 自定义模型显示 `-` 而不是 0

**为什么**：官方口径是「企业内置模型金额栏显示 `-`」，我们算 0 —— 假装它花了 0 元，比显示 `-` 更糟。

涉及：`cn:Doubao_1_6`、`cn:custom_gemini-3`、`cn:custom_gemini-3-max`。

**怎么做**：`cost_of` 返回 `None` 时，面板显示 `-`，聚合时跳过（不当作 0 累加）。

---

## P2 · 补字段

### [ ] 7. 补 `prompt_cache_miss_tokens`

**为什么**：官方 usage schema 要求这个字段，我们只有 hit 没有 miss。

**怎么做**：上游不返回，自己算：
```python
usage["prompt_cache_miss_tokens"] = prompt_tokens - prompt_cache_hit_tokens
```

实测：3933 - 3840 = 93。

---

## P3 · 结构问题

### [ ] 8. 端口语义统一到单一事实源

**为什么**：7864/7865/7866 的语义散在 `policy.jq`、`install.sh`、文档、用户客户端四处。任一处改，其余全废。会话里已经因此废过一次用户配置。

**怎么做**：定一个地方（比如 `config/ports.env`），其余全部引用它。

**风险**：改这个会动到用户已配的客户端，**必须先问**。

---

## 已完成（留档）

- [x] 备份真正在跑（Windows 任务计划 + healthcheck 检查）
- [x] 快照拒绝写入全 0 余额
- [x] `upstream.lock` 增加 `sourceBuild` 声明
- [x] 拆出 `panel-proxy.py`（7866），改面板不再断模型
- [x] 企业版文档 164 页落盘
- [x] 问题全集 `docs/PROBLEMS.md`
- [x] 反思录 `docs/REFLECTIONS.md`

---

## 判断依据从哪来

每条待办的"为什么"，都来自 `docs/PROBLEMS.md` 里对应条目（含用户原话）。

不凭记忆，不凭"感觉该做了"。
