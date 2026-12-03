# 文档索引

本仓库的文档按**读者**分四组。不知道从哪看，按下面顺序：

| 你是谁 | 先看 | 再看 |
|---|---|---|
| 第一次部署 | [`02-deploy.md`](02-deploy.md) | 对应场景篇（02a/02b/02c） |
| 要接客户端 | [`10-clients.md`](10-clients.md) | [`01-architecture.md`](01-architecture.md) |
| 出问题了 | [`11-troubleshooting.md`](11-troubleshooting.md) | [`05-runbook.md`](05-runbook.md) |
| 要理解为什么这么设计 | [`01-architecture.md`](01-architecture.md) | [`04-risk.md`](04-risk.md)、[`decisions/`](decisions/) |

## 全部文档

| 编号 | 文档 | 一句话 |
|---|---|---|
| 01 | [架构](01-architecture.md) | 选型理由、数据流、为什么是二进制 + systemd 而不是容器 |
| 02 | [部署总览](02-deploy.md) | 裸机到可用的通用步骤；四场景对比 |
| 02a | [云服务器](02a-deploy-server.md) | 安全组、异地备份、机房 IP 风险、企业号完整流程 |
| 02b | [笔记本 / WSL](02b-deploy-laptop.md) | 临时验证用；休眠与网络漂移的坑 |
| 02c | [Mac mini](02c-deploy-mac.md) | 原生运行（源码构建 + launchd），不需要虚拟机 |
| 03 | [账号管理](03-accounts.md) | 上架、轮换、库存纪律、什么时候剔号 |
| 04 | [风险边界](04-risk.md) | 止损线、为什么不反检测、白名单放宽的每次论证 |
| 05 | [运维 Runbook](05-runbook.md) | 日常巡检、故障分级 P1~P5、恢复与升级 |
| 06 | [企业 / 团队版](06-enterprise-accounts.md) | 企业号凭证、关闭 ug 探测、批量登录、缓存网关 |
| 07 | [本机运行](07-local-operation.md) | Windows + WSL 日常操作：端点、启停、自检、端口变量 |
| 08 | [思考强度](08-thinking-effort.md) | 客户端能调 / 反代不能调的原因（协议 + 加密实证） |
| 10 | [客户端接入](10-clients.md) | OpenAI / Anthropic / Codex / Cherry / Cline / DSH 的具体填法 |
| 11 | [排障手册](11-troubleshooting.md) | 症状 → 原因 → 处置，按报错码索引 |

根目录另有：

- [`README.md`](../README.md) —— 项目定位、架构、快速开始
- [`UPSTREAM.md`](../UPSTREAM.md) —— 上游版本钉扎与替换方案
- [`AGENTS.md`](../AGENTS.md) —— 给 AI 协作者的硬约束（人类读者可跳过）

## 三个必须记住的事实

1. **端口**：`7864` 是网关本体（上游原版面板 + API），`7865` 是给客户端用的注入壳入口，
   `7866` 是面板代理（面板补丁 + `/cost` 看板）。
   - 客户端必须用 **7865**，否则上游返回 `4001 param is invalid`。
   - 看面板用 **7866**（`http://127.0.0.1:7866/panel/`），7864 的 `/panel/` 是原版、没有补丁。
   - 7865 会把 `/panel/*` 与 `/cost*` 转发到 7866，所以 `7865/cost` 也能通——但那是转发，
     排查时 7865 通不代表 7866 活着。
2. **模型名**：用 `GET /v1/models` 返回的 id（带 `cn:` 前缀），不要手写消费池的小写名。
3. **macOS 支持进行中，不是"已支持"**：安装路径已实现、沙箱跑通，但没有真 Mac 验证过。
   当前卡点见 [`WORK-LEDGER.md`](WORK-LEDGER.md) 的「当前未验证 / 阻塞」。

## 文档维护规则

- 结论必须写**依据**（哪个 issue / 哪次实测 / 哪个上游行为），不写"一般来说"
- 改部署脚本或策略后，同步改对应文档，否则算未完成
- 新增文档后在本索引登记
