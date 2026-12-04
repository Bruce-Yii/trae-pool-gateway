# AGENTS.md - trae-pool-gateway

本文件只写本项目特有、且与工作区根 AGENTS.md 不同的规则。通用规则见工作区根。

## 项目定位（先读这个，别改）

自用级 Trae 小号池网关（CN / 国际双区）。**只服务本机 / 本 tailnet 内的几个人**，不对外、不分发 Key、不做计费。

任何让本项目"服务更多外部请求"的改动，都是越界，先提出来讨论，不要直接实现。

## 硬约束

1. **不把凭证写进仓库**：`auths/`、`data/`、`config/config.json`、`*.key`、`*.pem`、`.env` 全部 gitignored，任何情况下不得提交或写进文档示例。
2. **不加自动化规避检测的能力**：代理池、指纹伪造、请求指纹清洗、批量自动登录脚本，一律不加（理由见 `docs/04-risk.md`）。
3. **池子上限调整要留论证**：`scripts/pool-guard.sh` 默认 10/12 软硬上限，可用 `TRAE_POOL_MAX` / `TRAE_POOL_SOFT` 放开；调整前先改 `docs/04-risk.md` 的论证，别只为"能装更多号"而放宽。
4. **签到保持关闭**：除非有新的实测证据推翻 issue #190 的结论，否则 `schedule.checkin_enabled` 必须是 `false`。
5. **策略用脚本校验，不靠记性**：改配置后跑 `./scripts/pool-guard.sh`。
6. **不 fork 上游**：不往仓库里放 `config.json` 副本、不复刻上游部署配置。策略一律写进 `config/policy.jq`；上游字段改名时要让 install **报错**，不许悄悄兼容。升级先跑 `./scripts/upstream-sync.sh`。

   **例外：允许源码级修补统计口径 bug（2026-12-04 起）**。`scripts/build-patched.sh` 会从钉死的 tag 重新 clone 上游源码、打一处补丁再编译，这是**源码级 fork**，与上一条并不矛盾——但必须同时满足三条，缺一条就不许合：

   ① `upstream.lock` 的 `sourceBuild` 段记录 `builtSha256` + `patchScriptSha256` + `patches` + `docRef`（`./scripts/upstream-sync.sh --write` 生成，守卫第 9 条会核对）；
   ② `docs/04-risk.md` 留下论证（为什么必须改源码、为什么不是"自研基础设施"）；
   ③ 补丁内容**写死在脚本里**，可审计、可 diff；不许在部署机上手工改上游源码。

   依据：上游 `internal/usage/usage.go` 的 `Recorder.Add` 把失败请求的 token 也算进台账，官方计费只算成功请求。实测 11125 号输出偏差 +14.2%、金额偏差 +24.6%（`docs/04-risk.md` 末节）。补丁只动 3 行，其余全部复用上游。
7. **不重写上游已有的能力**：账号状态、模型列表、用量、请求日志都在上游面板里，别再写一遍解析逻辑（`healthcheck.sh` 只查服务/池子/策略三件事）。
8. **复用纪律是硬检查，不是口号**：`scripts/reuse-guard.sh` **十条规则** + `upstream.lock` 自校验，在 `install.sh`、pre-push、CI 三处阻断。**不允许为了让检查通过而改守卫本身**；确实要放宽某条，必须同时改 `docs/04-risk.md` 并说明为什么那不是偷懒。
9. **任何"观测类"功能先问上游**：要加用量看板、告警、账号健康度之前，先确认上游面板/接口是否已有；有就指路，不实现。
10. **改了守卫或策略必须重建锁**：`scripts/reuse-guard.sh` 或 `config/policy.jq` 任何改动后，跑 `./scripts/upstream-sync.sh --write` 生成新的 `upstream.lock` 并一起提交。锁的意义是让"悄悄放宽规则"这件事必须在 diff 里显形。
11. **改 install/healthcheck 必须跑场景矩阵**：`bash tests/scenarios.sh`。只跑"顺利安装"一条路径等于没测。

12. **隐私模式必须开启**：所有企业号入池时 `PrivacyMode` 必须为 `true`。`batch-login.js` 登录后校验，关着直接拒绝入池（除非显式 `--allow-privacy-off`）；`pool-guard.sh` 会检查 auths 里的记录。

13. **服务端改动的验收必须在 Windows 侧做**：WSL 里 `curl 127.0.0.1:7865` 返回 200 不算通过。

```powershell
foreach ($p in @(7864,7865,7866)) {
  (Invoke-WebRequest "http://127.0.0.1:$p/healthz" -TimeoutSec 8 -UseBasicParsing).StatusCode
}
```

两个服务端必须显式设 `request_queue_size >= 256`、`daemon_threads=True`、`allow_reuse_address=True`（`ShimServer` / `PanelServer`）。**不要依赖默认值**——Python 默认 backlog 只有 5，DSH 的 SSE 长连接几条就能把队列占满。

- 症状「WSL 内 200、Windows 侧全超时、任意模型都一样」→ 查 backlog 和 wslrelay。
- 不要 `Stop-Process wslrelay`（杀掉不会自愈）。重建只能 `wsl --shutdown`，代价是 WSL 里所有进程死掉，之后必须重跑 `start-all.sh`。

14. **不在生产实例上跑攻击/压测探针**：审计、DoS 验证、并发测试一律打沙箱（`tests/scenarios.sh` 用 7899）。要在生产上验证，先说「会中断服务 N 秒」并等确认。

15. **改共享 HTTP 解析代码要横向扫同类**：`grep` 全部读取点（`int(self.headers`、`rfile.read`）一次改完，不要只修报错的那一处——同一处解析往往有多个异常类型（`ValueError` 修完还有 `OverflowError`），隔一个提交就会复发。

16. **积分已从本项目彻底移除**（2026-12-04）：`credits`/`credits_limit` 是上游积分包字段，但 ① 不参与基础会话扣费（官方明细 223 行「消耗来源」全是「基础用量」）② 计数器不刷新（实测 90 分钟不动一分）③ 无法兑换额度（额度耗尽的号用积分也兑不出）。**所以它是假信息，不是次要信息。** 上游结构体字段不能删（删了编译不过），但禁止在面板/脚本/文档里显示或计算它。禁止任何 `credits × 汇率` 换算。

17. **不许单用「上游」这个词**：它在本项目里指过四种不同的东西，导致反复沟通成本。一律写具体名称：

| 不写 | 写 |
|---|---|
| 上游仓库 | `misakano7545/traework2api-panel`（要指名就说全名） |
| 上游二进制 | `app/tw2api` |
| 上游面板 | `internal/panel/app.js`（面板前端） / `internal/panel/panel.go`（面板后端） |
| 上游 API / 官方 | **TRAE 官方**（`console.enterprise.trae.cn`）——唯一真正的外部依赖 |

**关键认知**：`app/tw2api` 是**我们自己编译的代码**（源码级补丁，想改就改），不是不可碰的第三方服务。
中间那层不是「上游」，是构建产物。只有 TRAE 官方才是真正的外部依赖。

18. **导入/生成数据的验收必须包含「人能不能认出来」**（2026-12-05）：

    **事故**：导入 20 个账号后，我只验证了「healthz 200」「20 个号都加载了」「18/18 能调通」，
    但后 10 个号的 `nickname` 是空字符串 —— 面板显示 `440290048` 而不是 `11138`，
    用户拿着 TRAE 后台的邮箱**根本找不到对应的号**。

    **直接原因**：我的 `import-accounts.js` 取的是 `info.ScreenName || info.NickName
    || info.UserInfo.ScreenName` —— **这三个字段全都不存在**。真实字段是
    `userInfo.UserInfo.Name`（用真实 callback 数据验证过）。

    **更严重的错误**：我第一版结论写「后 10 个号的回调 ScreenName 是空字符串」，
    **把「我没找对字段」写成「对方没给数据」。** 这比 bug 本身更糟 —— 它让别人
    去查一个不存在的问题。

    这和 2026-12-04「账号池被清空」是同一类错误：**我验证的是后端数据，不是用户看到的东西。**

    **规则**：

    | 做 | 不做 |
    |---|---|
    | **先抓一次真实响应/回调存下来，打印完整结构，照着写字段名** | 凭印象猜字段名 |
    | 打开面板，**肉眼确认**新数据长什么样 | 只看 API 返回 200 |
    | 检查每个字段**是否为空**（nickname / email / uid） | 只检查「有没有这条记录」 |
    | 问一句「用户看到这个列表能认出哪个是哪个吗」 | 假设「有 uid 就够了」 |
    | 出问题时**先验证自己的代码**，再怀疑对方 | 把自己的 bug 写成「对方的行为」 |

    **硬性要求**：
    - 导入脚本的**必填字段取不到就抛错**，不许静默写空串
    - `pool-guard.sh` 必须检查 `auths/*.json` 的 `nickname` / `email` 非空
    - 面板显示必须有兜底链：`nickname || 邮箱数字 || uid`，**永远不显示纯 uid**

19. **模型名 ≠ 实际跑的模型**（2026-12-05）：

    **事故**：`glm-5.4` 在 TRAE 服务端被路由到豆包（Doubao-Seed-Evolving）。
    我们发 `glm-5.4__max`，用户拿到豆包的输出，账单按豆包价记。
    网关返回的 `model: glm-5.4-max` 只是**回显请求**，不能证明 TRAE 真的用了 GLM。

    **规则**：
    - **验证模型是否真的生效，只能问模型本身**（「你是什么模型？」），不能看返回的 `model` 字段
    - 新增模型/怀疑路由错时，跑一遍身份自检：每个模型问一次，比对自称
    - 已知不可靠的模型名要写进文档并在面板标注

    **已知结果**（2026-12-05 实测）：
    ```
    glm-5.4          → 自称"豆包"   ✗ 路由错
    glm-5.3/5.3-flash/5.3-flashx → 自称"GLM"  ✓
    DeepSeek-V4.1-Flash-1017 → 自称"DeepSeek" ✓
    ```

20. **对账前先确认「折扣怎么实现」**（2026-12-05）：

    TRAE 的「5 折」是把 **token 减半**，不是把金额乘 0.5。官方导出里
    `Token消耗（折前）` 恰好是 `Token消耗` 的 2 倍，金额 = 折后token × 原价。

    **我犯过错**：第一版对账把折后 token 又乘了 0.5，得出「TRAE 少收一半」的错误结论。
    任何对账脚本都要先用官方数据反验证公式，再算别的。

## 本项目的坑

- **克隆后第一件事**：`./scripts/install-hooks.sh`。pre-push 钩子会在每次推送前跑 `reuse-guard` + `smoke`，不过就拒绝推送。没装钩子 = 只剩 CI 一道闸。
- 私有仓库的分支保护要 GitHub Pro（免费版 API 返回 403），所以别指望"合并被 CI 卡住"，本地钩子才是主力。
- 上游二进制默认 `api_key` 为空 = 不鉴权；`install.sh` 会生成，别手工留空。
- 面板会改 `config/config.json`，所以 `config/` 必须可写（systemd 单元里已放行）；只读会导致面板保存失败。
- 面板地址是 `/panel/`，根路径 404（上游行为，实测）。`tailscale serve` 不同版本参数不同（`--bg 7864` vs `--bg http://127.0.0.1:7864`），脚本里做了探测。
- Trae 授权页只认 IDE 自己的 `127.0.0.1` 回调，远程上架账号必须用上游的粘贴回调方式，不要试图改成 tailnet 域名（上游 README 明确实测过不行）。

## 文档口径

风险相关的结论要写"依据"（哪个 issue / 哪条 PR / 哪次实测），不要写"一般来说""建议"。这个项目里所有设计决定都是被具体故障打出来的。

<!-- collab-ledger:begin -->
## 项目协作台账

开工先读 `docs/WORK-LEDGER.md` 的当前共识、最近记录和未闭环纠偏，并加载 `agent-collab-ledger` Skill 读取公共规则；若宿主无法发现该 Skill，再读 `../agent-collab-ledger/docs/GLOBAL-COLLAB-RULES.md`。重要决定、用户重要原文、实质推进或失败、犯错纠偏、旧结论推翻及交接，当轮主动更新，无需用户提醒；普通问答不灌水。真实状态须带依据与未验证边界。

台账**不复制** `PROJECT.md` / `PROBLEMS.md` / `TODO.md` / `REFLECTIONS.md` 的内容，只登记职责与补缺口：

| 文件 | 负责什么 |
|---|---|
| `docs/WORK-LEDGER.md` | 当前共识 / 用户原文 / 错题闭环状态 |
| `docs/PROJECT.md` | 项目在做什么、卡在哪、要做成什么样 |
| `docs/PROBLEMS.md` | 项目缺陷（全部实测） |
| `docs/TODO.md` | 待办优先级 |
| `docs/REFLECTIONS.md` | Agent 错误模式（完整 20 条） |
<!-- collab-ledger:end -->

