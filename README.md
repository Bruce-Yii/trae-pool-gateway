# trae-pool-gateway

**自用级 Trae CN 小号池网关。** 10 个号封顶、家宽小主机常开、Tailscale 内网接入、签到全关、命中风控整池停。

不是产品，不是服务，不对外分发。目标只有一个：**把手上已有的号变成几个人用的 OpenAI 兼容端点，同时把"全灭"这件事的成本压到可以接受。**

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

## 快速开始

前提：一台能 24h 开着的 Linux 小主机（Debian/Ubuntu），装了 Docker，家里宽带。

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
| 补号 | **不补**，从库存启用 | 补注册 = 继续扩大同一个暴露面；换号不增加暴露面 |
| 代理 | **不用** | 见 `docs/04-risk.md` 第三节 |

---

## 目录

```
├── config/config.json.template   # 策略化配置模板（install.sh 生成正式 config.json）
├── docker-compose.yml            # 上游镜像 + 只绑 127.0.0.1
├── docs/
│   ├── 01-architecture.md        # 选型理由与数据流
│   ├── 02-deploy.md              # 从裸机到可用
│   ├── 03-accounts.md            # 账号上架 / 轮换 / 库存纪律
│   ├── 04-risk.md                # 风险边界、止损线、为什么不反检测
│   └── 05-runbook.md             # 日常巡检与故障处理
├── scripts/
│   ├── install.sh                # 初始化 + 起服务
│   ├── expose-tailnet.sh         # tailscale serve，不开公网端口
│   ├── harden.sh                 # 防火墙（先放行 SSH，再启用）
│   ├── healthcheck.sh            # 健康 + 号池纪律检查
│   ├── pool-guard.sh             # 号池上限与策略不变量校验（CI 可跑）
│   └── backup.sh                 # auths/data/config 打包，保留 14 份
├── tests/smoke.sh                # 仓库自检：语法 + pool-guard 通过与失败路径
└── UPSTREAM.md                   # 上游版本钉扎与替换方案
```

`src/` `tests/` `work/` `outputs/` 由工作区模板生成，本方案不写代码，留空。

---

## 状态

- 2026-12-02：方案定稿、仓库初始化。**尚未在真机上跑过首轮验证**，`docs/02-deploy.md` 末尾有验收清单。
- 上游依赖：`ghcr.io/misakano7545/traework2api-panel`，钉扎方式见 `UPSTREAM.md`。
