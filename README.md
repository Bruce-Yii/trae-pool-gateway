# trae-pool-gateway

**自用级 Trae 小号池网关（CN / 国际双区，按账号实际区域选）。** 10 个号封顶、家宽小主机常开、Tailscale 内网接入、签到全关、命中风控整池停。

目标只有一个：**把手上已有的号变成几个人用的 OpenAI 兼容端点，同时把"全灭"这件事的成本压到可以接受。**

## 文档导航

| 要做什么 | 看这里 |
|---|---|
| **Windows 部署（当前生产形态）** | [`docs/14-windows-native.md`](docs/14-windows-native.md) —— 不依赖 WSL，`scripts\win\start.ps1` |
| 第一次部署（Linux 路线） | [`docs/02-deploy.md`](docs/02-deploy.md) → 按机器选：[云服务器](docs/02a-deploy-server.md) / [笔记本](docs/02b-deploy-laptop.md) / [Mac mini](docs/02c-deploy-mac.md) |
| 客户端接上来 | [`docs/10-clients.md`](docs/10-clients.md)（Cherry / Cline / Claude Code / Codex / DSH / curl） |
| 报错排查 | [`docs/11-troubleshooting.md`](docs/11-troubleshooting.md)（按状态码与现象索引） |
| 日常运维 | [`docs/05-runbook.md`](docs/05-runbook.md)、[`docs/07-local-operation.md`](docs/07-local-operation.md) |
| 企业号 / 缓存 | [`docs/06-enterprise-accounts.md`](docs/06-enterprise-accounts.md) |
| 风险边界 | [`docs/04-risk.md`](docs/04-risk.md) |
| **全部文档索引** | [`docs/README.md`](docs/README.md) |


---

## 这套东西解决什么

| 需求 | 方案 |
|---|---|
| 几个人共用算力，谁也不想电脑常年开着 | 家里一台 N100 小主机 24h 常开，功耗 6~15W |
| 不暴露公网、不备案、不要域名 | Tailscale 组网，服务只监听 `127.0.0.1` |
| 网关要能管多账号、自动续期、看得见用量 | 上游用 `traework2api-panel`（Go 单二进制，断流/计费字段处理最稳） |
| 号池不能被风控一锅端 | 10 号硬上限 + 库存轮换 + 签到关闭 + 熔断 |
| 出事了知道停、知道回滚 | `scripts/` 里四个只读/低风险的运维脚本 + 一份 runbook |

## 这套东西不解决什么

- **不解决账号随时可能死。** 这批号来自同一域名批量注册，关联已经既定，本方案只能控制单次损失，不能让它们活得更久。
- **不做反检测。** 不上代理池、不伪造设备指纹、不做请求指纹清洗。理由见 `docs/04-risk.md`。
- **不对外提供 API。** 一旦开始给外部发 Key，性质就从"自用工具"变成"建立在违约之上的服务"，本仓库的所有策略都不再适用。

---

## 架构

```
        Tailnet (100.x.x.x / *.ts.net)
                 │  HTTPS，仅成员可达
                 ▼
        ┌─────────────────────┐
        │  tailscale serve    │  家宽小主机（N100 / NAS / 旧笔记本）
        │  :443 → 127.0.0.1   │  出口 IP = 真住宅 IP，无公网暴露
        ├─────────────────────┤
        │  traework2api-panel │  :7864，只绑 127.0.0.1
        │  ├─ 面板（管理）     │  改配置 / 看号池 / 上架账号
        │  └─ /v1（API）       │  Bearer api_key
        ├─────────────────────┤
        │  auths/  号池凭证    │  10 个上限
        │  data/   运行状态    │
        └─────────────────────┘
                 │
                 ▼  api.trae.cn / trae-api-cn...
             Trae CN 上游
```

**为什么是家宽小主机而不是云服务器**：出口 IP 就是你家宽带，天然住宅、独占、干净；动态 IP 在同城同运营商内漂移是正常住宅特征，不需要处理。云服务器 + 住宅代理的组合成本更高、风险更大、还多两层故障点。详见 `docs/01-architecture.md`。

---

## 把上游当 SDK（本仓库的设计原则）

协议逆向、账号调度、续期、协议转换都由上游 `traework2api-panel` 提供，**本仓库一行协议代码都没有**。这条线不是省事，是刻意的：

| 上游提供（当 SDK 用，不重写） | 本仓库提供（上游没有的） |
|---|---|
| Trae 协议、OAuth、ExchangeToken | 部署形态（家宽/服务器/笔记本） |
| 号池调度、冷却、会话粘性 | 策略（10 号上限、签到关、熔断阈值） |
| OpenAI / Anthropic 协议转换 | 网络与安全（Tailscale、只绑回环、防火墙） |
| 面板、用量 | 运维（备份、自检、runbook） |
| `config.example.json` | `config/policy.jq` 覆盖层 |

具体纪律三条：

1. **不复制 schema**。配置 = `上游 config.example.json` + `config/policy.jq` 补丁，由 `install.sh` 现场生成。上游加字段会自动带过来；上游删/改字段，补丁会**报错**而不是悄悄写进一个死配置。
2. **不引入第二套部署**。只用上游 release 二进制 + systemd；`scripts/upstream-sync.sh` 会核对版本与二进制哈希。
3. **升级先跑契约检查**。`upstream-sync.sh` → 改 `.env` 的 tag → `install.sh`。字段不在了会直接失败。

上游版本钉在 `.env` 的 `TW2API_TAG`，不用 `latest`。

### 强制执行，不靠自觉

`scripts/reuse-guard.sh` **十条规则**，每条对应一种具体偷懒方式：

| # | 规则 | 拦什么 |
|---|---|---|
| 1 | 无配置副本 | 抄上游 schema |
| 2 | 无协议端点 | 自己实现 Trae 调用 |
| 3 | 只允许 systemd 部署 | 引入第二套编排、面板挂公网 |
| 4 | 不解析上游日志/用量 | 重写上游面板的可观测能力 |
| 5 | 版本钉扎 | 用 `latest` 假钉扎 |
| 6 | 凭证不入库 | `auths/` `data/` 进 git |
| 7 | **只允许胶水语言** | 出现 `.py/.go/.ts/.rs` = 开始自研 |
| 8 | **外呼白名单** | 脚本偷偷连别的服务 |
| 9 | **部署后钉 digest** | tag 可被上游重指，内容不可控 |
| 10 | **守卫/策略自校验** | 静默放宽规则 |

第 10 条靠 `upstream.lock`：把「守卫文件哈希 + 策略文件哈希 + 字段清单 + 版本」绑死。改守卫或策略必须显式重建锁，在 diff 里留下痕迹：

```bash
./scripts/upstream-sync.sh --write   # 重建锁（改完守卫/策略/版本）
./scripts/upstream-sync.sh --check   # 离线校验（CI 跑）
```

**执行点三处，全部是阻断式**：

| 位置 | 触发 | 拦得住 |
|---|---|---|
| `install.sh` | 启动容器前 | 是，`die` |
| pre-push 钩子 | `git push` | 是，拒绝推送 |
| GitHub Actions | push / PR | 是，红叉（但私有仓库无分支保护，见下） |


私有仓库的分支保护需要 GitHub Pro（免费版会 403），所以"推送前必须过检查"用本地钩子兜住：

```bash
./scripts/install-hooks.sh          # 克隆后跑一次
git push --no-verify                # 紧急时跳过（不建议）
```

---

## 三种部署形态

同一套脚本，三种机位，差别只在"机器放哪、网络怎么走"：

| 形态 | 文档 | 常开 | 出口 IP | 成本 | 适合 |
|---|---|---|---|---|---|
| **家宽小主机**（默认） | [`docs/02-deploy.md`](docs/02-deploy.md) | 是 | 真住宅 | 5~10 元/月 | 大多数情况 |
| **云服务器** | [`docs/02a-deploy-server.md`](docs/02a-deploy-server.md) | 是 | 机房网段 | 70~110 元/月 | 家里没条件、不能断 |
| **笔记本** | [`docs/02b-deploy-laptop.md`](docs/02b-deploy-laptop.md) | 否 | 随网络漂移 | 0 | 验证、外出 |
| **Mac mini** | [`docs/02c-deploy-mac.md`](docs/02c-deploy-mac.md) | 是 | 真住宅 | 已有则 0 | 手上有闲置 Mac（**macOS 支持进行中**，见下） |

通用步骤（装依赖 → `install.sh` → 组网 → 加号 → 客户端 → 验收）三份文档一致，差异都写在各自文件里。

> **成熟度**：家宽小主机与笔记本（WSL）两条路已真机实测跑通。云服务器与 Mac 两条路
> **代码已实现、真机未验证**。macOS 尤其明确：**支持进行中，不是"已支持"**——开发机是
> Windows + WSL，没有 Mac，只在沙箱里把安装流程跑通。当前卡点与待验清单见
> [`docs/WORK-LEDGER.md`](docs/WORK-LEDGER.md) 的「当前未验证 / 阻塞」和
> [`docs/02c-deploy-mac.md`](docs/02c-deploy-mac.md) 第六节。

> 原则：**常开的机器固定在家里，随身设备只当客户端。** 笔记本当节点、人到处跑，是风控上最差的形态。

---

## 快速开始

### Windows（当前生产形态，不依赖 WSL）

前提：Windows 10 1809+ / Windows 11，一台能 24h 开着的机器。

```powershell
# 1. 编译（需要 Go 1.22+；产物 app\tw2api.exe）
bash scripts/build.sh --windows

# 2. 起服务（自动生成 api_key、建目录、等 /healthz）
.\scripts\win\start.ps1

# 3. 注册看门狗（30s 探活，3 次失败自动重启）
.\scripts\win\watchdog.ps1 -Install

# 4. 加号（从 550 号表倒序补，自动跳过已入池的）
.\scripts\win\refill.ps1 -Count 20

# 5. 重启加载新号
.\scripts\win\stop.ps1; .\scripts\win\start.ps1
```

**注意**：`app\tw2api.exe` 是**启动时一次性加载 `auths/`** 的，加号后必须重启。
没有热加载接口。

验收（必须在 Windows 侧做，WSL 里 200 不算）：

```powershell
(Invoke-WebRequest "http://127.0.0.1:7864/healthz" -TimeoutSec 8 -UseBasicParsing).StatusCode
```

面板：<http://127.0.0.1:7864/panel/>

完整步骤、数据共享、回滚见 [`docs/14-windows-native.md`](docs/14-windows-native.md)。

### Linux（云服务器 / 笔记本 / Mac mini）

前提：一台能 24h 开着的 Linux 小主机（Debian/Ubuntu），家里宽带。**不需要 Docker。**

```bash
# 1. 起服务（自动生成 api_key、建目录、拉镜像、等 /healthz）
sudo ./scripts/install.sh

# 2. 组网 + 暴露到 tailnet（不开任何公网端口）
sudo ./scripts/expose-tailnet.sh

# 3. 按 docs/03-accounts.md 一个一个把号加进去（不要批量）

# 4. 自检
./scripts/healthcheck.sh
```

客户端填：

```
Base URL: https://<主机名>.ts.net/v1
API Key :  install.sh 打印出来的那个（或 config/config.json 的 api_key）
```

完整的部署步骤、防火墙、备份、故障处理见 `docs/02-deploy.md` 和 `docs/05-runbook.md`。

---

## 关键策略（都是被 issue 打出来的，不是拍脑袋）

| 策略 | 值 | 依据 |
|---|---|---|
| 号池上限 | 10（硬上限 12） | 上游 issue #206：5 个号的池子就能被一次 429 拖进 4~7 小时冷却 |
| 签到 | **关闭** | 签到是设备维度，多号同机必然顶掉；`BLOCKED — 设备指纹未建立服务端信任`（#190）几乎都出在签到链路 |
| 命中 429/403 | 整池停，不换号重试 | trae2api-hub PR #11 把"自动换号"改成"命中即停"，避免一次请求冷却整池 |
| 单号并发 | ≤ 2 | 降低行为密度，避免像服务器 |
| 会话粘性 | 1h | 对齐 CLIProxyAPI / sub2api 的默认值（两家都是 1h），保证同一会话固定同号 |
| 补号 | **不补**，从库存启用 | 补注册 = 继续扩大同一个暴露面；换号不增加暴露面 |
| 代理 | **不用** | 见 `docs/04-risk.md` 第三节 |

---

## 目录

```
├── config/policy.jq              # 策略补丁：在上游 config.example.json 之上加规则
├── deploy/trae-pool-gateway.service  # systemd 单元（非 root、ProtectSystem=strict）
├── docs/
│   ├── README.md                 # 文档索引（按读者分组）
│   ├── 01-architecture.md        # 选型理由与数据流
│   ├── 02-deploy.md              # 从裸机到可用（二进制 + systemd）
│   ├── 02a-deploy-server.md      # 云服务器：安全组、异地备份、企业号完整流程
│   ├── 02b-deploy-laptop.md      # 笔记本 / WSL：休眠与网络漂移
│   ├── 02c-deploy-mac.md         # Mac mini：源码构建 + launchd，不需要虚拟机
│   ├── 03-accounts.md            # 账号上架 / 轮换 / 库存纪律
│   ├── 04-risk.md                # 风险边界、止损线、白名单放宽论证
│   ├── 05-runbook.md             # 日常巡检、故障分级 P1~P5、恢复与升级
│   ├── 06-enterprise-accounts.md # 企业版：凭证、批量登录、企业网关与缓存
│   ├── 07-local-operation.md     # 本机运行：端点、启停、自检、端口变量
│   ├── 08-thinking-effort.md     # 思考强度：客户端可调、反代不可调的原因
│   ├── 10-clients.md             # 客户端接入（OpenAI/Anthropic/Codex/Cherry/DSH）
│   ├── 11-troubleshooting.md     # 排障手册（按报错码与现象索引）
│   └── decisions/README.md       # 决策记录索引
├── scripts/
│   ├── install.sh                # 初始化 + 起服务
│   ├── expose-tailnet.sh         # tailscale serve，不开公网端口
│   ├── harden.sh                 # 防火墙（先放行 SSH，再启用）
│   ├── healthcheck.sh            # 健康 + 号池纪律检查
│   ├── pool-guard.sh             # 号池上限与策略不变量校验（CI 可跑）
│   ├── upstream-sync.sh          # 上游契约检查 + upstream.lock 重建/校验
│   ├── reuse-guard.sh            # 复用守卫：十条硬规则，违反即失败
│   ├── apply-policy.sh           # 面板改写配置后回滚策略
│   ├── tenant-shim.py            # 企业网关 session_id 注入壳（7865）
│   ├── panel-proxy.py            # 面板代理：免登录注入 + /cost 看板（7866）
│   ├── cost_report.py            # **计费唯一实现**：官方单价表 + 官方公式（含 5 折）
│   ├── build-patched.sh          # 源码级补丁构建（改 app.js/panel.go/usage.go 后重编）
│   ├── install-hooks.sh          # 装 pre-push 钩子（克隆后第一件事）
│   ├── start-all.sh              # 本机一键启动（网关 + 壳 + 面板 + 用量快照）
│   ├── snapshot-usage.sh         # 每 10 分钟把用量落盘
│   ├── build-from-source.sh      # macOS 从源码构建（上游无 darwin 包）
│   └── backup.sh                 # auths/data/config 打包，保留 14 份
├── tests/
│   ├── smoke.sh                  # 仓库自检：语法 + pool-guard 通过与失败路径
│   └── scenarios.sh              # 场景矩阵 18 条（端口/systemd 双隔离，不碰生产）
├── deploy/
│   ├── trae-pool-gateway.service      # systemd 单元（Linux）
│   └── com.trae.pool-gateway.plist.example  # launchd 单元（macOS）
└── UPSTREAM.md                   # 上游版本钉扎与替换方案
```

### 计费与台账文档（后加的，不在上面树里）

| 文件 | 是什么 |
|---|---|
| `docs/12-billing.md` | 计费口径的**唯一权威说明**：官方公式、5 折实现、对账方法、窗口定义 |
| `docs/WORK-LEDGER.md` | 协作台账：当前共识 / 决定 D-01~D-11 / 用户原话 / 错题闭环 |
| `docs/PROJECT.md` | 项目定位：在做什么、卡在哪、要做成什么样 |
| `docs/PROBLEMS.md` | 审计发现的项目缺陷 |
| `docs/AUDIT-2026-12-04.md` | 59 条审计缺陷汇总 |
| `docs/REFLECTIONS.md` | agent 错误模式（20 条，归六类） |
| `docs/TODO.md` | 待办优先级 |

`src/` `tests/` `work/` `outputs/` 由工作区模板生成，本方案不写代码，留空。

---

## 状态

- 2026-12-02：方案定稿、仓库初始化。
- 2026-12-03：**WSL 真机跑通**——10 个企业号、缓存命中 99.9%、场景矩阵 9/9、smoke 全绿。
  服务器 / Mac 的安装路径已实现但未在对应真机验证，步骤见 [`docs/02a-deploy-server.md`](docs/02a-deploy-server.md)、[`docs/02c-deploy-mac.md`](docs/02c-deploy-mac.md)。
- 上游依赖：`misakano7545/traework2api-panel` 的 Release 二进制（v2026.11.25.1753，sha256 钉在 `upstream.lock`），详见 `UPSTREAM.md`。
