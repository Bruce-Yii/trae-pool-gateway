# Windows 原生版（根治 WSL 端口转发问题）

> **状态：✅ 已部署（2026-12-06 10:27）。**
> 线上跑的是 `app/tw2api.exe`（Windows 原生，PID 12016），WSL 版已停。
> 回滚命令：`.\scripts\win\rollback.ps1`

## 部署记录（2026-12-06 10:27）

```
切换耗时     13 秒（10:27:38 → 10:27:51）
WSL 版       已停（网关 + 快照 + 看门狗 + 7865 中继全部下线）
Windows 版   PID 12016，监听 127.0.0.1:7864
号池数据     完整（40 个号 / 959 个用量桶，与切换前一致）
验收         4/4 模型调用 200（871~2253ms）
看门狗       运行中（PID 5960）
开机自启     VBS 已改成指向 Windows 版
WSL 残留     无网关进程
```

### 部署时踩的两个坑

**1. `start-all.sh --stop` 这个参数不存在**

`stop_all()` 函数早就存在，但 `case` 里只有 `--status` / `--restart`，
`switch.ps1` 照着文档调 `--stop` 直接 exit 2，切换在「停 WSL 版」这步失败。
已补上 `--stop` 分支。**服务没受影响**（失败发生在停之前）。

**2. Windows 版日志文件名和 WSL 版不一致**

首次部署写成 `data\tw2api-win.out.log`，而 `reconcile.py` / `credits-status.sh` /
面板日志视图都读 `data\tw2api.log` —— 新日志和 7MB 历史日志分裂，按旧名字读的脚本
从此看不到新请求。已改成直接复用 `tw2api.log`（追加），并把轮转逻辑（>50MB，留 5 份）
从 `start-all.sh` 搬到 `start.ps1`。

## 一、为什么要这个

### 症状

7865 反复挂、Windows 侧连不上、每次要重启 WSL。2026-12-05 一天断了四次。

### 逐层溯源

```
【症状】7865 反复挂 / Windows 侧超时
   ↑
【第 4 层】wslrelay 端口转发卡死
           WSL 自带组件，转发绑定启动时进程，重启后不刷新，
           无配置入口，只能 wsl --shutdown。Windows netstat 能看到 CLOSE_WAIT 堆积。
   ↑
【第 3 层】网关和客户端跨了 WSL 边界
           客户端在 Windows，网关在 WSL，中间必须走 WSL 的端口转发
   ↑
【第 2 层】网关是 Linux ELF
           file 确认：ELF 64-bit LSB executable
   ↑
【第 1 层】上游只发布 linux-amd64 / linux-arm64（upstream.lock 的 release 只有这两个）
   ↑
【根因】我们从来没编译过 Windows 版本 —— 而源码是纯 Go（无 cgo、无 linux 特定 syscall），
        根本不需要跑在 WSL 里
```

**之前所有修复（关 7865、改 watchdog、重启 WSL）都是给第 4 层打补丁，症状必然复发。**

## 二、验证结果（2026-12-06 02:26）

在 **7867 测试端口**、独立数据目录、全新账号上实测，完全不碰线上 7864：

| 验证项 | 结果 |
|---|---|
| 交叉编译 | ✅ `PE32+ executable (console) x86-64`，10.5 MB |
| 启动 | ✅ `listening on 127.0.0.1:7867` |
| 加载账号 | ✅ `loaded 2 account(s)` |
| **真实调用 TRAE** | ✅ **3/3 成功**（4233ms / 5904ms / 4123ms） |
| 台账记录 | ✅ `用量台账 ...` |
| R45 额度逻辑 | ✅ 正常触发（4220 判定、台账比对） |

## 三、产物与脚本

```
app/tw2api.exe           ← Windows 二进制（build-patched.sh --windows 产出）
scripts/win/
  start.ps1              ← 启动（-TestMode 用 7867 + 独立目录）
  stop.ps1               ← 停止（按 exe 绝对路径匹配，不按进程名杀）
  watchdog.ps1           ← 看门狗（只检查自己的 healthz，不像 WSL 版那样顺带查 7865）
  switch.ps1             ← 从 WSL 切到 Windows（含验收 + 失败自动回滚）
  rollback.ps1           ← 回滚到 WSL
```

### 构建

```bash
bash scripts/build-patched.sh --windows
```

**只编译，不替换、不 pkill、不重启**（和 linux 构建的区别）。产物直接是 `app/tw2api.exe`。

### 数据共享

`config/config.json` 里全是相对路径（`./auths`、`./data/state.json`），
所以两个版本只要**工作目录相同**就共用同一份账号和台账。

**但它们不能同时跑** —— 会抢同一份 `state.json`，账号状态会错乱。

## 四、切换步骤

### 第 1 步：测试模式验证（不动线上）

```powershell
.\scripts\win\start.ps1 -TestMode
# → 7867 端口，work\takeover\wintest\ 独立目录
# 验证完停掉：
.\scripts\win\stop.ps1 -TestMode
```

### 第 2 步：预演（只检查，不动任何东西）

```powershell
.\scripts\win\switch.ps1 -DryRun
```

### 第 3 步：正式切换

```powershell
.\scripts\win\switch.ps1
```

它会：
1. 前置检查（PE 魔数、端口、WSL 版状态）
2. 备份 `state.json` / `config.json` / 当前 linux 二进制
3. 停 WSL 版（网关 + 快照 + 看门狗 + 7865 中继）
4. 起 Windows 版
5. **验收：healthz + 两个模型的真实调用**（从 Windows 侧，AGENTS.md 第 13 条）
6. 验收失败 → **自动回滚**

### 第 4 步：注册看门狗（可选但建议）

```powershell
# 先 cd 到项目根，用当前路径注册（不要硬编码绝对路径，换目录就失效）
$wd = Join-Path (Get-Location) "scripts\win\watchdog.ps1"
schtasks /Create /TN "tw2api-watchdog" /SC ONSTART /RL HIGHEST `
  /TR "powershell -WindowStyle Hidden -File `"$wd`"" /F
```

> **注意**：`watchdog.ps1 -Install` 会做同样的事（推荐用它，省得手抄）。

```powershell
.\scripts\win\watchdog.ps1 -Install
```

## 四之二、补号（2026-12-11 新增）

网关启动时**一次性加载 `auths/`**，没有热加载接口。补号后必须重启。

```powershell
# 从 550 号表倒序补（自动跳过已入池的）
.\scripts\win\refill.ps1 -Count 20

# 只看会补哪些，不实际登录
.\scripts\win\refill.ps1 -Count 5 -DryRun

# 重启加载新号
.\scripts\win\stop.ps1; .\scripts\win\start.ps1
```

**脚本行为**：
- 读 `D:\12412\Documents\TRAE 账号领取表 - Sheet1.csv`（可用 `-Sheet` 改）
- 从表里**倒序**取未入池的号（尾部优先）
- 登录 → 校验隐私模式必须为 true → 写 `auths/trae-<uid>.json`
- 每个号约 15-20 秒

**加号后池子上限**：`scripts/pool-guard.sh` 默认硬上限 100。要更多号先改
`docs/04-risk.md` 的论证，再改 `TRAE_POOL_MAX`。

## 五、回滚

```powershell
.\scripts\win\rollback.ps1
```

停 Windows 版 → 起 WSL 版 → 验收。

**默认不恢复 `state.json`**：切换后 Windows 版可能已经产生更新的状态（额度消耗、冷却），
盲目恢复旧快照会丢数据。备份路径会在输出里告诉你，需要时加 `-RestoreState`。

## 六、踩过的坑（别再踩）

### 1. PowerShell 5.1 的 `Set-Content -Encoding UTF8` 会写 BOM

Go 的 `encoding/json` 直接报：

```
invalid character '\ufeff' looking for beginning of value
```

网关起不来。**必须用 `[System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))`。**
`start.ps1` 里的 `Write-JsonNoBom` 就是干这个的。

### 2. `Start-Process -RedirectStandardOutput` 会让调用方等到子进程退出

实测：`powershell -File start.ps1` 的调用方 stdout 是管道时，
`Start-Process -RedirectStandardOutput` 起的进程继承了那条管道，调用方等不到 EOF，
「就绪」打出来了但脚本看起来卡死（实测卡了 300 秒）。

**改用 `cmd /c start /b ... >> log 2>&1`**（重定向由 cmd 做，子进程不碰调用方的句柄），
并且调用方（`switch.ps1` / `rollback.ps1`）也要把输出重定向到文件。

### 3. 别用 `pkill -x tw2api` 这类按进程名杀

2026-12-04 真实事故：按名字杀把生产实例杀了，而沙箱自己没 data/ 起不来，生产直接 502。
`stop.ps1` 按 **exe 绝对路径**匹配。

### 4. 测试账号要挑额度充足的

第一次验证用 11125/11126（额度已耗尽），被上游 1005 拒，看起来像「Windows 版不能用」。
实际是账号问题。`start.ps1 -TestMode` 会自动挑 credits 最高的那个号。

## 七、迁移后还要做什么（未做）

- [ ] `docs/02-deploy.md` / `02c-deploy-mac.md` / `07-local-operation.md` 里 WSL 相关说明要重写
- [ ] `install.sh` / `start-all.sh` 要么改造成 Windows 版，要么标记为「仅 WSL 部署用」
- [ ] 备份：Windows 任务计划（原来是 WSL 里的 cron/计划任务）
- [ ] `scripts/snapshot-usage.sh` 可以删（网关自带台账）
- [ ] `scripts/port-alias.py` 可以删（不再需要 7865）
- [ ] AGENTS.md 第 13 条（验收标准）改成「只看 7864，且从 Windows 侧打真实请求」

**这些都不影响「现在能不能切」** —— 切换本身只依赖 `app/tw2api.exe` 和 `scripts/win/` 那四个脚本。
