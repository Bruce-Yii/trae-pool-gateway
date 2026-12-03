# 项目缺陷清单

> 2026-12-04 实测。**只列项目本身的问题**，不列 agent 行为反思（那在 `REFLECTIONS.md`）。
>
> 每条：现象 → 实测证据 → 影响 → 修法。

---

## 一、计费系统

### P1-1 计费实现三份，已漂移

**实测**

```
panel-proxy.py:  PY价格表=True  JS价格表=True  import cost_report=True
cost_report.py:  PY价格表=True  JS价格表=False import cost_report=False
```

**三份价格表**：panel-proxy 的 JS 补丁（25 条）、panel-proxy 的 Python（25 条）、cost_report（25 条）。

`panel-proxy.py` 既 `import cost_report` 又自带副本——**同一个进程两条并行路径**。

**已实测漂移**

```
DeepSeek-V4-Pro-Official:
  cost_report : (9.0, 27.0, 0.3)
  panel-proxy : 缺

模拟 100 万输入 token：
  cost_report : 9.00 元
  panel-proxy : 0 元（缺价格 → 静默算 0）
```

现在两条路径总额一致是**运气**——该模型恰好没用量。

**影响**：一旦用上该模型，面板显示 0，看板显示真实值，两边对不上。

**修法**：`panel-proxy.py` 删掉自己的 `PRICE`/`_price_of`/`_cost_of`，全部调 `cost_report`。

---

### P1-2 `-max` 剥离让 Qwen 全系查不到价

**实测**

```python
# cost_report.py price_of()
name = name.replace("-max", "")
```

```
cn:qwen4-max    → 剥成 qwen4    → 表里是 Qwen4-Max   → ✗
cn:qwen3.8-max  → 剥成 qwen3.8  → 表里是 Qwen3.8-Max → ✗
```

**4 个 id 静默算 0**：`cn:qwen4-max`、`cn:qwen4-max-max`、`cn:qwen3.8-max`、`cn:qwen3.8-max-max`。

**影响**：用了这些模型，费用显示 0 元。

**修法**：先精确匹配，匹配不上才剥 `-max` 重试。

---

### P1-3 `Doubao-Seed-Code` 缺价

**实测**：官方价格表有 23 个模型，`cost_report.py` 有 25 条，但**没有 `Doubao-Seed-Code`**。

官方价（元/百万 tokens，分段）：

```
输入 [0, 32k]       1.2 / 8     缓存无
输入 (32k, 128k]    1.4 / 12
输入 (128k, 256k]   2.8 / 16
```

**影响**：用这个模型，费用显示 0 元。

**修法**：价格表加条目 + `cost_of` 加分段判断。

---

### P1-4 自定义模型算 0，官方口径是 `-`

**实测**：`cn:Doubao_1_6`、`cn:custom_gemini-3`、`cn:custom_gemini-3-max` 都不在价格表里。

**官方口径**：

> 若为企业内置模型，该栏显示 **"-"**，你需要前往模型提供商的用量展示页面中查看具体的金额消耗。

**影响**：我们算 0，等于**假装它花了 0 元**，比显示 `-` 更糟。

**修法**：`cost_of` 返回 `None` 时显示 `-`，聚合时跳过（不当作 0 累加）。

---

### P2-1 价格表文档与代码不一致

**实测**

| 来源 | 条数 |
|---|---:|
| `docs/12-billing.md` | **12** |
| `cost_report.py` | 25 |
| 官方文档 | **23** |

`docs/12-billing.md` 漏抄了 13 条。

**影响**：照文档改代码会改错。

**修法**：`docs/12-billing.md` 补到 25 条（与代码一致），标注"唯一实现在 `cost_report.py`"。

**状态（2026-12-04）**：已修。表格补齐 25 条，并加了 `work/fix-docs/check-prices.py` 做逐条数值校验。

---

### P2-2 缺 `prompt_cache_miss_tokens`

**实测**：响应里有 `prompt_cache_hit_tokens`，没有 `prompt_cache_miss_tokens`。上游二进制里搜这个字段 0 次。

**官方 schema 要求两个都有。**

**可自己算**：`miss = prompt_tokens - prompt_cache_hit_tokens`（实测 3933-3840=93）。

**影响**：不完全符合官方 usage 协议，某些客户端可能读不到未命中数。

---

## 二、面板与代理

### P1-5 `panel-proxy.py` 越过 reuse-guard 第 4 条

**实测**

```
改写 /panel/api/usage:     5 处
改写 /panel/api/overview:  3 处
改写 /panel/api/packages:  2 处
```

`reuse-guard.sh` 第 4 条明文写「不自己解析上游的日志/用量/账号状态」，但它**只扫 `healthcheck.sh`，不扫 `panel-proxy.py`**，所以守卫是绿的。

**影响**：项目自己定的纪律被自己的代码违反，而检查发现不了。

**修法**：要么把 panel-proxy 的改写纳入守卫检查，要么改纪律承认这个例外。

---

### P2-3 healthcheck 不检查 7866

**实测**：`healthcheck.sh` 检查 7864、7865，**不检查 7866**。

**影响**：面板代理挂了不会被发现，用户只会看到"面板打不开"。

**修法**：加一段 7866 检查。

---

### P2-4 端口硬编码，未走环境变量

**实测**

| 脚本 | 硬编码 | 环境变量 |
|---|---:|---:|
| `start-all.sh` | **21 处** | 0 |
| `healthcheck.sh` | 10 处 | 1 |
| `expose-tailnet.sh` | 7 处 | 0 |
| `harden.sh` | 8 处 | 0 |
| `snapshot-usage.sh` | 1 处 | 0 |

**影响**：改端口要改 5 个脚本、47 处。漏一处就出故障（会话里已经发生过）。

**修法**：抽一个单一事实源（`config/ports.env`，**尚未创建**），全部引用。

---

## 三、账号池

### P1-6 熔断配置了但从不触发

**实测**

```
breaker_threshold = 2
breaker_cooldown  = 30m
实际 cooling=true 的号: 0
```

10 个号错误率 2.9% ~ 17.6%，**没有一个进冷却**。

**影响**：坏号一直留在池子里参与轮转，持续制造随机失败。配置写了等于没写。

**修法**：查 `4001` 在错误分类里落到哪个分支——很可能被归为"请求参数错误"而不是"账号故障"，所以不计数。

---

### P2-5 账号错误率偏高但无告警

**实测**

```
440288768  req=102 err=18  错误率 17.6%
440289536  req=124 err=14  错误率 11.3%
440287488  req=148 err=16  错误率 10.8%
440288256  req=170 err=18  错误率 10.6%
```

**影响**：10-17% 的请求失败，用户能感觉到"时好时坏"，但没有任何地方提示。

**修法**：healthcheck 加错误率检查（超过阈值报警）。

---

## 四、运维

### P2-6 `reuse-guard` 第 9 条仍会静默跳过

**实测**

```
reuse-guard exit code: 0
  ! 尚未安装 app/tw2api，跳过安装态校验
```

虽然有 `sourceBuild` 分支，但**当 `app/tw2api` 不存在时仍走 warn**，退出码 0。

**影响**：输出看起来像"通过"，实际没校验。

**修法**：`app/tw2api` 缺失时应为 `bad`（安装态校验是硬约束）。

---

### P2-7 备份只有 4 份，全是今天的

**实测**

```
trae-pool-20261204-002123.tar.gz  17KB  真实凭证 10 个
trae-pool-20261204-002315.tar.gz  18KB  真实凭证 10 个
trae-pool-20261204-002323.tar.gz  18KB  真实凭证 10 个
```

调度装了（每天 04:00），但**只跑了今天这一次**，还没有跨天验证。

**影响**：如果调度没生效，要等明天才知道。

**修法**：明天检查一次，确认 04:00 自动产生了新备份。

---

### P3-1 快照有 2 条 invalid 但读取方没防御

**实测**：`usage-history.jsonl` 64 条，其中 2 条 `invalid:true`。

**影响**：任何消费这个文件的脚本（如 `cost_report.py`）如果不跳过 `invalid`，会把 0 值算进去。

**修法**：读取方加 `select(.invalid != true)`。

---

## 五、文档

### P2-8 `docs/12-billing.md` 价格表漏 13 条

见 P2-1。

---

### P3-2 文档里 `7865/cost` 与实际不符

**实测**：`/cost` 现在挂在 7866（`panel-proxy.py`），但 `docs/07-local-operation.md` 和 `docs/12-billing.md` 写的是 `7865/cost`。

**说明**：7865 上有转发（`tenant-shim.py` 的 `_forward_to_panel`，已提交在仓库里），所以能用；但只写 7865 会让人以为看板挂在注入壳上。

**修法**：文档统一写 7866，或明确说明 7865 是转发。

**状态（2026-12-04）**：已修。`docs/07-local-operation.md` 端点表补了 7866 一行并写明"面板代理在 7866，7865 会转发"；`docs/11-troubleshooting.md` 的「面板打不开」加了 7866 排查步骤。

---

## 六、待验证

### V1 能否创建 OpenAPI 凭据

**实测**：接口通（返回 `code:1001 invalid app_id`，不是 404/403）。

**待做**：控制台看「企业配置 → 开放平台 → 应用凭据」按钮能否点。

**如果能用**：官方 API 直接给 `total_cost`，上面 P1-1~P1-4 全部作废（不用自己算了）。

---

## 汇总

| 优先级 | 数量 | 条目 |
|---|---:|---|
| P1 | 6 | 计费三份漂移、-max bug、Doubao-Seed-Code 缺价、自定义模型算 0、panel-proxy 越界、熔断不触发 |
| P2 | 8 | 价格表文档不一致、缺 miss 字段、healthcheck 缺 7866、端口硬编码、错误率无告警、守卫静默跳过、备份未跨天、文档 7865/cost |
| P3 | 2 | 快照读取方无防御、文档价格表漏抄 |
| 待验证 | 1 | OpenAPI 凭据 |

**总计 17 条。**

---

## 建议修复顺序

1. **V1 先确认**（5 分钟）——如果能用官方 API，前 4 条计费问题全部不用修
2. **P1-1 + P1-2 + P1-3 + P1-4 一起修**（30 分钟）——都动 `cost_report.py`，一次改完
3. **P1-6 熔断**（20 分钟）——影响实际可用性
4. 其余按需
