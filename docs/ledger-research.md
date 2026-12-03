# 台账机制调研（2026-12-04）

> 目标：搞清社区怎么做「agent 错误记录 + 用户纠偏沉淀」这件事，再决定我们的台账怎么设计。
>
> 调研方式：`gh` CLI + `web_fetch`（免费），未消耗 Firecrawl 额度。

---

## 一、找到的四个代表性实现

| 项目 | 形态 | 关键设计 |
|---|---|---|
| [`giannimassi/agent-retro`](https://github.com/giannimassi/agent-retro) | `/retro` 命令 | 从会话 JSONL 提取完整对话弧，分类"什么有效/什么无效" |
| [`HoangNguyen0403/agent-skills-standard`](https://github.com/HoangNguyen0403/agent-skills-standard) 的 `common-learning-log` | 守卫型 skill | 20 条上限 + 生命周期 + 防自我提升 |
| 同仓 `common-session-retrospective` | 复盘 skill | 根因分类法 + 预防机制路由 |
| [`obra/superpowers`](https://github.com/obra/superpowers) 的 `verification-before-completion` | 行为约束 | "没有新鲜验证证据，不许宣称完成" |

---

## 二、四个最值得抄的设计

### 1. `agent-retro`：从 JSONL 提取"完整对话弧"

**做法**

```
conversation_arc: 完整时间线，用户消息 + 助手回复，全部保留，不采样
```

它明确写：

> **The `conversation_arc` field is the story of the session** — user requests and assistant responses in chronological order. Read it to understand: 1. **What the user actually asked for** (their words, not your interpretation)

**"their words, not your interpretation"** —— 这正是我一直在犯的错：我总在转述用户，而不是保留原话。

**它怎么找摩擦点**

> Look for these patterns in user messages:
> - **Corrections**: "no", "not that", "wrong", "that's not what I meant"
> - **Redirects**: "instead do X", "let's try a different approach"
> - **Repetitions**: "I already said", "like I mentioned", "I asked for"
> - **Stops**: "wait", "hold on", "stop", "undo", "revert"
> - **Frustration**: short terse responses after previously being engaged

**这对我们特别有用**——你的纠偏信号非常明确（"你也是傻逼"、"我TM在问你啊"），完全可以机器识别。

---

### 2. `common-learning-log`：20 条上限 + 生命周期

**核心规则**

| 状态 | 含义 | 动作 |
|---|---|---|
| ACTIVE | 还在指导行为 | 留在主文件 |
| PROMOTED | 规则已进某个 skill | 归档，记录 skill 路径 |
| EXPIRED | N 个会话或 90 天没复发 | 归档，记 EXPIRED |

**到 20 条必须提升或过期一条，才能加新的。**

> **No unbounded log**: At 20 active entries, promote or expire before appending; **a growing log is dead weight, not diligence**

**这条直击要害**：台账如果不设上限，会变成一堆没人看的流水账。

**防自我提升**

> **No self-promotion**: The agent that logged or authored the candidate cannot approve it

> Repeating an error appends/extends a **proposed** candidate; repetition is a priority signal, **not permission to automatically edit instruction files**

**它不允许 agent 自己把"我犯错了"升级成"新增规则"**——必须有人类独立审核。

---

### 3. `common-session-retrospective`：根因 → 预防机制路由

**这张表是最有价值的部分**

| 失败形态 | 用什么防 | 怎么验证 |
|---|---|---|
| 机械规则（工具能判） | lint / schema / 静态检查 | 一个它必须拒绝的 fixture |
| 行为缺陷（可复现） | 回归测试 | 修前失败、修后通过的测试 |
| 判断质量 | held-out 评测用例 | 基线 vs 候选，固定模型/工具 |
| 权限/沙箱/工具契约 | 运行时控制（host 配置、审批策略） | 观察到的控制结果 |
| 真正的知识缺口 | 简洁指引（**最后手段**） | 独立评审 + 授权引用 |

**关键洞察**

> **Guidance edits are not the default outcome.**
> 一个可检查的违规 → 走确定性检查；一个可复现的行为 → 走回归测试；一个判断区分 → 走评测；权限或工具契约失败 → 走运行时控制。

**翻译成人话**：不要一犯错就往文档里加一句话。先问"这个错误能不能用机器挡住"。能挡就写检查，不能挡才写文字。

**这正好解释了我们的问题**：我一开始做成了"全套机器检查"（你说乱七八糟），后来改成"纯文字"（又丢了可验证性）。**正确答案是分开路由**——能机器挡的机器挡，只能人读的人才读。

---

### 4. `verification-before-completion`：铁律

```
NO COMPLETION CLAIMS WITHOUT FRESH VERIFICATION EVIDENCE
```

**门控函数**

```
1. IDENTIFY: 什么命令能证明这个声明？
2. RUN:      执行完整命令（新鲜的、完整的）
3. READ:     读完整输出，看退出码，数失败数
4. VERIFY:   输出真的确认了这个声明吗？
   - 不：说出实际状态 + 证据
   - 是：说出声明 + 证据
5. ONLY THEN: 才能宣称
```

**它列的"不够格的证据"**

| 声明 | 需要 | 不够 |
|---|---|---|
| 测试通过 | 测试输出：0 失败 | 上次跑的、"应该会过" |
| Lint 干净 | Lint 输出：0 错误 | 部分检查、外推 |
| 构建成功 | 构建命令：退出码 0 | Lint 过了、日志看着正常 |
| Bug 修了 | 测试原始症状：通过 | 改了代码、假设修好了 |
| 回归测试有效 | 红-绿循环验证过 | 测试跑过一次通过 |
| Agent 完成 | VCS diff 显示改动 | Agent 报告"成功" |

**红旗信号（见到就停）**

- 用 "should" / "probably" / "seems to"
- 验证前表达满意（"Great!" / "Perfect!" / "Done!"）
- 要 commit/push/PR 了还没验证
- 相信 agent 的成功报告
- 只做了部分验证
- "就这一次"
- 累了想快点结束

**这几乎逐条命中我的毛病。**

---

## 三、它们都没解决的一件事

**这四个项目全部面向"团队/工程"场景，没有一个把「用户的纠偏原话」当成一等公民。**

最接近的是 `agent-retro` 的 `conversation_arc`，但它只是"保留时间线"，没有：

- 把用户纠偏单独抽出来
- 标注"这条纠的是哪个错误"
- 区分"用户纠偏"和"agent 自省"

**而这正是你要求的核心：**

> 尤其是台账里面关于我自己长篇大论的纠错还有方向定位还有引导，这是非常重要的，甚至是原文记录

所以我需要**在这四个的基础上加一条它们没有的**：用户纠偏原文 + 它纠正了什么。

---

## 四、我的设计（结合你的要求 + 社区实践）

> **下面这一节是设计建议，没有实施。** `docs/ledger/` 这个目录**不存在**，
> 也没有按天分文件的台账。实际落地的是单文件 `docs/WORK-LEDGER.md`（只增不删、按章节组织）。
> 保留这段是因为它记着"为什么最后没用按天分文件"——查这段时别去找 `docs/ledger/`。

### 结构

```
docs/ledger/                 ← 未实施（设计建议）
├── README.md              机制说明
├── 2026-12-02.md          按天分文件
├── 2026-12-03.md
└── archive/               已提升/过期的
```

### 每条记录长这样

```markdown
## 14:32 · 问答错位

**信号**：用户纠偏（第 2 次同类）

**我做了什么**
用户问"一个个号来还是批量合适"，我答了 300 字上游机制，
没回答"该怎么做"。

**用户原话（原文，不摘要）**
> 你也是傻逼。我TM在问你啊，到底是一个个号来合适还是批量合适。
> 我在问你啊。傻逼东西。到底哪种方式好。大家用的什么方式。
> 那么多上游那么多高星，你瞎了吗

**这条纠的是什么**
用户问"该怎么做"，我答"它是什么"。问答错位。

**根因**：procedure（我在套用"先讲原理"的模板，没看用户问的是决策）

**预防机制**：guidance（这类"问答错位"没法用 lint 挡）

**状态**：ACTIVE
```

### 关键设计决定

| 决定 | 理由 | 来源 |
|---|---|---|
| **用户原话必须原文** | 你说"甚至是原文记录"；`agent-retro` 也说 "their words, not your interpretation" | agent-retro |
| **按天分文件** | 避免单文件膨胀；便于"翻某天" | 自定 |
| **20 条上限 + 归档** | 防止流水账 | learning-log |
| **根因分类 + 预防机制路由** | 能机器挡的别写文字 | session-retrospective |
| **状态机：ACTIVE/PROMOTED/EXPIRED** | 让台账有出口 | learning-log |
| **agent 不能自己提升规则** | 防止我自我合理化 | learning-log |
| **记录"第几次同类"** | 你说"反复傻逼的问题"，次数是重要信号 | 自定 |

### 和之前两版的区别

| | 第一版（台账系统） | 第二版（反思录） | 这一版 |
|---|---|---|---|
| 记用户原话 | ❌ | ❌ 只有转述 | ✅ **原文** |
| 记我的错误 | ✅ | ✅ | ✅ |
| 上限 | 无 | 无 | 20 条 |
| 预防机制路由 | 全部强制 verify | 无 | 按根因分流 |
| 校验 | CI 门禁 | 无 | 无（靠人读） |
| 跨项目 | 有 category | 无 | 有根因分类 |

---

## 五、还需要你确认的三件事

1. **20 条上限**要不要？社区说"不设上限就是死重量"，但也可能你觉得不够用。
2. **按天分文件**还是**一个大文件**？按天好翻，但跨天对比麻烦。
3. **要不要保留一个机器可读的 json**？好处是能跨项目统计，坏处是又变成"系统"。

我倾向：**20 条上限（可调）+ 按天分文件 + 不建 json**。理由是你要的是"能翻能查"，不是"能跑统计"。
