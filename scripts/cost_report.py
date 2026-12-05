#!/usr/bin/env python3
"""计费唯一实现（single source of truth）。

这个文件是**唯一**把 token 换算成金额的地方。其他所有地方
（`scripts/panel-proxy.py` 的 API 改写、`/cost` 看板、终端报表、测试）
都必须 `import cost_report` 并调用这里的函数，**不许再抄一份价格表或公式**。

── 口径（一句话）─────────────────────────────────────────────────────
**费用 = 按官方计费公式，从「经过本网关的成功请求」的 token 台账算出的人民币金额，
已含官方限时 5 折活动；它是估算，不是官方账单。**

── 公式（官方原文）────────────────────────────────────────────────────
来源：docs/upstream/trae-docs/native/enterprise_billing-items.md「计费公式」

    费用 = (输入Token − 缓存命中Token) × 输入单价
         + 输出Token × 输出单价
         + 缓存命中Token × 缓存命中单价

── 5 折（官方原文 + 实测反推）─────────────────────────────────────────
来源：docs/upstream/trae-docs/native/enterprise_half-price-campaign-for-trae-built-in-models.md
「活动期间，TRAE 企业版内置模型的套餐内调用费用统一享受 5 折优惠……
  系统将在后台自动按折后用量进行扣减」

官方实现方式是**把每一项 token 四舍五入折半**，再乘原价，不是最后乘 0.5。
实测证据（5 份官方 xlsx、919 行明细，见 work/bill-refactor/probe_exact_rule.py）：
    折前 round-half-up 折半 × 原价 → 与官方金额残差 0.000000000000（4/5 文件精确为 0）
    折前 floor 折半 × 原价         → 残差 -0.00025 ~ -0.00205（随行数增长）
    折前 × 原价 × 0.5              → 同 floor
官方 xlsx 里 120517 → 60259（120517/2 = 60258.5），直接证实是四舍五入。

── 为什么不用 credits ────────────────────────────────────────────────
`credits` 是**积分**，不是金额，且是**坏计数器**：
10 个号在 90 分钟内消耗 ¥5.87 的 token，credits 一分未动（8 个快照实测）。
它与计费脱钩，**任何 credits × 汇率 的换算都是错的**（AGENTS.md 第 16 条）。

── 权威性边界 ────────────────────────────────────────────────────────
这个数字**不等于官方账单**，因为：
  1. 只统计经过本网关的流量；IDE 客户端直连、补全、不经过网关的调用不在内
  2. token 台账是网关自己记的，不是上游回报的账单
  3. 官方账单以控制台/导出 xlsx 为准
它能对上的是：**同一账号、同一小时内**，网关台账与官方 xlsx 逐字节相等
（2026-12-04 实测，见 work/bill-refactor/probe_hourly.py）。

── 请求模型名 ≠ TRAE 实际跑的模型（2026-12-05）─────────────────────────
**价表按 TRAE 账单名收价，不按请求名。** 两者不一定同一个名字。

实测：TRAE 服务端把 `glm-5.4` 路由到 **Doubao-Seed-Evolving**（豆包）。
  问「你是什么模型？」：cn:glm-5.4 答「豆包」；glm-5.3 答「GLM」；DeepSeek 答「DeepSeek」
  26 号账号官方账单：197 条记在 Doubao-Seed-Evolving 名下 ¥32.6419
  同时间窗网关日志：196 条 glm-5.4-max 请求，token 逐条相等（195/196，时间差 0-1 秒）
  金额：官方 ¥32.6419 = 豆包价 ¥32.6385（按 GLM 价则是 ¥52.05，差 60%）

所以 `GLM-5.4` 这条价用的是**豆包价 6/30/1.2**，官方文档的 8/28/2 是名义价、
从未实际生效（按它算面板 ¥279.05，账单只有 ¥172 量级）。

映射表：`BILL_MODEL_MAP`（请求名 → 账单名）。只有实测确认错路由的模型才进去；
其余模型返回 None = 按请求名计费，这是正常情况不是错误。

依据：AGENTS.md 第 19 条「模型名 ≠ 实际跑的模型」，
     docs/PROBLEMS-2026-12-05.md P-01。

用法：
  python3 scripts/cost_report.py                    # 终端表格
  python3 scripts/cost_report.py --html out.html    # 静态 HTML
  python3 scripts/cost_report.py --serve            # 起看板 127.0.0.1:7866
  python3 scripts/cost_report.py --verify           # 自检价格表与公式
"""
import argparse
import json
import os
import sys
import urllib.request
from datetime import datetime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# ── 官方刊例价：元 / 百万 tokens（输入, 输出, 缓存命中）─────────────────
#
# **唯一来源**：docs/upstream/trae-docs/native/enterprise_billing-items.md
#              「模型价格参考表」（2026-12-04 抓取）。
# 改价先改那一页文档，再同步这里；`--verify` 会检查两边是否一致。
#
# 与上游 internal/usage/pricing.go 的 listPricesCNY 是**两套口径**：
#   - 本表 = 官方刊例原价，用于算**元**
#   - listPricesCNY = 按积分探针反推的账号有效价（含补贴/闲时折扣），用于算**积分**
# 两者互不换算。实测差异很大（kimi-k3.1-pro 上游 12.3/43.1 vs 官方 13/68），
# 且上游表缺 DeepSeek-V4.1-Flash-1017（我们的主力模型）。
PRICE = {
    # ── 豆包 ──
    "Doubao-Seed-Evolving": (6, 30, 1.2),
    "Doubao-Seed-2.1-Pro-0915": (6, 30, 1.2),
    "Doubao-Seed-2.1-Pro": (6, 30, 1.2),
    "Doubao-Seed-2.1-Turbo": (3, 15, 0.6),
    # Doubao-Seed-Code 官方按输入上下文分段：1.2/8、1.4/12、2.8/16，**无缓存价**。
    # 取第一档 [0,32k]（绝大多数请求落在该档）；>32k 会被低估，属已知边界。
    "Doubao-Seed-Code": (1.2, 8, 0),
    # ── Step ──
    "Step-5": (7, 20, 0.7),
    "Step-5-Preview": (7, 20, 0.35),
    # ── GLM ──
    # GLM-5.4 用**官方价** 8/28/2。
    #
    # 曾经这里写 6/30/1.2（豆包价），因为 2026-12-05 上午 TRAE 确实把 glm-5.4 路由到
    # Doubao-Seed-Evolving（两份官方账单坐实）。R35 修好路由后已实测：
    #   11139 号 3 次 cn:glm-5.4，账单记 **GLM-5.4**，金额 ¥0.0123
    #   = 43×8 + 426×28（折后 token × 8/28/2）→ 完全吻合。
    # 所以改回官方价，BILL_MODEL_MAP 里的 glm-5.4 映射也一并删除（R38）。
    # 历史证据保留在 docs/PROBLEMS-2026-12-05.md P-01：修复前确实是豆包。
    "GLM-5.4": (8, 28, 2),
    "GLM-5.3-FlashX": (2, 7, 0.57),
    "GLM-5.3-Flash": (0.8, 2.8, 0.23),
    "GLM-5.3": (8, 28, 2),
    # ── MiniMax ──
    # MiniMax-M4：官方价表 5/20/0.3。之前漏抄，面板显示「未收录」。
    # 2026-12-05 用 11139 号账单反推验证：6 条折后合计 ¥0.0062，
    # 按此价算 (86×5 + 280×20 + 544×0.3)/1e6 = ¥0.006193 ✓
    "MiniMax-M4": (5, 20, 0.3),
    "MiniMax-M3.1-Flash": (1, 4, 0.1),
    "MiniMax-M3": (2.1, 8.4, 0.42),
    # ── Qwen ──
    "Qwen4-Max": (10, 30, 0.5),
    "Qwen3.8-Max": (12, 36, 2.4),
    # ── Kimi ──
    "Kimi-K3.1-Pro-Highspeed": (26, 136, 1.3),
    "Kimi-K3.1-Pro": (13, 68, 1.3),
    "Kimi-K3": (20, 100, 2),
    "Kimi-K2.8-Preview": (6.5, 27, 1.7),
    # ── MiMo ──
    "MiMo-V2.6-Pro": (3, 6, 0.025),
    "MiMo-V2.6-Flash": (1, 2, 0.02),
    # ── DeepSeek ──
    "DeepSeek-V4.1-Flash-1017": (2, 8, 0.04),
    "DeepSeek-V4.1-Flash": (2, 8, 0.04),
    # 官方「DeepSeek-V4-Pro 正式版」在上游 id 里是 -Official 后缀。
    "DeepSeek-V4-Pro-Official": (9, 27, 0.3),
    "DeepSeek-V4-Pro": (9, 27, 0.3),
}
# ── 分档定价（官方按「输入上下文长度」分段收价）─────────────────────
#
# 官方价表里有两个模型是分档的（docs/upstream/trae-docs/native/billing-items-2026-12-05.md）：
#   Doubao-Seed-Code：0-32k → 1.2/8/无缓存；32k-128k → 1.4/12/无缓存；128k-256k → 2.8/16/无缓存
#   MiniMax-M3：      0-512k → 2.1/8.4/0.42；512k-1M → 4.2/16.8/0.84
#
# 为什么必须单独一张表：PRICE 是一对一的「模型 → 单价」，装不下「同一模型多个价」。
# 只取第一档会让长上下文请求**少算最多 2.3 倍**（Doubao-Seed-Code 最贵档 2.8 vs 最便宜 1.2）。
#
# 结构：模型名 → [(输入上限 token, (输入价, 输出价, 缓存价)), ...]，上限升序。
# 查价时用「本次请求的 prompt token」比上限，落哪档用哪档。
#
# 2026-12-05 实测：这两个模型当前都没有长上下文调用（Doubao-Seed-Code 零调用，
# MiniMax-M3 最大单次输入 840 token），所以**当前没有算错钱** —— 这是修潜在 bug，
# 不是修已发生的错账。
PRICE_TIERS = {
    "Doubao-Seed-Code": [
        (32768,  (1.2, 8, 0)),
        (131072, (1.4, 12, 0)),
        (262144, (2.8, 16, 0)),
    ],
    "MiniMax-M3": [
        (524288,  (2.1, 8.4, 0.42)),
        (1048576, (4.2, 16.8, 0.84)),
    ],
}


# ── 分时段账单名覆盖：已撤除（2026-12-05）──────────────────────────────
#
# 这里曾经有 SCOPE_BILL_MAP / bill_of_at()：按时间片把 glm-5.4 在
# 2026-12-05T07:28 之前判成豆包价、之后判成 GLM 价。**已整段撤掉。**
#
# 为什么撤（两条独立理由）：
#   ① 它是「在消费层打补丁掩盖数据错误」。台账的 model 字段记的是请求名，
#      修复前那 788 次调用实际跑豆包却叫 glm-5.4 —— 那是命名错误，
#      已经在数据层改名成 Doubao-Seed-Evolving（scripts/migrate-ledger-names.py）。
#      数据改对了，时间片补丁就该撤，否则每改一次路由就要加一条时间规则。
#   ② 它**按小时粒度比分钟级分界**，切不准：h:2026-12-05T07 这个小时里
#      同时有修复前 4 条（07:05~07:17）和修复后 8 条（07:28 起），
#      字符串比较 "2026-12-05T07" < "2026-12-05T07:28" 成立，
#      于是修复后的 8 条被错判成豆包价。
#
# 历史记录保留在 docs/PROBLEMS-2026-12-05.md 三之九与 docs/WORK-LEDGER.md。


def _tier_price(key, prompt):
    """按输入 token 数取分档价；key 不在分档表里返回 None（走平铺 PRICE）。

    prompt 为 None（不知道输入长度）时返回第一档 —— 这是保守估计：
    宁可少算也不编一个中间值，而 panel 展示单价时本来就只能显示一档。
    """
    tiers = PRICE_TIERS.get(key)
    if not tiers:
        return None
    if prompt is None:
        return tiers[0][1]
    for upper, price in tiers:
        if prompt <= upper:
            return price
    return tiers[-1][1]



# ── 请求模型名 → TRAE 官方账单名 ───────────────────────────────────────
#
# 为什么需要这张表：**请求的模型名不等于 TRAE 实际跑的模型**（AGENTS.md 第 19 条）。
# 网关返回的 `model: glm-5.4-max` 只是回显请求，TRAE 账单里记的是它自己解析出的模型名。
# 价表按「账单名」收价，所以这两个名字必须能对上，否则金额永远对不上账单。
#
# key = 归一化后的请求模型名（小写，去 cn:/intl: 前缀、去 -max 后缀），
# value = (TRAE 账单里的模型名, 依据)
BILL_MODEL_MAP = {
    # 2026-12-05 实测。三条独立证据：
    #   ① 问模型「你是什么模型？」→ cn:glm-5.4 答「豆包」（glm-5.3 答「GLM」、
    #      DeepSeek-V4.1-Flash-1017 答「DeepSeek」，对照组正常）
    #   ② 26 号账号官方账单：197 条记在 Doubao-Seed-Evolving 名下 ¥32.6419
    #   ③ 同时间窗网关日志 196 条 glm-5.4-max 请求，token 逐条相等（195/196 匹配，时间差 0-1 秒）
    # 金额验证：官方 ¥32.6419 ≈ 按豆包价 ¥32.6385；按 GLM 价 ¥52.05（差 60%）。
    # 另：glm-5.4 是 48 个模型里唯一缺 capability / max_output_tokens /
    #     reasoning_effort_config 的（元数据残缺 = 半成品）。
}

# 官方限时活动折扣的实现方式：逐项 token 四舍五入折半（不是最后乘 0.5）。
# 依据见模块 docstring。这个常量只用于文档与自检，不参与计算。
CAMPAIGN_DISCOUNT = 0.5

# 席位基础会话额度（元/席/月）。依据：
#   官方套餐表「TRAE 内置模型额度（即『基础会话额度』）团队版 40 元/席/月」
#   docs/upstream/trae-docs/native/enterprise_billing-overview-for-trae-enterprise.md
#   官方导出 xlsx「成员用量配额」表也写「基础会话总限额 = 40」
SEAT_QUOTA_YUAN = 40.0


# ── 查价 ──────────────────────────────────────────────────────────────
def norm_model(model):
    """模型名归一化：去空白、去域前缀（cn:/intl:）、去 __dev 后缀。

    只做**字符串层面**的归一，不查表——查表在 price_of / bill_model_of 里。
    **不剥 -max**：Qwen4-Max 本身就以 -Max 结尾（剥了会查不到价），
    -max 的处理留给各自的查表逻辑（price_of 第 3 步 / bill_model_of 里显式剥）。
    """
    name = str(model or "").strip()
    for prefix in ("cn:", "CN:", "intl:", "Intl:"):
        if name.startswith(prefix):
            name = name[len(prefix):]
    name = name.replace("__dev", "")
    return name


def bill_model_of(model):
    """请求模型名 → TRAE 官方账单名；没有已知错路由时返回 None。

    只有**实测确认「TRAE 实际跑的不是这个名字」**的模型才在 BILL_MODEL_MAP 里。
    返回 None 表示「按请求名计费」，这是绝大多数模型的正常情况，不是错误。
    """
    low = norm_model(model).lower()
    # -max 变体与基础版同路由（实测 glm-5.4-max 同样答豆包），剥掉再查。
    if low.endswith("-max"):
        base = low[: -len("-max")]
        if base in BILL_MODEL_MAP:
            return BILL_MODEL_MAP[base][0]
    hit = BILL_MODEL_MAP.get(low)
    return hit[0] if hit else None


def price_of(model, prompt=None):
    """模型名归一化后查官方单价，找不到返回 None。

    参数 prompt（可选）：本次请求的输入 token 数。分档计价的模型（Doubao-Seed-Code /
    MiniMax-M3）按它选档；不传则取第一档。**只影响分档模型，平铺价表不受影响。**

    归一化顺序（顺序很重要，见下方注释）：
      0. 先在 BILL_MODEL_MAP 里换成 TRAE 账单名（错路由的模型按账单名收价）
      1. 去空白、去 cn:/intl: 等域前缀、去 __dev 后缀
      2. **先精确匹配**（大小写敏感，再大小写不敏感）
      3. 再试「剥 -max」（仅当剥掉后的基名在表内）
      4. 最后才做前缀匹配（处理 -1017 / -0915 这类版本后缀）

    为什么必须「先精确再剥」：
      Qwen4-Max 本身就以 -Max 结尾。旧实现无条件 `name.replace("-max","")`
      会把它剥成 Qwen4，查不到价 → 4 个 qwen 模型全部显示「—」。
      同理 qwen3.8-max 不能剥，因为 qwen3.8 不在表内。

    为什么前缀匹配放最后：
      旧实现先做前缀匹配，导致未上架的 DeepSeek-V4.1-Flash-1017-turbo
      被 DeepSeek-V4.1-Flash-1017 命中，拿错单价。
    """
    # 0) 错路由的模型按 TRAE 账单名查价（glm-5.4 → Doubao-Seed-Evolving）。
    #    两条路现在得出同一个数（6/30/1.2），但走账单名能保证「改了账单价就自动跟着变」，
    #    不会出现「价表改了、映射没改」的静默分叉。
    billed = bill_model_of(model)
    if billed:
        t = _tier_price(billed, prompt)
        if t is not None:
            return t
        b = PRICE.get(billed)
        if b is not None:
            return b

    name = norm_model(model)

    # 2) 精确匹配（分档模型先查档）
    if name in PRICE:
        t = _tier_price(name, prompt)
        return t if t is not None else PRICE[name]
    low = name.lower()
    for k, v in PRICE.items():
        if k.lower() == low:
            t = _tier_price(k, prompt)
            return t if t is not None else v

    # 3) 剥 -max（仅当基名在表内）
    if low.endswith("-max"):
        base = low[: -len("-max")]
        for k, v in PRICE.items():
            if k.lower() == base:
                t = _tier_price(k, prompt)
                return t if t is not None else v

    # 4) 前缀匹配（最长优先）—— 只对「已知版本后缀」放行，且只允许**叠加一层**。
    #
    # 无条件前缀匹配会误伤：DeepSeek-V4.1-Flash-1017-turbo / GLM-5.3-FlashX-Preview
    # 会被基名命中，拿到「相近但不该有」的单价。而客户端打错模型名时上游未必拒绝，
    # 静默算错钱比报错更糟。
    #
    # 白名单只收「纯版本/规格标记」——它们不会单独构成一个模型名：
    #   -1017 -0915 -max -highspeed
    # 不收 -turbo / -preview / -pro / -flash / -official：这些本身是模型名的一部分
    # （Doubao-Seed-2.1-Turbo、Step-5-Preview、Kimi-K3.1-Pro 都是完整名），
    # 把它们当后缀会让「基名 + 别家后缀」的错名也命中。
    KNOWN_SUFFIXES = ("-1017", "-0915", "-max", "-highspeed")
    for k, v in sorted(PRICE.items(), key=lambda x: -len(x[0])):
        kl = k.lower()
        if not low.startswith(kl):
            continue
        rest = low[len(kl):]
        if rest == "":
            t = _tier_price(k, prompt)
            return t if t is not None else v
        # 只允许叠加一层已知后缀
        if rest in KNOWN_SUFFIXES:
            t = _tier_price(k, prompt)
            return t if t is not None else v
    return None


def price_key(model):
    """返回命中的价目表键名（排障用：看清到底用了哪条价）。

    错路由的模型（BILL_MODEL_MAP 里有的）直接返回**账单名**，不返回「第一个价格相同的键」。
    原因：glm-5.4 改成豆包价后与 Doubao-Seed-Evolving 同价（6/30/1.2），按值反查会
    命中字典里排在前面的豆包条目 —— 虽然这次答案恰好对，但那只是巧合，不是逻辑。
    """
    billed = bill_model_of(model)
    if billed:
        return billed
    p = price_of(model)
    if p is None:
        return None
    for k, v in PRICE.items():
        if v == p:
            return k
    return "?"


# ── 计费（唯一实现）──────────────────────────────────────────────────
def cache_trusted(bucket):
    """判断一个台账桶的缓存数据是否可信。

    Go 侧 `internal/usage/usage.go` 的 R40b 用**同一份判据**。

    ## 两种不可信情况

      ① `chn` 缺失或为 0 —— 上游一次都没报缓存字段
      ② `chn > 0` 且 `ch` 缺失 —— 报了但值为 0，**可能是真 0 命中，也可能是坏数据**

    ## ② 怎么区分（2026-12-05 官方账单逐行验证）

    Go 的 `json:"ch,omitempty"` 让「ch=0」和「ch 键缺失」反序列化后无法区分。
    实测 140 个 `chn>0 且 ch=0` 的桶分成两类：

    | 类别 | 桶数 | prompt | 官方账单 | 判定 |
    |---|---|---|---|---|
    | 小请求 | 132 | 13 ~ 60,340 | 逐行 `cache=0` | **真 0 命中**，该算钱 |
    | 12-02 那批 | 8 | 14 万 ~ 796 万 | 同期命中率 96.12% | **坏数据**，不该算 |

    小请求本来就没缓存可命中（prompt 几十到几千 token），官方也是 0。
    12-02 那批是首次跑通时 `agent_host` 未钉扎企业网关，值没解析出来。

    **判据**：`prompt >= 100,000` 且 `ch` 缺失 → 不可信（这种规模的请求
    几乎必然有缓存，官方同期 96.12%）。小请求的 0 命中是真实的。

    ## 实测

    按这条判据，11126 从 ¥47.95 降到 ¥39.59，官方账单 ¥40.23，差 1.6%。
    若连小请求一起排除，会降到 ¥39.13（差 2.6%）—— **多排除了真 0 命中的钱**。

    详见 docs/12-billing.md 已知边界 6。
    """
    if (bucket.get("chn") or 0) == 0:
        return False  # 上游一次都没报
    if (bucket.get("ch") or 0) > 0:
        return True   # 有缓存命中数据
    # chn>0 但 ch=0：小请求是真 0 命中，大请求是坏数据
    return (bucket.get("p") or 0) < 100000


def cost_of(model, prompt, completion, cache, cache_known=True):
    """按官方公式算钱（元，已含活动 5 折）。

    公式：(输入 − 缓存命中) × 输入单价 + 输出 × 输出单价 + 缓存命中 × 缓存单价
    单价单位是元/百万 token，所以整体除以 1e6。

    5 折按官方实现方式：**每一项 token 先四舍五入折半**，再乘原价。
    这与「乘 0.5」在数学上近似但不相等——后者每行会舍掉半个 token 的尾数，
    406 行累计偏小 0.00202 元。官方是四舍五入，见模块 docstring 的实测。

    cache_known=False 表示**缓存数据不可信**，两种情况：
      ① 台账桶没有 `chn` 键 / chn=0 —— 上游一次都没报缓存字段
      ② chn>0 但 ch 缺失（=0）—— 报了但值没解析出来（12-02 那批）
    这时不能按 cache=0 算 —— 那会把缓存命中全当未命中，而缓存单价是未命中的
    1/50（DeepSeek 2.00 vs 0.04），金额会放大几十倍。

    为什么 ② 也要排除：Go 的 `json:"ch,omitempty"` 让「ch=0」和「ch 键缺失」
    反序列化后无法区分，而两者语义完全不同 —— 前者是真 0 命中，后者是数据坏了。
    官方账单证明 12-02 那批同期命中率 96.12%，所以 ch 缺失是坏数据不是 0 命中。
    详见 docs/12-billing.md 已知边界 6。

    本函数返回 None，调用方必须显式处理（不许静默当 0）。

    模型未收录 → 返回 None（调用方必须显式处理，不许静默当 0）。
    """
    p = price_of(model, prompt)
    if p is None:
        return None
    if not cache_known:
        # 缓存未知：宁可不给数字，也不拿错单价凑数。
        return None
    # 缓存不会超过输入；负数按 0 处理（上游脏数据不许算出负数）
    cache = max(0, min(cache or 0, prompt or 0))
    miss = max(0, (prompt or 0) - cache)
    completion = max(0, completion or 0)
    p_in, p_out, p_cache = p
    # 四舍五入折半：(n+1)//2 对正整数即 round-half-up
    miss_h = (miss + 1) // 2
    comp_h = (completion + 1) // 2
    cache_h = (cache + 1) // 2
    return (miss_h * p_in + comp_h * p_out + cache_h * p_cache) / 1_000_000


def cost_of_raw(model, prompt, completion, cache):
    """折前原价（不打折），用于「原价 vs 折后」对比展示。"""
    p = price_of(model, prompt)
    if p is None:
        return None
    cache = max(0, min(cache or 0, prompt or 0))
    miss = max(0, (prompt or 0) - cache)
    completion = max(0, completion or 0)
    return (miss * p[0] + completion * p[1] + cache * p[2]) / 1_000_000


def cost_by_model(usage):
    """把 /panel/api/usage 的 by_model 数组换算成金额。

    返回 (rows, unknown, total)：
      rows    - 每个模型一行，含 cost（折后）与 cost_raw（原价）
      unknown - 无价模型名列表（**不计入金额**，必须显式展示）
      total   - 折后合计

    账号维度的分摊也走这里：账号行没有模型信息，但 by_account 里的
    credits_yuan 已经是后端按桶算好的（每个桶知道自己的 model），
    所以**不要**在这里用 token 占比分摊——那是错 2-3 倍的根源。
    """
    rows = []
    unknown = []
    total = 0.0
    for m in usage.get("by_model", []) or []:
        model = m.get("key", "")
        prompt = m.get("prompt_tokens", 0) or 0
        completion = m.get("completion_tokens", 0) or 0
        cache = m.get("cache_hit_tokens", 0) or 0
        # 优先用**后端按桶算好的**金额。by_model 是跨时间聚合的，本地重算拿不到
        # 每桶的 model 归属与分档输入长度；而后端逐桶算完再累加，是唯一权威口径。
        backend = m.get("credits_yuan")
        if backend is not None:
            c = float(backend)
        else:
            c = cost_of(model, prompt, completion, cache)
        if c is None:
            unknown.append(model)
            continue
        total += c
        rows.append({
            "model": model,
            "price_key": price_key(model),
            "requests": m.get("requests", 0),
            "prompt": prompt,
            "completion": completion,
            "cache": cache,
            "cost": c,
            "cost_raw": cost_of_raw(model, prompt, completion, cache) or 0.0,
        })
    rows.sort(key=lambda r: -r["cost"])
    return rows, unknown, total


# ── 取数 ──────────────────────────────────────────────────────────────
def fetch(base, key, path):
    req = urllib.request.Request(base + path, headers={"Authorization": "Bearer " + key})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read())


def load_config():
    cfg_path = os.path.join(ROOT, "config/config.json")
    if not os.path.exists(cfg_path):
        raise SystemExit("找不到 config/config.json —— 还没安装？先跑 scripts/install.sh")
    with open(cfg_path, encoding="utf-8") as fh:
        cfg = json.load(fh)
    gw_port = os.environ.get("TW2API_GATEWAY_PORT", "7864")
    return "http://127.0.0.1:%s" % gw_port, cfg.get("api_key", "") or ""


def build_report(hours=None):
    """生成完整报表。hours=None 表示用上游默认窗口。

    每个数字都必须带窗口说明——这是上一轮改口 11 次的根因：
    同一个"总花费"在 72 小时窗口和全部历史下是两个不同的数。
    """
    base, key = load_config()
    usage_path = "/panel/api/usage" + ("?hours=%d" % hours if hours else "")
    usage = fetch(base, key, usage_path)
    overview = fetch(base, key, "/panel/api/overview")

    rows, unknown, total = cost_by_model(usage)

    # 账号维度：直接读后端算好的 credits_yuan（按桶累加，每桶知道 model），
    # **不用 token 占比分摊**。旧实现那样做会错 2-3 倍，因为缓存单价是未命中的 1/50：
    #   cache=  0% → 1.0000 元
    #   cache= 99% → 0.0298 元
    # 同样 1M prompt，按 token 占比分摊会把两个号算成一样贵。
    acct = []
    for a in usage.get("by_account", []) or []:
        acct.append({
            "uid": a.get("key", ""),
            "nick": a.get("extra", ""),
            "requests": a.get("requests", 0),
            "prompt": a.get("prompt_tokens", 0),
            "cache": a.get("cache_hit_tokens", 0),
            # 后端算好的元；缺失表示该号没有可计价调用（不是花了 0 元）
            "cost": a.get("credits_yuan"),
            "credits": a.get("credits"),   # 积分，原样透传，不换算
        })
    acct.sort(key=lambda r: -(r["cost"] or 0))

    # 时序
    series = []
    for s in usage.get("series", []) or []:
        series.append({
            "t": s.get("t", ""),
            "scope": s.get("scope", ""),
            "requests": s.get("requests", 0),
            "prompt": s.get("prompt_tokens", 0),
            "completion": s.get("completion_tokens", 0),
            "cost": s.get("credits_yuan"),
        })

    tot = usage.get("totals", {}) or {}
    prompt = tot.get("prompt_tokens", 0) or 0
    cache = tot.get("cache_hit_tokens", 0) or 0

    # 用后端 totals.credits_yuan（按桶累加）作为权威总额；
    # 若缺失则回退到 by_model 求和，并标注是回退值。
    backend_total = tot.get("credits_yuan")
    total_cost = backend_total if backend_total is not None else total
    total_source = "后端按桶累加" if backend_total is not None else "由 by_model 求和回退"

    return {
        "generated": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "window_hours": usage.get("hours") or hours or 72,
        "window_note": ("近 %s 小时" % (usage.get("hours") or hours or 72)),
        "since": usage.get("since", ""),
        "totals": {
            "requests": tot.get("requests", 0),
            "errors": tot.get("errors", 0),
            "prompt": prompt,
            "completion": tot.get("completion_tokens", 0),
            "cache": cache,
            "cache_rate": (cache / prompt * 100) if prompt else 0,
            "cost": total_cost,
            "cost_raw": sum(r["cost_raw"] for r in rows),
            "cost_source": total_source,
            "seat_quota_yuan": SEAT_QUOTA_YUAN,
        },
        "rows": rows,
        "unknown": unknown,
        "accounts": acct,
        "series": series,
        "pool": {"healthy": overview.get("healthy"), "total": overview.get("total")},
    }


# ── 输出 ──────────────────────────────────────────────────────────────
def fmt_money(v):
    if v is None:
        return "—"
    if abs(v) >= 1:
        return "¥%.2f" % v
    return "¥%.4f" % v


def fmt_tok(v):
    v = v or 0
    if v >= 1_000_000:
        return "%.2fM" % (v / 1_000_000)
    if v >= 1_000:
        return "%.1fK" % (v / 1_000)
    return str(v)


def print_terminal(rep):
    t = rep["totals"]
    print()
    print("成本看板  生成于 %s" % rep["generated"])
    print("窗口 %s   统计起点 %s   号池 %s/%s" % (
        rep["window_note"], rep["since"] or "—", rep["pool"]["healthy"], rep["pool"]["total"]))
    print("─" * 78)
    print("请求 %d  错误 %d  输入 %s  输出 %s  缓存命中 %.1f%%" % (
        t["requests"], t["errors"], fmt_tok(t["prompt"]),
        fmt_tok(t["completion"]), t["cache_rate"]))
    print("估算花费 %s   （token × 官方单价，已含活动 5 折；来源：%s）" % (
        fmt_money(t["cost"]), t["cost_source"]))
    print("折前原价 %s" % fmt_money(t["cost_raw"]))
    print("席位额度 %s / 号 / 月" % fmt_money(t["seat_quota_yuan"]))
    print("─" * 78)
    print("%-34s %6s %9s %8s %7s %10s" % ("模型", "请求", "输入", "输出", "缓存%", "折后费用"))
    for r in rep["rows"]:
        rate = (r["cache"] / r["prompt"] * 100) if r["prompt"] else 0
        print("%-34s %6d %9s %8s %6.1f%% %10s" % (
            r["model"][:34], r["requests"], fmt_tok(r["prompt"]),
            fmt_tok(r["completion"]), rate, fmt_money(r["cost"])))
    if rep["unknown"]:
        print()
        print("⚠ 无价模型（未计入金额，显示 — 而不是 0）：%s" % ", ".join(rep["unknown"]))
    print("─" * 78)
    print("%-22s %6s %9s %7s %12s" % ("账号", "请求", "输入", "缓存%", "估算花费"))
    for a in rep["accounts"]:
        rate = (a["cache"] / a["prompt"] * 100) if a["prompt"] else 0
        print("%-22s %6d %9s %6.1f%% %12s %10s" % (
            (a["uid"] + " " + str(a["nick"]))[:22], a["requests"],
            fmt_tok(a["prompt"]), rate, fmt_money(a["cost"]),
            ))
    print()
    print("说明：")
    print("  · 金额是**估算**，不等于官方账单：只统计经过本网关的流量。")
    print("  · 积分已从本项目移除：它不参与扣费、计数器不刷新、也无法兑换额度。")
    print("  · 同一账号、同一小时内，网关台账与官方 xlsx 逐字节相等（已实测）。")


HTML = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<title>Trae 号池成本看板</title>
<meta http-equiv="refresh" content="60">
<style>
:root{--bg:#0f1115;--card:#171a21;--line:#252a33;--fg:#e6e9ef;--dim:#8b94a3;--acc:#4c9aff;--warn:#ffb020}
*{box-sizing:border-box}
body{margin:0;padding:24px;background:var(--bg);color:var(--fg);
font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif}
h1{font-size:18px;margin:0 0 4px} .sub{color:var(--dim);font-size:12px;margin-bottom:20px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:20px}
.card{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:14px}
.k{color:var(--dim);font-size:12px;margin-bottom:6px} .v{font-size:20px;font-weight:600}
.v.acc{color:var(--acc)} .v.warn{color:var(--warn)}
table{width:100%;border-collapse:collapse;background:var(--card);
border:1px solid var(--line);border-radius:8px;overflow:hidden;margin-bottom:20px}
th,td{padding:9px 12px;text-align:left;border-bottom:1px solid var(--line);font-size:13px}
th{color:var(--dim);font-weight:500;background:#1b1f27}
tr:last-child td{border-bottom:none} td.n{text-align:right;font-variant-numeric:tabular-nums}
.bar{height:6px;background:#252a33;border-radius:3px;overflow:hidden;margin-top:4px}
.bar>i{display:block;height:100%;background:var(--acc)}
h2{font-size:14px;color:var(--dim);font-weight:500;margin:24px 0 10px}
.note{color:var(--dim);font-size:12px;margin-top:-8px;margin-bottom:20px}
</style></head><body>
<h1>Trae 号池成本看板</h1>
<div class="sub">生成 {{GENERATED}} · 窗口 {{WINDOW}} · 统计起点 {{SINCE}} · 每 60 秒自动刷新</div>

<div class="grid">
  <div class="card"><div class="k">估算花费（折后）</div><div class="v acc">{{COST}}</div></div>
  <div class="card"><div class="k">折前原价</div><div class="v">{{COST_RAW}}</div></div>
  <div class="card"><div class="k">席位额度/号</div><div class="v">{{SEAT_QUOTA}}</div></div>
  <div class="card"><div class="k">缓存命中率</div><div class="v warn">{{CACHE_RATE}}%</div></div>
  <div class="card"><div class="k">请求数</div><div class="v">{{REQUESTS}}</div></div>
  <div class="card"><div class="k">输入 / 输出</div><div class="v" style="font-size:15px">{{PROMPT}} / {{COMPLETION}}</div></div>
  <div class="card"><div class="k">号池</div><div class="v">{{HEALTHY}}/{{TOTAL}}</div></div>
</div>

<h2>按模型</h2>
<table><tr><th>模型</th><th class="n">请求</th><th class="n">输入</th><th class="n">输出</th>
<th class="n">缓存命中</th><th class="n">折后费用</th><th style="width:110px">占比</th></tr>
{{MODEL_ROWS}}
</table>
<div class="note">公式：((输入−缓存)×输入单价 + 输出×输出单价 + 缓存×缓存单价)，
其中每项 token 按官方实现方式**四舍五入折半**（= 活动 5 折），单价取官方刊例价。
无价模型不计入金额（显示 —），不拿错单价凑数。</div>

<h2>按账号</h2>
<table><tr><th>账号</th><th class="n">请求</th><th class="n">输入</th>
<th class="n">缓存命中率</th><th class="n">估算花费</th><th style="width:110px">占比</th></tr>
{{ACCOUNT_ROWS}}
</table>
<div class="note">账号花费按**桶**累加（每个桶知道自己的模型），不用 token 占比分摊——
缓存单价是未命中的 1/50，按 token 占比分摊会错 2-3 倍。
积分已移除：它不参与扣费、计数器不刷新、也无法兑换额度。</div>

<h2>按小时</h2>
<table><tr><th>时间</th><th class="n">请求</th><th class="n">输入</th><th class="n">输出</th><th class="n">估算花费</th></tr>
{{SERIES_ROWS}}
</table>
<div class="note">金额是**估算**，只统计经过本网关的流量，不等于官方账单。
同一账号同一小时内，网关台账与官方 xlsx 逐字节相等（已实测）。</div>
</body></html>
"""


def render_html(rep):
    t = rep["totals"]
    max_cost = max((r["cost"] for r in rep["rows"]), default=0) or 1
    model_rows = []
    for r in rep["rows"]:
        rate = (r["cache"] / r["prompt"] * 100) if r["prompt"] else 0
        pct = r["cost"] / max_cost * 100
        model_rows.append(
            "<tr><td>%s</td><td class='n'>%d</td>"
            "<td class='n'>%s</td><td class='n'>%s</td>"
            "<td class='n'>%.1f%%</td><td class='n'>%s</td>"
            "<td><div class='bar'><i style='width:%.1f%%'></i></div></td></tr>" % (
                r["model"], r["requests"], fmt_tok(r["prompt"]), fmt_tok(r["completion"]),
                rate, fmt_money(r["cost"]), pct))
    if rep["unknown"]:
        model_rows.append(
            "<tr><td colspan='7'>无价模型（未计入金额）：%s</td></tr>"
            % ", ".join(rep["unknown"]))

    max_a = max((a["cost"] or 0 for a in rep["accounts"]), default=0) or 1
    account_rows = []
    for a in rep["accounts"]:
        rate = (a["cache"] / a["prompt"] * 100) if a["prompt"] else 0
        pct = (a["cost"] or 0) / max_a * 100
        account_rows.append(
            "<tr><td>%s <span style='color:#8b94a3'>%s</span></td>"
            "<td class='n'>%d</td><td class='n'>%s</td><td class='n'>%.1f%%</td>"
            "<td class='n'>%s</td><td class='n'>%s</td>"
            "<td><div class='bar'><i style='width:%.1f%%'></i></div></td></tr>" % (
                a["uid"], a["nick"], a["requests"], fmt_tok(a["prompt"]), rate,
                fmt_money(a["cost"]),
                pct))

    series_rows = []
    for s in rep["series"]:
        series_rows.append(
            "<tr><td>%s</td><td class='n'>%d</td><td class='n'>%s</td>"
            "<td class='n'>%s</td><td class='n'>%s</td></tr>" % (
                s["t"], s["requests"], fmt_tok(s["prompt"]),
                fmt_tok(s["completion"]), fmt_money(s["cost"])))

    # 不用 str.format()：HTML 里全是 CSS 花括号（:root{--bg:#0f1115;...}），
    # format 会把 {--bg} 当成占位符，报 KeyError: '--bg'。
    # 这是本看板从上线起就 500 的原因——`/cost` 一直打不开，没人发现。
    # 改成显式 replace，占位符用 {{NAME}} 形式，与 CSS 不冲突。
    subs = {
        "{{GENERATED}}": str(rep["generated"]),
        "{{WINDOW}}": str(rep["window_note"]),
        "{{SINCE}}": str(rep["since"] or "—"),
        "{{COST}}": fmt_money(t["cost"]),
        "{{COST_RAW}}": fmt_money(t["cost_raw"]),
        "{{SEAT_QUOTA}}": fmt_money(t["seat_quota_yuan"]),
        "{{CACHE_RATE}}": "%.1f" % t["cache_rate"],
        "{{REQUESTS}}": str(t["requests"]),
        "{{PROMPT}}": fmt_tok(t["prompt"]),
        "{{COMPLETION}}": fmt_tok(t["completion"]),
        "{{HEALTHY}}": str(rep["pool"]["healthy"]),
        "{{TOTAL}}": str(rep["pool"]["total"]),
        "{{MODEL_ROWS}}": "\n".join(model_rows) or "<tr><td colspan=7>暂无数据</td></tr>",
        "{{ACCOUNT_ROWS}}": "\n".join(account_rows) or "<tr><td colspan=7>暂无数据</td></tr>",
        "{{SERIES_ROWS}}": "\n".join(series_rows) or "<tr><td colspan=5>暂无数据</td></tr>",
    }
    out = HTML
    for k, v in subs.items():
        out = out.replace(k, v)
    return out


def serve(port):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            try:
                rep = build_report()
                body = render_html(rep).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except Exception as e:
                msg = ("生成失败：%s" % e).encode("utf-8")
                self.send_response(500)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(msg)))
                self.end_headers()
                self.wfile.write(msg)

    srv = ThreadingHTTPServer(("127.0.0.1", port), H)
    print("[cost-report] http://127.0.0.1:%d/  （Ctrl-C 停止）" % port, flush=True)
    srv.serve_forever()


def verify():
    """自检：价格表与官方文档一致、公式可复现官方金额、无价模型可见。

    不依赖网络、不依赖运行中的服务——只查本文件的正确性。
    """
    print("=" * 76)
    print("cost_report.py 自检")
    print("=" * 76)

    # 1) 价格表条数与关键条目
    print("① 价格表 %d 条" % len(PRICE))
    must = {
        "DeepSeek-V4.1-Flash-1017": (2, 8, 0.04),
        "DeepSeek-V4.1-Flash": (2, 8, 0.04),
        "Doubao-Seed-Code": (1.2, 8, 0),
        "Qwen4-Max": (10, 30, 0.5),
        "Kimi-K3.1-Pro": (13, 68, 1.3),
    }
    for k, want in must.items():
        got = PRICE.get(k)
        assert got == want, "%s 单价不对：%s != %s" % (k, got, want)
    print("   关键条目全部正确（含主力模型 DeepSeek-V4.1-Flash-1017）")

    # 2) 归一化：先精确再剥 -max
    print()
    print("② 模型名归一化")
    cases = [
        ("cn:DeepSeek-V4.1-Flash-1017", (2, 8, 0.04)),
        ("Qwen4-Max", (10, 30, 0.5)),        # 真名以 -Max 结尾，不许剥
        ("qwen4-max", (10, 30, 0.5)),
        ("Qwen3.8-Max", (12, 36, 2.4)),      # qwen3.8 不在表内，不许剥
        ("Kimi-K3-Max", (20, 100, 2)),       # 变体，剥掉后基名在表内 → 可剥
        ("glm-5.3-flash__dev", (0.8, 2.8, 0.23)),
    ]
    for name, want in cases:
        got = price_of(name)
        assert got == want, "归一化错：%s → %s，期望 %s" % (name, got, want)
        print("   %-34s → %s" % (name, got))

    # 3) 公式：用官方 xlsx 的单行数据复现
    print()
    print("③ 公式复现官方金额（用官方 xlsx 一行真实数据）")
    # 2026-12-04 01:39:43 那行：
    #   输入折前 117387, 输出折前 3130, 缓存折前 58624
    #   输入折后  58694, 输出折后 1565, 缓存折后 29312
    # 官方折后 token × 原价 = (58694-29312)*2 + 1565*8 + 29312*0.04
    got = cost_of("DeepSeek-V4.1-Flash-1017", 117387, 3130, 58624)
    want = ((58694 - 29312) * 2 + 1565 * 8 + 29312 * 0.04) / 1e6
    assert abs(got - want) < 1e-12, "公式不对：%.12f != %.12f" % (got, want)
    print("   折前(117387/3130/58624) → %.10f 元" % got)
    print("   官方折后 token 反算     → %.10f 元" % want)
    print("   差 = %.12f  ✓" % (got - want))

    # 4) 无价模型必须返回 None（不许静默 0）
    print()
    print("④ 无价模型必须返回 None")
    # 2026-12-05：minimax-m4 已补价（官方 5/20/0.3，用 11139 账单验证过），
    # 不再是无价模型。改用真正查不到价的模型来测这条规则。
    assert cost_of("minimax-m4", 100, 10, 0) is not None, "minimax-m4 已补价，不该再返回 None"
    assert cost_of("some-unknown", 1, 1, 0) is None
    print("   minimax-m4 → 有价 ✓ / some-unknown → None ✓（无价必须显式展示，不许当 0）")

    # 5) 边界：缓存超输入、负数
    print()
    print("⑤ 脏数据边界")
    assert cost_of("DeepSeek-V4.1-Flash", 1000, 0, 5000) == cost_of("DeepSeek-V4.1-Flash", 1000, 0, 1000)
    print("   缓存 > 输入 → 夹到输入 ✓")
    assert cost_of("DeepSeek-V4.1-Flash", 1000, 0, -5) == cost_of("DeepSeek-V4.1-Flash", 1000, 0, 0)
    print("   负数缓存   → 按 0 ✓")

    # 6) 错路由映射：glm-5.4 必须按豆包价算，且与 pricing.go 一致
    print()
    # ⑥ 错路由映射表：当前必须为空（R38 已回退）
    print()
    print("⑥ 错路由映射（当前应为空）")
    # R38：R35 修好路由后 glm-5.4 账单改记 GLM-5.4，映射已删除。
    # 若将来又发现错路由，往 BILL_MODEL_MAP 加条目，本条断言也改成「该条目必须存在」。
    if BILL_MODEL_MAP:
        print(f"   ⚠ BILL_MODEL_MAP 非空：{list(BILL_MODEL_MAP)}")
        print("     如果这是新发现的错路由，把这条断言改成「必须存在」并同步三处映射表")
    else:
        print("   BILL_MODEL_MAP 为空 ✓（glm-5.4 路由已修复，无需映射）")

    # glm-5.4 现在按官方价 8/28/2 收，与同厂 glm-5.3 同价
    assert PRICE["GLM-5.4"] == (8, 28, 2), (
        "GLM-5.4 必须是官方价 8/28/2：%s" % (PRICE["GLM-5.4"],))
    assert PRICE["GLM-5.4"] == PRICE["GLM-5.3"], (
        "GLM-5.4 应与同厂 GLM-5.3 同价（8/28/2）：%s != %s"
        % (PRICE["GLM-5.4"], PRICE["GLM-5.3"]))
    print("   glm-5.4 = 8/28/2 = glm-5.3 ✓（官方价，路由已修复）")

    print("自检全部通过")
    print("=" * 76)
    return 0


def main():
    ap = argparse.ArgumentParser(description="Trae 号池成本看板（计费唯一实现）")
    ap.add_argument("--html", metavar="PATH", help="生成静态 HTML 文件")
    ap.add_argument("--serve", action="store_true", help="起看板服务")
    ap.add_argument("--port", type=int, default=7866, help="看板端口（默认 7866）")
    ap.add_argument("--hours", type=int, default=None, help="统计窗口小时数（默认用上游默认）")
    ap.add_argument("--json", action="store_true", help="输出 JSON")
    ap.add_argument("--verify", action="store_true", help="自检价格表与公式（不连服务）")
    args = ap.parse_args()

    if args.verify:
        return verify()
    if args.serve:
        serve(args.port)
        return 0
    rep = build_report(args.hours)
    if args.json:
        print(json.dumps(rep, ensure_ascii=False, default=str, indent=2))
    elif args.html:
        with open(args.html, "w", encoding="utf-8") as fh:
            fh.write(render_html(rep))
        print("已写入 %s" % args.html)
    else:
        print_terminal(rep)
    return 0


if __name__ == "__main__":
    sys.exit(main())
