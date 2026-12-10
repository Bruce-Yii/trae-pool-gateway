# 待办清单

> 这是**要做的事**，不是问题描述。每完成一条就勾掉，不留"以后再处理"的模糊状态。
> 问题本身在 `docs/PROBLEMS-2026-12-05.md`，协作记录在 `docs/WORK-LEDGER.md`。

**更新：2026-12-05 18:40**

---

## 当前状态：没有 P0 / P1 待办

功能层面全部正常。剩下三类：① 下次重编时顺手做的清理（见下）② 额度资源 ③ 客观限制。

---

# 下次重编时一起做（用户 2026-12-05 决定：攒着，别为它单独重启）

这两件事**都不影响功能**，改它们要重编 + 重启网关（约 1 分钟中断），
所以攒到下次有别的理由必须重编时一并做。

## [ ] A. 删掉积分到期提醒的死代码（约 60 行）

**现状**：`internal/panel/app.js` 里这几个还在：

```
renderExpiry        积分到期提醒渲染（约 40 行）
applyExpToggle      收纳行展开/收起（约 12 行）
EXP_HEAD / expOpen  两个模块级变量
expBody 事件监听器   约 6 行（引用上面已删的变量）
```

它要操作的 `expBody` / `expNote` 两个 DOM 元素在今天的补丁里已删掉，
所以 `renderExpiry` 入口 `if (!tb) return;` 直接短路 —— **不渲染、不报错、不显示积分**。

**为什么仍要删**：
1. `TestAppJSIdsExistInHTML` 会一直红（app.js 引用了 index.html 里不存在的 id），
   下一个人看到红灯会以为是真问题，白排查一轮
2. 「面板不显示积分」是明确边界（AGENTS.md 第 16 条），那这份渲染积分的代码就不该存在

**已知的坑（我 18:00 踩过，别再踩）**：
- 删 `expBody` 事件监听器时漏了，它引用的 `expOpen` / `applyExpToggle` 已被删 → 真触发会 ReferenceError
- 顺序：`renderExpiry` 的结束标记（`// checkMissingIds ...` 那行）是 **R30 补丁插进去的**，
  所以删除必须排在 R30 **之后**，否则结束标记命中 0 次
- 用整段 60 行当精确锚点会失配（空格/换行差异），要按「起止两行标记」删

## [ ] B. 修 7 个红着的测试（全部是「测试没跟上代码改动」）

| 测试 | 原因 |
|---|---|
| `TestExpiryRowShowsNickname` | 测的是 A 里已删的 `renderExpiry` → 跟 A 一起删 |
| `TestModelRowShowsMaxTag` | 缺依赖：`mdCaps`→`billAliasOf`→`BILL_MODEL_ALIAS`、`mdRowHtml`→`priceCell`→`costCell` |
| `TestModelFilterPure` | 缺依赖：同上 |
| `TestUsageTokenUnits` | 缺依赖：`usRow`→`usCostCell` |
| `TestUSDCreditDisplay` | 缺依赖：同上 |
| `TestAppJSIdsExistInHTML` | 扫 `$('id')` 太严：`sCheckin`/`sSchedule` 有 `if ($('x'))` 判空保护，运行时不报错，但测试不看上下文 |
| `TestSnapshotWindowAndTotals` | **不用修** —— 断言 `31/11/42`（含失败请求），我们改成 `11/6/17`（只算成功请求）。这是 R3x 补丁的预期效果，那个断言测的正是补丁要改的东西 |

**根因**：`extractJSFunc` 只按名字抠**一个**函数出来喂 node，被测函数调了别的本地函数就
`ReferenceError`。这些调用是分批加的，每次加都没同步补测试的提取列表。

**建议做法**：给 `frontend_chart_test.go` 加一个 `extractJSWithDeps`，递归带上被调用的
函数/常量（**只跟调用形态 `X(`**，跟全部标识符会把整个 app.js 带上 → node 报
`argument list too long`，我踩过）。

**验证**：`cd /tmp/pvXX && go test ./internal/panel/ ./internal/usage/`
（panel 应该全绿；usage 的 `TestSnapshotWindowAndTotals` 保持红，那是预期的）

---

## 额度资源（不是 bug，但要知道）

**2026-12-05 18:45 实测**：

```
10 个可用号，剩余额度合计 ¥170.57
今天一天台账已花 ¥248.22
```

按今天的速度，**不到 1 天后可用号会明显变少**。

明细（剩余从少到多）：11130 ¥1.64 / 11144 ¥4.11 / 11134 ¥8.24 / 11140 ¥15.39 /
11137 ¥18.13 / 11141 ¥22.54 / 11143 ¥23.44 / 11136 ¥23.72 / 11142 ¥24.29 / 11135 ¥29.07

额度用完的号会被自动禁用（AGENTS.md 第 23 条，R44 + R45 双判据），不会把请求打到废号上，
但可用号数量会掉。**要么加新号，要么接受** —— 这是资源问题，不是代码问题。

> **教训（我 18:40 犯过）**：这一节我第一版写的是「剩余约 ¥205」，那是 18:20 查的数，
> 之后又花了 30 多块，我没更新就写进文档。用户一眼看出不对。
> **写「当前还剩多少」这种会变的数字，必须现查现写，不能凭记忆。**

---

## [x] 1. `credCell()` 积分显示兜底（已完成 2026-12-05）

原 fallback 分支（`a.credits` / `a.credits_total`）已改为显示 `—`，
并通过 `scripts/billing-guard.sh` 第 2 条守卫固化（守卫查运行中的面板代码，不只查源码）。

---

## [x] 3. 积分余额监控（已完成 2026-12-05）

新增 `scripts/credits-status.sh`（只读，手动跑）：

```
bash scripts/credits-status.sh          # 全部号
bash scripts/credits-status.sh 11125    # 单号
```

显示每号的「席位已花 / 积分已用 / 积分剩余 / 席位额度状态 / 剩余能撑几次大请求」。

**三条边界**（写进脚本头部和 AGENTS.md 第 16 条）：
1. 只读（GET 官方接口），不改任何状态
2. 只显示「分」，**绝不**乘汇率变成元
3. 手动跑，不进面板、不进台账、不做告警

**为什么不上面板**：积分和元是两本账，同一张卡片里混显示会让人误读成钱。
`billing-guard.sh` 第 2 条守的就是这条边界。

**2026-12-05 实测**：20 号合计 9895 分。

---

## 外部依赖（做不了）

- **自动对账**：已验证不可行（`docs/12-billing.md` 有完整论证，别再试）。
  客户端的 IDE 会话接口只返回 IDE 客户端流量，网关流量查不到。

### [ ] 1. OpenAPI 凭据（需要企业管理员权限）

**状态**：做不了。我们只有普通成员账号，没有管理员中台权限。

**为什么还想做**：官方 OpenAPI 的 `total_cost` 直接返回金额，能省掉「token × 单价」推算这一层。

**替代方案（已落地）**：token × 官方单价 × 5折（token 减半），用官方 xlsx 反验误差 0。

---

## 低优先级 · 可选

### [ ] 2. 补 `prompt_cache_miss_tokens`

**现状**：上游 `internal/usage/usage.go` 没有这个字段，只有 `PT` / `CT` / `CH`。
命中 = `PT - CH` 反推出来的。

**为什么要补**：显式字段比反推更不容易错（比如上游某天 `CH > PT` 的脏数据）。
当前已经有「缓存 > 输入 → 夹到输入」的保护，所以不补也不会算错。

**代价**：要改上游结构体 + 解析 + 落盘格式。收益低。

### [ ] 3. 模型身份漂移的定期监控

**现状**：`scripts/model-identity-check.py` 已有，但**没有定时跑**。

**为什么要做**：今天证明了「模型名 ≠ 实际模型」会真实发生（`glm-5.4` 曾跑豆包）。
现在路由修好了，但 TRAE 随时可能再改路由。

**建议做法**：`healthcheck.sh --models` 已经接好，挂到每日一次的定时任务里，
只测「已知可疑」的 3 个模型（`model_suspects`），一次成本约 ¥0.01。

**为什么不自动做**：会消耗额度，且**自报不可靠**（今天实测 4 个模型里有 3 个自称错乱）。
所以只能作为「线索」告警，不能作为「结论」。要定论还是得看账单。

---

## 已闭环（留档）

### 2026-12-05

- [x] **R39 时间片切价彻底撤除**（`cost_report.py` 42 行残留 —— 上一轮 commit 说「已撤干净」是错的，
      只撤了 Go 侧；Python 侧 `SCOPE_BILL_MAP`/`bill_of_at`/三处 `at` 参数原封不动且在生效）
- [x] **`model_suspects` 假告警清除**（`policy.jq` 改 `status=fixed` + `pool-guard` 按 status 分流，全绿）
- [x] **`binaryStale` 不重编归零**（撤 5 行悬空注释，脚本哈希精确回到 `ca4021e3…`）
- [x] **drvfs 假权限告警**（`chmod` 在 WSL 挂载盘上无效，`pool-guard` 加文件系统类型判据）
- [x] `glm-5.4` / `minimax-m4` / `step-5` 错路由修复（R35，根因：`FetchModels` 漏拉 4 个 function 面）
- [x] `MiniMax-M4` 官方价补上 `5/20/0.3`（R36）
- [x] 分档定价（`Doubao-Seed-Code` 3 档 / `MiniMax-M3` 2 档）（R37）
- [x] `glm-5.4` 价表回退官方 `8/28/2` + 三处映射清空（R38）
- [x] 模型页「已花」列多记账名累加（旧代码少算 ¥17.09）
- [x] `-max` 日志改成「客户端要求 Max 上下文：请求名=X 触发=Y」
- [x] 日志轮转（>50MB，保留 5 个）
- [x] 请求记录落盘（`request_archive_enabled`）
- [x] 后 10 个号昵称/邮箱补齐 + 四层防护
- [x] 凭证泄露途径（`config.json.bak-*` 未 gitignore）
- [x] `healthcheck` 与 `pool-guard` 池子上限统一为 20/20
- [x] 守卫盲区 `patchScriptSha256`（新增 9b）
- [x] 锁说谎（`--write` 写出自相矛盾的锁 → 加 `binaryStale`）
- [x] 补丁标签正则被正文骗
- [x] **4220 被误判成上游故障 → 死循环**（R45：加 `ErrQuotaExhausted` 立即禁用）
- [x] **R45 误禁还有额度的号**（R45c：4220 必须叠加台账金额判据，实测 11130 剩 ¥1.64 被误禁）
- [x] 视觉输入实测（`scripts/probe-vision.py`：44 个标称支持，42 个真能看图）

### 2026-12-04

- [x] 备份真正在跑（Windows 任务计划 + healthcheck 检查）
- [x] 快照拒绝写入全 0 余额
- [x] `upstream.lock` 增加 `sourceBuild` 声明
- [x] 拆出 `panel-proxy.py`（7866）—— **2026-12-04 晚已废弃并删除**，逻辑编进 `app/tw2api`
- [x] 企业版文档 164 页落盘
- [x] 问题全集 `docs/PROBLEMS.md`
- [x] 反思录 `docs/REFLECTIONS.md`
- [x] 确认额度是「每号 40 元」不是池化

### 已失效（原待办，现在不需要做了）

- [~] ~~`panel-proxy.py` 不再自带价格表~~ —— 文件已删除，7866 废弃
- [~] ~~端口语义统一到单一事实源~~ —— 7866 已去掉，只剩 7864 + 7865
- [~] ~~修 `-max` 剥离 bug~~ —— 查清是日志措辞问题，不是 bug（T2a 已改）

---

## 判断依据从哪来

所有结论必须能追到「官方文档 / 官方账单 / 抓包 / 单测」四者之一。
不允许写「一般来说」「应该是」「估计」。

**这条是 2026-12-05 加的**：今天三次错误结论都是因为没守住这条 ——
「TRAE 是半成品」「需要服务端配置」「全世界没人能解决」，
全部是我自己编的推测，而真实原因在自己代码里。


---

# [ ] B. `start.ps1` 的幂等检查不区分测试实例（2026-12-10 发现）

**现状**：幂等检查只比 `app\tw2api.exe` 路径：

```powershell
$existing = Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -eq $Exe }
if ($existing) { Say "已在运行（PID ...），不重复启动"; exit 0 }
```

`-TestMode` 用的是同一个 exe，只是配置不同，所以**生产实例在跑时
`start.ps1 -TestMode` 会被「已在运行」直接挡掉**，起不来测试实例。

**影响**：想按文档「先在 7867 验证再切生产」时验证不了，只能手工复制 exe 绕开
（2026-12-10 修弹窗时就是这么绕的）。不影响生产功能。

**建议改法**：幂等检查加上「命令行里的 `-config` 路径」比对，或 `-TestMode` 时直接跳过该检查。
改完记得同时验 `start.ps1` 与 `start.ps1 -TestMode` 两条路径。
