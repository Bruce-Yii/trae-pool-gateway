# 02c Mac mini 方案（原生运行，不需要虚拟机）

适用：手上有闲置 Mac mini（M 系列或 Intel），想当常开小主机。

> **结论**：`./scripts/install.sh` 在 macOS 上走「源码构建 + launchd」这条独立路径。
> 2026-12-04 用沙箱（假 `uname`/`go`/`launchctl`，独立端口 7899）把整条安装流程跑通：`rc=0`、`/healthz` 200、
> 复用守卫 10 条全绿。**真 Mac 上没跑过**——本仓库的开发机是 Windows + WSL，没有 Mac。
> 真机待验项见第六节，别把"沙箱通过"当成"你已经装好了"。

## 一、平台事实（决定了为什么是源码构建）

上游 release 只发 `linux-amd64` / `linux-arm64` / `windows-amd64`，**没有 darwin 包**。这不代表不能跑：

| 检查项 | 结果 |
|---|---|
| 是否依赖 cgo | 否，纯 Go |
| 是否有平台特判文件（`_linux.go` / `_darwin.go`） | 无 |
| 是否调用 Linux 专属 syscall | 只有 `syscall.SIGTERM`（macOS 也有） |
| 交叉编译 darwin/arm64 | 通过（2026-12-03，8.8 MB Mach-O arm64） |
| 交叉编译 darwin/amd64 | 通过（2026-12-03，9.5 MB Mach-O x86_64） |

所以 macOS 上没有"官方二进制"可校验：`install.sh` 检测到 `darwin` 就调 `scripts/build-from-source.sh`
从钉死的 tag 克隆源码编译，并记录实际 commit 到 `data/installed.json`；服务用 launchd 托管。

**这条路径的可信链和 Linux 不同**，安装前先理解：

| | Linux | macOS |
|---|---|---|
| 二进制来源 | 上游 release tar 包 | 本机源码构建（tag 来自 `.env`） |
| 哈希对账 | `upstream.lock` 的 `release[linux-*]` | 锁里 `sourceBuild` 声明 + `data/installed.json` 自洽 |
| 守卫第 9 条 | 比 release 哈希 | 校验构建源版本、sourceBuild 声明、磁盘二进制与构建记录一致 |
| 计费补丁（`PTErr`/`CTErr`） | 由 `build-patched.sh` 打上 | **没有打**，见第五节 |

## 二、准备（10 分钟）

```bash
# 1. Homebrew（没有的话）
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

# 2. 依赖
brew install go jq git

# 3. 确认
go version        # 需要 1.21+；上游 go.mod 要求更高的 Go 时会让工具链自动下载
jq --version
```

> Xcode Command Line Tools 会被 Homebrew 顺带装上（编译需要 `clang` 头文件，即使 `CGO_ENABLED=0`）。
> 注入壳（7865）在 macOS 上由 `/usr/bin/python3` 运行，同样依赖 CLT。

## 三、安装

```bash
git clone <你的仓库> ~/trae-pool-gateway
cd ~/trae-pool-gateway
chmod +x scripts/*.sh scripts/hooks/* tests/*.sh
./scripts/install-hooks.sh          # 装 pre-push 钩子（强烈建议）
./scripts/install.sh                # macOS 不需要 sudo：launchd 是用户级 LaunchAgent
```

`install.sh` 在 macOS 上依次做：

| # | 步骤 | 产物 / 失败时的报错 |
|---|---|---|
| 1 | 依赖检查（`curl jq openssl tar`，哈希工具 `sha256sum` 或 `shasum`） | 缺哪个装哪个 |
| 2 | 调 `scripts/build-from-source.sh`：克隆 tag → `go build` → 落 `app/tw2api` | `clone 失败` / `编译失败` |
| 3 | 从上游源码树带出 `app/config.example.json` | `上游源码里没有 config.example.json` |
| 4 | 写 `data/installed.json`（`source=git`、commit、二进制 sha256） | — |
| 5 | `jq -f config/policy.jq` 生成 `config/config.json`（先写临时文件再原子替换） | `策略补丁失败` |
| 6 | 两道硬闸：`reuse-guard.sh` + `pool-guard.sh` | `复用纪律校验不通过，拒绝启动` |
| 7 | 装 `~/Library/LaunchAgents/com.trae.pool-gateway.plist` 并 `launchctl bootstrap` | `launchctl bootstrap 失败` |
| 8 | 装注入壳 plist（`--no-shim` 可跳过，个人号不需要） | 没有 `python3` 时只 warn 并跳过，不会装一个空转的 KeepAlive 服务 |
| 9 | 等 `http://127.0.0.1:7864/healthz` | 30 秒超时打印 `data/tw2api.log` |

装完会在终端打印面板地址、网关地址、客户端入口（7865）和 API Key。

> **不要用 `sudo` 跑**：launchd 是用户级服务（`gui/$UID` 域只对登录用户存在），`install.sh` 检测到 darwin + root 会直接拒绝并说明原因。

## 四、launchd 与 systemd 的对应关系

| systemd（Linux） | launchd（macOS） |
|---|---|
| `systemctl start` | `launchctl kickstart -k gui/$(id -u)/com.trae.pool-gateway` |
| `systemctl stop` | `launchctl bootout gui/$(id -u)/com.trae.pool-gateway` |
| `systemctl status` | `launchctl print gui/$(id -u)/com.trae.pool-gateway` |
| `Restart=always` | `KeepAlive=true` |
| `systemctl enable` | `RunAtLoad=true` + plist 在 `LaunchAgents` |
| `journalctl -u` | `tail -f data/tw2api.log` |

plist 由 `deploy/com.trae.pool-gateway.plist.example` 生成（`__DIR__` 由 `install.sh` 替换成安装目录）。
**XML 注释里不能出现连续两个减号**——写 plist 时踩过一次，`launchctl` 会拒绝解析整个文件。

> **7866 面板代理没有 launchd 单元**：`install.sh` 只装 7864（网关）+ 7865（注入壳）两个 plist。
> macOS 上 `start-all.sh` 会主动拒绝运行（它依赖 `setsid`/`ss`，且会和 `KeepAlive` 抢同一个端口），
> 所以 macOS 能看到的是上游原版面板（`7864/panel/`），没有"积分→元"改写和 `/cost` 看板。
> 需要的话得自己补一个 `com.trae.panel-proxy.plist`（`python3 scripts/panel-proxy.py`，仅回环）。

## 五、Know-how：这套路径踩过的三个卡点

都是 2026-12-04 在沙箱里复现并修掉的。写在这里是为了别改回去。

| # | 症状 | 根因 | 现在的行为 |
|---|---|---|---|
| A | `jq: error: Could not open file app/config.example.json`，留下 **0 字节** `config/config.json`，`install_rc=1` | `build-from-source.sh` 只搬了二进制，没搬上游的配置模板（`app/` 整体 gitignored，源码构建没有 tar 包可解） | `build-from-source.sh` 从源码树搬 `config.example.json`，缺了直接 die；`install.sh` 先预检模板，写配置走临时文件原子替换，并且拒绝把 0 字节/非法 JSON 当成"配置已存在"保留 |
| B | `reuse-guard` 第 9 条永远 ✗ → `install.sh:123` 硬闸拒绝启动 | 第 9 条不认平台：macOS 算出 darwin 二进制哈希，却拿 `upstream.lock` 的 `release["linux-amd64"]` 去比 | 按 `uname -s` 分支：darwin 校验「锁声明 `sourceBuild` 且 `baseTag==tag`、构建版本==锁 tag、磁盘二进制==`data/installed.json` 哈希」；Linux 判据不变；哈希统一走 `file_sha`（macOS 只有 `shasum`），第 10 条自校验在 macOS 上也不再整条跳过 |
| C | `launchctl bootstrap` 解析失败（`not well-formed (invalid token): line 7`） | plist 模板注释里写了 `enable --now`，XML 规范禁止注释内出现 `--` | 注释改成不含量减号的写法；`deploy/*.plist` 改动后可用 `python3 -c 'import plistlib; plistlib.load(open(...))'` 自检 |

自检命令（改完 plist / 装完都值得跑一遍）：

```bash
python3 -c 'import plistlib; print(plistlib.load(open("deploy/com.trae.pool-gateway.plist.example","rb"))["Label"])'
```

## 六、验收清单

### 装完当场验

- [ ] `launchctl print gui/$(id -u)/com.trae.pool-gateway` 显示 `state = running`
- [ ] `curl -s http://127.0.0.1:7864/healthz` 返回 `ok`
- [ ] `jq -r .api_key config/config.json` 有值（不是空、不是 0 字节文件）
- [ ] `bash scripts/reuse-guard.sh` → `复用纪律通过`，`rc=0`
- [ ] `bash scripts/pool-guard.sh` → `策略通过`
- [ ] `./scripts/healthcheck.sh` → 服务段显示 `launchd running`
- [ ] `sudo pmset -g` 显示 `sleep 0`
- [ ] 系统设置里关掉自动更新重启
- [ ] 重启 Mac 后服务自动恢复（`RunAtLoad` + `KeepAlive`）

### 沙箱已验证（2026-12-04）

> 复现材料在 `work/fix-macos/`（`work/` 是 gitignored，未进仓库）：假 `uname`/`go`/`launchctl` +
> "残缺 PATH"，在任意 Linux/WSL 上就能重跑，不需要 Mac 和 Go 工具链。

- [x] 修前复现卡点 A（`jq: error` + 0 字节 config）、卡点 B（硬闸拒绝）、卡点 C（plist 解析失败）
- [x] 修后 `bash scripts/install.sh`（模拟 macOS）`rc=0`，`/healthz` 200，config 合法
- [x] **受限 PATH** 下再跑一遍：PATH 里没有 `sha256sum`/`ss`/`systemctl`/`setsid`，`stat` 只有 BSD 语法，`uname` 报 Darwin → 同样 `rc=0`
- [x] 装机后脚本在受限 PATH 下全过：`healthcheck.sh`（launchd + lsof）、`pool-guard.sh`（BSD stat）、`reuse-guard.sh`（第 9/10 条）、`upstream-sync.sh --check`
- [x] 反向测试 6/6：换二进制、`baseTag≠tag`、`version` 不符、`source≠git` 全部被第 9 条拦住
- [x] Linux 场景矩阵 `bash tests/scenarios.sh`：在"应用了 fix-ops 的 `installed.json` 修法"的临时副本上 **9/9 通过**；
      仓库 HEAD 现状是 4/9，红的 5 条来自守卫第 9 条与 `installed.json` 哈希口径的回归（不是 macOS 改动，见 REPORT 8.2/8.3）

### 真机未验证（第一次上 Mac 必须重点看）

- [ ] **真实 `go build` 能出 darwin 二进制**。沙箱用的是假 Go（本机没有 Go 工具链），只验证了脚本流程与判据；交叉编译证据来自 2026-12-03 的独立实验
- [ ] launchd 真实行为：`KeepAlive` 拉起、崩溃重启、注销登录后是否继续跑
- [ ] `launchctl bootstrap` 在 SSH/无桌面会话里的行为（`gui/$UID` 域不存在，会报 `Bootstrap failed: 5`）
- [ ] Gatekeeper 对自编译二进制的拦截（见第七节）
- [ ] `python3`（Xcode CLT）与 `/usr/bin/python3` 的实际情况
- [ ] `pmset` 与睡眠恢复
- [ ] 首次编译耗时（要下 Go 工具链 + 依赖，2~10 分钟，按网络情况）

## 七、Mac 特有设置（必做）

### 1. 关掉睡眠，否则服务会断

```bash
sudo pmset -a sleep 0 disksleep 0 displaysleep 10
sudo pmset -a autorestart 1        # 断电恢复后自动开机
```

`displaysleep 10` 保留（省电，不影响服务）；`sleep 0` 是关键。

### 2. 关掉自动更新重启

系统设置 → 通用 → 软件更新 → 自动更新 → 关掉「安装 macOS 更新」。

否则半夜重启，服务会断到你早上发现。

### 3. 首次运行放行

macOS Gatekeeper 可能拦自编译二进制。它由 `launchd` 启动，一般不会被拦；若 `data/tw2api.log` 报「cannot be opened」，执行：

```bash
xattr -dr com.apple.quarantine ~/trae-pool-gateway/app/tw2api
```

### 4. 电池机型（MacBook 而非 mini）

合盖会睡眠。要么接电源 + 外接显示器，要么 `sudo pmset -b sleep 0` 并接受发热。Mac mini 无此问题。

## 八、Apple Silicon vs Intel

| | Apple Silicon（M1/M2/M4） | Intel |
|---|---|---|
| 二进制 | `darwin/arm64`（8.8 MB） | `darwin/amd64`（9.5 MB） |
| 性能 | 更省电、更快 | 够用 |
| Rosetta | 不需要 | 不需要 |
| 建议 | **首选** | 也能跑，但更费电 |

架构由 `uname -m` 自动判断，无需手动选。

## 九、已知差异与限制（macOS 特有）

| 项 | 情况 |
|---|---|
| 计费补丁 | macOS 源码构建**没有** `build-patched.sh` 的 `PTErr`/`CTErr` 补丁（那个脚本是 Linux 路径，且会重启服务）。影响：账本金额仍按"失败请求也计入"的口径，偏高（实测 +24.6%），**不影响模型调用**。要一致就得把补丁步骤抽成两边共用，目前没做 |
| 7866 面板代理 | 没有 launchd 单元（见第四节说明）：只有原版面板，没有积分→元改写和 `/cost` 看板 |
| `start-all.sh` | macOS 上直接退出并指路 `launchctl`；它依赖 `setsid`/`ss`，也会和 `KeepAlive` 抢 7864 |
| 备份调度 | `backup.sh` 本身能用（`--exclude` 已在 BSD tar 兼容位置），但 macOS 上没有 cron：需要自己写 `launchd` 定时任务或 `crontab -e` |
| `healthcheck.sh` | 已认 launchd（`launchctl print ... state = running`）；监听地址检查 `ss` 缺失时退回 `lsof`，两者都没有才跳过；备份时间用 `stat -f %m` 兜底 |
| `pool-guard.sh` 权限显示 | 已加 BSD `stat -f '%Lp'` 分支（GNU `stat -c` 在 macOS 上直接报错） |
| 注入壳托管 | `install.sh` 会装 `com.trae.tenant-shim.plist`；`--no-shim` 可跳过（个人号不需要） |
| 升级锁文件 | `upstream-sync.sh` 的 `sha()` 已支持 `shasum`，macOS 上改完 policy/守卫也能按 `AGENTS.md` 第 10 条重建锁 |

## 十、和 Linux 小主机的取舍

| 维度 | Mac mini | N100 小主机 |
|---|---|---|
| 成本 | 已有则 0 | 600~900 元 |
| 功耗 | 5~20W（M 系列更低） | 6~15W |
| 稳定性 | 好（但要防睡眠/更新） | 好 |
| 运维熟悉度 | launchd 与 systemd 不同 | 和服务器一致 |
| 噪音 | 几乎无声 | 有风扇 |

**结论**：手上有闲置 Mac mini 就用它，比买新机器划算。但要接受"launchd 与 systemd 是两套东西"、必须关睡眠、以及上面第五节那条"macOS 走源码构建"的可信链差异。

## 十一、常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| `go: command not found` | 没装 Go | `brew install go` |
| `编译失败` + `go.mod requires go >= ...` | 本机 Go 太旧 | `brew upgrade go`（或让工具链自动下载） |
| `缺少 app/config.example.json` | 源码构建没带出模板（上游改了模板位置） | 跑 `./scripts/upstream-sync.sh` 核对模板路径，别手工造一份 |
| reuse-guard 第 9 条 ✗ | 装完又被替换了二进制 / 锁里没 `sourceBuild` | 看它打印的三个哈希，重跑 `./scripts/install.sh` |
| `launchctl bootstrap 失败` | 旧 plist 还在，或 plist 不是合法 XML | `launchctl bootout gui/$(id -u)/com.trae.pool-gateway` 后重跑；`python3 -c 'import plistlib; plistlib.load(open(...))'` 检查 |
| 服务起来但连不上 | macOS 防火墙 | 系统设置 → 网络 → 防火墙 → 允许 `tw2api` |
| 睡醒后 502 | 服务在睡眠时被杀 | 确认 `pmset sleep 0` |

## 十二、缓存与企业号

Mac 上的行为和 Linux 完全一致：企业号必须走 `scripts/tenant-shim.py`（7865），客户端指向 `http://localhost:7864/v1`。

个人号走消费端 `api5-normal.mchost.guru`，不强制 `session_id`，但**缓存为 0%**。企业号才有缓存。
