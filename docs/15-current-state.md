# 当前部署状态（本地实况）

> 这份文件记录**本机此刻的真实状态**，每次重大变更后更新。
> 与 `docs/` 里的设计文档不同：那些写「应该怎样」，这里写「实际怎样」。

**更新：2026-12-06 11:50**

---

## 一、运行形态

```
网关        app/tw2api.exe（Windows 原生，2026-12-06 10:27 从 WSL 版切过来）
监听        127.0.0.1:7864（7865 中继已彻底移除）
面板        http://127.0.0.1:7864/panel/
日志        data/tw2api.log（与 WSL 版同名同文件，历史连续）
看门狗      scripts/win/watchdog.ps1（30s 一次 healthz，连续 3 次失败重启）
开机自启    Startup\trae-pool-gateway.vbs → start.ps1 + watchdog.ps1
```

**为什么是 Windows 原生版**：`docs/14-windows-native.md` 有逐层溯源。
根因是网关原本只能跑 WSL，客户端在 Windows，跨边界依赖 wslrelay 端口转发，
而它在进程重启后会把转发卡死（一天断四次）。源码是纯 Go，交叉编译即可。

## 二、号池

```
文件数      80（auths/*.json）
编号范围    11125 ~ 11174（前 50 表 50 个）
            12053 ~ 12082（550 表序号 521-550 共 30 个）
上限        80（pool-guard.sh / healthcheck.sh 已同步）
```

**账号来源**：

| 表 | 已入池 | 说明 |
|---|---|---|
| `TRAE 账号前50-已领取.csv` | 50（序号 1-50） | **已全部入池**（11125-11174） |
| `TRAE 账号领取表 - Sheet1.csv` | 30（序号 521-550） | 12053-12082，分三批导入 |
| 550 表库存 | 520 | 未入池 |

**550 表导入批次**（从表尾往前推，每批 10 个）：

| 批次 | 序号 | 昵称 | 日期 |
|---|---|---|---|
| 第 1 批 | 541-550 | 12073-12082 | 2026-12-07 |
| 第 2 批 | 531-540 | 12063-12072 | 2026-12-08 |
| 第 3 批 | 521-530 | 12053-12062 | 2026-12-10 |

**已摘除**：11285-11294（10 个）—— 那是 2026-12-05 从 550 表导的第十批（序号 91-100），
用户要求摘掉。备份在 `work/takeover/removed/11285-11294/`（不进仓库）。

> **可用号数 / 剩余额度不在这里写** —— 它们每分钟都在变（额度消耗、额度用完自动禁用），
> 写死必然过期，记错还不如不记。要看实时值：
>
> ```powershell
> # 号池概况 + 剩余额度
> $k = (Get-Content config\config.json -Raw | ConvertFrom-Json).api_key
> (Invoke-WebRequest "http://127.0.0.1:7864/panel/api/overview" -Headers @{Authorization="Bearer $k"}).Content
> ```
>
> 或者直接开面板 `http://127.0.0.1:7864/panel/`，或者 `bash scripts/credits-status.sh` 看积分。

## 三、已知的运行期事实

### 额度消耗

`minimax-m4` 是花钱大户（2026-12-06 实测）：

```
请求 6195 次
输入 2,529,201,980 token（25 亿）
缓存命中 99.0%
花费 ¥468.53（折后）
```

逐项验算与官方公式吻合（未命中输入 ¥131.46 + 缓存 ¥750.87 + 输出 ¥59.53，
折前 ¥941.86 → 折后 ¥470.93），**不是计费错误**。

根因是 DSH 每次请求带约 40 万 token 上下文。要省钱只能换模型
（DeepSeek-V4.1-Flash 单价 2/8/0.04，是 M4 的 40%/40%/13%）或减少上下文。

### 响应耗时的真相（2026-12-08 实测）

用户观察到「一轮 45 秒」，另一个会话的分析归因为「网关回落 default_model 导致
400 + 重试 5 次」。**实测证明那个归因是错的**：

| 模型 | 实测耗时 |
|---|---|
| `cn:DeepSeek-V4.1-Flash-1017-max` | 2.7 ~ 3.8 秒（稳定） |
| `cn:minimax-m4-max` | 2.9 秒 ~ **93 秒**（抖动极大） |

**慢的是 `minimax-m4-max` 本身**（处理 40 万 token 长上下文慢），不是网关失败重试。
DSH 的请求在日志里全是 200，没有一次 400。

**误判来源**：日志里确实有 `cn:glm-5.2` 的 400，但那些请求的 UA 是
`PowerShell/7.6.6`（DSH 的 UA 是 `deepseek-harness/...`），是 PowerShell 脚本打的。

### `default_model` 的坑（2026-12-08 已修）

`DefaultModel` **只在请求缺 `model` 字段时**才用（`cmd/server/config.go:37` 注释：
「请求缺 model 时用它」）。DSH 每次都传 model，所以它不影响 DSH 的耗时。

但原值 `glm-5.2` **不在网关模型表里**（只有 5.3 / 5.4），所以任何不传 model 的客户端
都会 400 `unknown model "glm-5.2"`。

已改成 `cn:DeepSeek-V4.1-Flash-1017-max`（用户指定的 V4.1，不引入新模型）：

    改前：不传 model → HTTP 400
    改后：不传 model → HTTP 200  2686ms  ✓

⚠ **`config/config.json` 是 gitignored 的**（含 api_key），所以这个修复不在 git 里。
换机器/重装时要记得改：把 `default_model` 设成一个**模型表里真实存在**的 id。

### 自动禁用在生效

```
R44（台账金额 >= 额度×0.98）
R45（上游 4220 **且** 台账金额到线）—— R45c 修正：4220 单独出现不一定是号废了，
     可能是这个模型的配额用完（实测 11130/11148 被正确保留）
```

### 不再存在的东西
| 项 | 状态 |
|---|---|
| 7865 兼容中继 | 已删除（`scripts/port-alias.py` 从仓库移除，备份在 `work/takeover/removed/`） |
| WSL 网关 | 已停（保留可回滚：`scripts/win/rollback.ps1`） |
| `scripts/snapshot-usage.sh` | 仍在仓库里但不再跑（网关自带台账） |
| 旧开机自启 VBS（调 autostart.sh） | 已替换成指向 Windows 版 |

## 四、待办（不影响功能）

### 下次重编时一起做

`docs/TODO.md` 顶部「下次重编时一起做」两条：
1. 删 `renderExpiry` 死代码（约 60 行）
2. 修 7 个红着的测试（6 个要修，1 个标注「不要修」）

### 额度

可用 24 个号剩 ¥609，按 ¥35/小时约 17 小时。前 50 表还剩 10 个可导。

## 五、运维入口

```powershell
# 状态
.\scripts\win\start.ps1        # 幂等，已在跑就不重复起
.\scripts\win\stop.ps1
Get-Content data\tw2api.log -Tail 20

# 回滚到 WSL 版
.\scripts\win\rollback.ps1

# 查额度 / 积分
bash scripts/credits-status.sh        # WSL 里跑，读同一份数据
bash scripts/reconcile.py             # 对账（需要官方账单）
```

**不要手改 `data/state.json`** —— 2026-12-06 我手写脚本清理幽灵账号，
把 40 个删成了 30 个（算错）。正确做法是触发余额刷新
（`POST /panel/api/balance`）让网关自己重写。
