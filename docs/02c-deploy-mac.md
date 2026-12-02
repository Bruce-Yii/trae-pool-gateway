# 02c Mac mini 方案（原生运行，不需要虚拟机）

适用：手上有闲置 Mac mini（M 系列或 Intel），想当常开小主机。

> **先说结论：不需要抹盘，不需要虚拟机，不需要装 Linux。** 上游是纯 Go 程序，macOS 原生二进制可以直接跑。2026-12-03 实测交叉编译 `darwin/arm64` 与 `darwin/amd64` 均成功。

## 一、为什么能原生跑

上游 release 只发了 `linux-amd64` / `linux-arm64` / `windows-amd64` 三个包，**没有 darwin**。这不代表不能跑：

| 检查项 | 结果 |
|---|---|
| 是否依赖 cgo | 否，纯 Go |
| 是否有平台特判文件（`_linux.go` / `_darwin.go`） | 无 |
| 是否调用 Linux 专属 syscall | 只有 `syscall.SIGTERM`（macOS 也有） |
| 交叉编译 darwin/arm64 | ✅ 8.8 MB Mach-O arm64 |
| 交叉编译 darwin/amd64 | ✅ 9.5 MB Mach-O x86_64 |

所以 `scripts/build-from-source.sh` 会在 Mac 上从源码构建，`scripts/install.sh` 自动识别 `darwin` 并改用 launchd 托管。

## 二、准备（10 分钟）

```bash
# 1. Homebrew（没有的话）
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

# 2. 依赖
brew install go jq git

# 3. 确认
go version        # 需要 1.21+；上游 go.mod 要求 1.26 时会自动下载工具链
jq --version
```

> Xcode Command Line Tools 会被 Homebrew 顺带装上（编译需要 `clang` 头文件，即使 CGO_ENABLED=0）。

## 三、安装

```bash
git clone <你的仓库> ~/trae-pool-gateway
cd ~/trae-pool-gateway
./scripts/install-hooks.sh
./scripts/install.sh
```

`install.sh` 在 macOS 上会：

1. 检测到 `darwin` → 调 `scripts/build-from-source.sh` 从源码编译（首次约 2~5 分钟，含下载依赖）
2. 用 `shasum -a 256` 记录二进制哈希到 `data/installed.json`（macOS 没有 `sha256sum`）
3. 生成 `config/config.json`（策略补丁照旧）
4. 装 launchd 服务到 `~/Library/LaunchAgents/com.trae.pool-gateway.plist` 并 `launchctl bootstrap`
5. 等 `/healthz` 就绪

## 四、launchd 与 systemd 的对应关系

| systemd（Linux） | launchd（macOS） |
|---|---|
| `systemctl start` | `launchctl kickstart -k gui/$(id -u)/com.trae.pool-gateway` |
| `systemctl stop` | `launchctl bootout gui/$(id -u)/com.trae.pool-gateway` |
| `systemctl status` | `launchctl print gui/$(id -u)/com.trae.pool-gateway` |
| `Restart=always` | `KeepAlive=true` |
| `systemctl enable` | `RunAtLoad=true` + plist 在 `LaunchAgents` |
| `journalctl -u` | `tail -f data/tw2api.log` |

## 五、Mac 特有设置（必做）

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

## 六、Apple Silicon vs Intel

| | Apple Silicon（M1/M2/M4） | Intel |
|---|---|---|
| 二进制 | `darwin/arm64`（8.8 MB） | `darwin/amd64`（9.5 MB） |
| 性能 | 更省电、更快 | 够用 |
| Rosetta | 不需要 | 不需要 |
| 建议 | **首选** | 也能跑，但更费电 |

两种都由 `install.sh` 自动判断，无需手动选。

## 七、和 Linux 小主机的取舍

| 维度 | Mac mini | N100 小主机 |
|---|---|---|
| 成本 | 已有则 0 | 600~900 元 |
| 功耗 | 5~20W（M 系列更低） | 6~15W |
| 稳定性 | 好（但要防睡眠/更新） | 好 |
| 运维熟悉度 | launchd 与 systemd 不同 | 和服务器一致 |
| 噪音 | 几乎无声 | 有风扇 |

**结论**：手上有闲置 Mac mini 就用它，比买新机器划算。但要接受"launchd 与 systemd 是两套东西"，以及必须关睡眠。

## 八、验收清单

- [ ] `launchctl print gui/$(id -u)/com.trae.pool-gateway` 显示 `state = running`
- [ ] `curl http://127.0.0.1:7864/healthz` 返回 `ok`
- [ ] `sudo pmset -g` 显示 `sleep 0`
- [ ] 关掉自动更新重启
- [ ] 合盖/断电场景已确认（Mac mini 无合盖问题，需测断电恢复）
- [ ] `./scripts/healthcheck.sh` 全绿
- [ ] 重启 Mac 后服务自动恢复（`launchctl` + `RunAtLoad`）

## 九、常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| `go: command not found` | 没装 Go | `brew install go` |
| 编译报 `go.mod requires go >= 1.26` | 本机 Go 太旧 | `brew upgrade go`（或让工具链自动下载） |
| `launchctl bootstrap` 失败 | 旧 plist 还在 | `launchctl bootout gui/$(id -u)/com.trae.pool-gateway` 后重跑 |
| 服务起来但连不上 | macOS 防火墙 | 系统设置 → 网络 → 防火墙 → 允许 `tw2api` |
| 睡醒后 502 | 服务在睡眠时被杀 | 确认 `pmset sleep 0` |
| `shasum: command not found` | 极简环境 | 装 `coreutils`：`brew install coreutils` |

## 十、缓存与企业号

Mac 上的行为和 Linux 完全一致：企业号必须走 `scripts/tenant-shim.py`（7865），客户端指向 `http://localhost:7865/v1`。

launchd 只托管网关本体（7864）。注入壳的托管有两种做法：

**A. 让 launchd 一起管**（推荐）

```bash
# 在 install 后手动加一个 plist，或在 plist 里用 shell 包装
cat > ~/Library/LaunchAgents/com.trae.tenant-shim.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.trae.tenant-shim</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>__DIR__/scripts/tenant-shim.py</string>
  </array>
  <key>WorkingDirectory</key><string>__DIR__</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>__DIR__/data/tenant-shim.log</string>
  <key>StandardErrorPath</key><string>__DIR__/data/tenant-shim.log</string>
</dict>
</plist>
PLIST

sed -i '' "s#__DIR__#$HOME/trae-pool-gateway#g" ~/Library/LaunchAgents/com.trae.tenant-shim.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.trae.tenant-shim.plist
```

**B. 用个人号，不需要壳**

个人号走消费端 `api5-normal.mchost.guru`，不强制 `session_id`，但**缓存为 0%**。企业号才有缓存。
