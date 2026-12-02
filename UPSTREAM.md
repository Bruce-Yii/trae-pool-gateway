# UPSTREAM —— 上游依赖与版本钉扎

本仓库不自己实现 Trae 协议，直接跑社区里最成熟的那个网关。这里是选型依据和替换预案。

## 主选：traework2api-panel

| 项 | 值 |
|---|---|
| 仓库 | https://github.com/misakano7545/traework2api-panel |
| 产物 | GitHub Release 二进制（`linux-amd64` / `linux-arm64` / `windows-amd64`） |
| 许可 | MIT |
| 语言 | Go（单二进制，零第三方依赖） |
| 监听 | `127.0.0.1:7864`（由我们的 policy 强制） |
| 配置 | `config.json`，`api_key` 只从这里读，不走 env |
| 凭证 | `auths/` 目录，一账号一文件 |
| 面板 | `http://127.0.0.1:7864/panel/`（根路径 404，已实测） |

**为什么不用它的容器镜像**：GHCR 包匿名拉不到（`latest` / `main` / 版本 tag 全部 `manifest unknown`，2026-12-02 实测）。Release 二进制带 `checksums.txt`，反而更适合钉扎。

**为什么是它**：

1. 断流处理最细——四条防线、上游无 `done` 时如实补 `finish_reason=length`（#1 / PR #20）。
2. 计费与 usage 字段修得干净：`cached_tokens`、`model` 回显、积分口径、价目表缺模型（#8 / #4 / #14）都逐个合了 PR。
3. 12 个 PR 全部自己出、逐条修，不是靠 issue 挂着。
4. 默认鉴权缺省安全：`api_key` 留空时只接受本机连接。

**已知短板**：

- 账号上架以「登录链接 + 粘贴回调」为主，批量导入能力弱于 `trae2api-hub` → 本项目本来就不建议批量上架。
- 高并发 SSE 期间面板接口曾被连接池饿死（#7 / #9），已在后续版本修；本项目 `max_in_flight=2`，压力本来就不高。

## 备选：trae2api-hub

需要 CN/INTL 双区、或者要按 Key 看用量时换它。

| 项 | 值 |
|---|---|
| 仓库 | https://github.com/shuishuipingan/trae2api-hub |
| 许可 | MIT |
| 优点 | 双区账号池、JSON / refreshToken 导入、Key 级日配额、看板完整 |
| 风险点 | 入池链路曾是桩函数（issue #2 / #5），要先用「JSON 导入」而不是面板 OAuth |
| 已知 | 企业号不支持，会报 `unsupported_enterprise_account` |

## 不选

| 项目 | 原因 |
|---|---|
| `autumnsentiment/Trae2api-cn` | 并行工具调用 `arguments` 开头缺失的 bug 还开着（#24），PR #22 一周多没合 |
| `connectedGraph/trae2api-web` | 2026-10-11 后停更 |
| `Btluo1/cck` | 停更 |
| `jlcodes99/cockpit-tools` | 只做账号管理不出 API，且**无开源许可证** |
| `magpie` + trae 插件 | 社区包自标 Experimental，README 写明 CN 未在真号跑过 |

## SDK 使用纪律

1. **只消费上游发布的产物**：
   - 二进制：`github.com/<repo>/releases/download/<tag>/traework2api-panel-<tag>-linux-<arch>.tar.gz`
   - 配置模板：包内自带的 `config.example.json`（同版本，无需额外下载）
   - 校验：`upstream.lock` 里存 amd64/arm64 的 sha256，`install.sh` 逐字节校验

2. **不 fork schema**。没有任何 `config.json` 副本进仓库；策略全部走 `config/policy.jq`，
   字段缺失直接报错。

3. **不引入第二套部署**。只用二进制 + systemd；不维护 compose/容器路径。

4. **升级三步**：
   ```bash
   ./scripts/upstream-sync.sh            # 契约检查（字段还在不在）
   # 改 .env 的 TW2API_VERSION，再重建锁：
   ./scripts/upstream-sync.sh --write
   sudo ./scripts/install.sh             # 下载新二进制、校验、重启
   ```

5. **上游 schema 变了怎么办**：
   - `upstream-sync.sh` 报缺字段 → 改 `config/policy.jq` 的路径
   - 更新 `tests/fixtures/config.example.json` 快照
   - `./tests/smoke.sh` 通过后再升级

## 版本记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-12-02 | `v2026.11.25.1753` | 首次钉扎。amd64 sha256 `cdf8e14c…`，arm64 `ede1e6d3…`。端到端实测通过（healthz/panel/401/仅回环监听） |
