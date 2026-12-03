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
7. **不重写上游已有的能力**：账号状态、积分、模型列表、用量、请求日志都在上游面板里，别再写一遍解析逻辑（`healthcheck.sh` 只查服务/池子/策略三件事）。
8. **复用纪律是硬检查，不是口号**：`scripts/reuse-guard.sh` **十条规则** + `upstream.lock` 自校验，在 `install.sh`、pre-push、CI 三处阻断。**不允许为了让检查通过而改守卫本身**；确实要放宽某条，必须同时改 `docs/04-risk.md` 并说明为什么那不是偷懒。
9. **任何"观测类"功能先问上游**：要加用量看板、告警、账号健康度之前，先确认上游面板/接口是否已有；有就指路，不实现。
10. **改了守卫或策略必须重建锁**：`scripts/reuse-guard.sh` 或 `config/policy.jq` 任何改动后，跑 `./scripts/upstream-sync.sh --write` 生成新的 `upstream.lock` 并一起提交。锁的意义是让"悄悄放宽规则"这件事必须在 diff 里显形。
11. **改 install/healthcheck 必须跑场景矩阵**：`bash tests/scenarios.sh`。只跑"顺利安装"一条路径等于没测——第一版就是这么把 8 个 bug 留给用户的。

12. **隐私模式必须开启**：所有企业号入池时 `PrivacyMode` 必须为 `true`。`batch-login.js` 登录后校验，关着直接拒绝入池（除非显式 `--allow-privacy-off`）；`pool-guard.sh` 会检查 auths 里的记录。

13. **服务端改动的验收必须在 Windows 侧做**：WSL 里 `curl 127.0.0.1:7865` 返回 200 **不算通过**。DSH 跑在 Windows，请求经 `wslrelay` 转发，Windows 侧的连接状态才是用户看到的真实状态。

```powershell
# 唯一合格的服务端验收
foreach ($p in @(7864,7865,7866)) {
  (Invoke-WebRequest "http://127.0.0.1:$p/healthz" -TimeoutSec 8 -UseBasicParsing).StatusCode
}
```

两个服务端必须保持 `request_queue_size >= 256`、`daemon_threads=True`、`allow_reuse_address=True`（`ShimServer` / `PanelServer`）。Python 默认 backlog 是 **5**，DSH 的 SSE 长连接能把队列占满，症状是「WSL 内 200、Windows 侧全超时、换任何模型都一样」。

**`wslrelay` 杀掉不会自愈**——不要 `Stop-Process wslrelay` 想「轻量重启」，只有 `wsl --shutdown` 能重建。代价是 WSL 里所有进程死掉，之后必须重跑 `start-all.sh`。

14. **不在生产实例上跑攻击/压测探针**：审计、DoS 验证、并发测试一律打沙箱（`tests/scenarios.sh` 用 7899）。确实要在生产上验证，先说明「这会中断服务 N 秒」并等确认。这条是 2026-12-04 把 7865 打挂两次之后加的。

15. **改共享 HTTP 解析代码要横向扫同类**：修 `Content-Length` 的 `ValueError` 时漏了 `OverflowError`，同一个文件两处、同一天复发。改这类代码必须 `grep` 全部读取点（`int(self.headers`、`rfile.read`）一次改完。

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

开工先读 `docs/WORK-LEDGER.md` 的当前共识、最近记录和未闭环纠偏，并加载 `agent-collab-ledger` Skill 读取公共规则；若宿主无法发现该 Skill，再读 `projects/agent-collab-ledger/docs/GLOBAL-COLLAB-RULES.md`。重要决定、用户重要原文、实质推进或失败、犯错纠偏、旧结论推翻及交接，当轮主动更新，无需用户提醒；普通问答不灌水。真实状态须带依据与未验证边界。

台账**不复制** `PROJECT.md` / `PROBLEMS.md` / `TODO.md` / `REFLECTIONS.md` 的内容，只登记职责与补缺口：

| 文件 | 负责什么 |
|---|---|
| `docs/WORK-LEDGER.md` | 当前共识 / 用户原文 / 错题闭环状态 |
| `docs/PROJECT.md` | 项目在做什么、卡在哪、要做成什么样 |
| `docs/PROBLEMS.md` | 项目缺陷（全部实测） |
| `docs/TODO.md` | 待办优先级 |
| `docs/REFLECTIONS.md` | Agent 错误模式（完整 20 条） |
<!-- collab-ledger:end -->

