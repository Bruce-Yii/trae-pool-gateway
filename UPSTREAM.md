# UPSTREAM —— 上游依赖与版本钉扎

本仓库不自己实现 Trae 协议，直接跑社区里最成熟的那个网关。这里是选型依据和替换预案。

## 主选：traework2api-panel

| 项 | 值 |
|---|---|
| 仓库 | https://github.com/misakano7545/traework2api-panel |
| 镜像 | `ghcr.io/misakano7545/traework2api-panel` |
| 许可 | MIT |
| 语言 | Go（单二进制，零第三方依赖） |
| 监听 | `:7864`（本仓库只绑 `127.0.0.1`） |
| 配置 | `config.json`，`api_key` 只从这里读，不走 env |
| 凭证 | `auths/` 目录，一账号一文件 |

**为什么是它**：

1. 断流处理最细——README 里把「四条防线」和「上游无 done 时如实补 `finish_reason=length`」都写清楚了，这是踩过坑才会写的东西（对应 issue #1 / PR #20）。
2. 计费与 usage 字段修得干净：`cached_tokens`、`model` 回显、积分口径、价目表缺模型（#8 / #4 / #14）都逐个合了 PR。
3. 12 个 PR 全部自己出、逐条修，不是靠 issue 挂着。
4. 默认鉴权缺省安全：`api_key` 留空时只接受本机连接。

**已知短板**（用的时候绕开）：

- 账号上架以「登录链接 + 粘贴回调」为主，批量导入能力弱于 `trae2api-hub` → 本项目本来就不建议批量上架，恰好不冲突。
- 高并发 SSE 期间面板接口曾被连接池饿死（#7 / #9），已在后续版本修；本项目 `max_in_flight=2`，压力本来就不高。

## 备选：trae2api-hub

需要 CN/INTL 双区、或者要按 Key 看用量时换它。

| 项 | 值 |
|---|---|
| 仓库 | https://github.com/shuishuipingan/trae2api-hub |
| 许可 | MIT |
| 优点 | 双区账号池、JSON / refreshToken 导入、Key 级日配额、看板完整 |
| 风险点 | 入池链路曾长期是桩函数（issue #2 / #5 扒出来的），要先用「JSON 导入」而不是面板 OAuth |
| 已知：企业号不支持 | 会直接报 `unsupported_enterprise_account` |

## 不选

| 项目 | 原因 |
|---|---|
| `autumnsentiment/Trae2api-cn` | 并行工具调用 `arguments` 开头缺失的 bug 还开着（#24），PR #22 一周多没合 |
| `connectedGraph/trae2api-web` | 2026-10-11 后停更 |
| `Btluo1/cck` | 停更 |
| `jlcodes99/cockpit-tools` | 只做账号管理不出 API，且**无开源许可证**（保留所有权利），不能当依赖 |
| `magpie` + trae 插件 | 社区包自己标 Experimental，README 写明 CN 未在真号跑过 |

## SDK 使用纪律

本仓库把上游当依赖包用，规则如下：

1. **只消费上游发布的产物**，不消费它的源码：
   - 镜像：`ghcr.io/misakano7545/traework2api-panel:<tag>`（`.env` 的 `TW2API_TAG`）
   - 配置模板：`raw.githubusercontent.com/.../<tag>/config.example.json`（install.sh 现场拉取）
   - 参考 compose：`.../<tag>/docker-compose.yml`（upstream-sync.sh 拉来对 diff）

2. **不 fork schema**。没有任何 `config.json` 副本进仓库；策略全部走 `config/policy.jq`。
   补丁里的每个字段都要求在上游存在，否则 `jq` 直接报错——这样上游改字段名时，是 **install 失败**，不是"跑起来了但策略没生效"。

3. **不 fork compose**。保留三处有意差异（GHCR 镜像 / 绑回环 / 容器名+日志），其余照抄上游语义。

4. **升级三步**：
   ```bash
   ./scripts/upstream-sync.sh      # 契约没变才继续
   # 改 .env 的 TW2API_TAG
   ./scripts/install.sh            # 重新生成 config 并重启
   ```

5. **上游 schema 变了怎么办**：
   - `upstream-sync.sh` 报缺字段 → 改 `config/policy.jq` 的路径
   - 更新 `tests/fixtures/config.example.json` 快照
   - `./tests/smoke.sh` 通过后再升级

## 升级流程

1. 看 release notes，确认没有破坏性配置变更（`config.example.json` 字段是否新增/改名）。
2. 改 `.env` 的 `TW2API_TAG` 到具体版本号。
3. `docker compose pull && docker compose up -d`
4. `./scripts/healthcheck.sh` + `./scripts/pool-guard.sh`
5. 失败回滚：改回旧 tag，`docker compose up -d`。`auths/` 在宿主机上，不会丢。

## 版本记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-12-02 | 未钉扎（`latest`） | 仓库初始化，首次部署时钉到当时最新 release |
