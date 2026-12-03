# 02b 笔记本方案

适用：临时验证、手头只有一台笔记本、出差时需要算力。

> 通用步骤与 `02-deploy.md` 一致。本篇只写**笔记本特有的约束**——核心只有一个：**笔记本不是常开设备。**

## 一、先选姿态

| 姿态 | 用途 | 号池规模 | 是否常驻 |
|---|---|---|---|
| **A. 验证机（推荐）** | 把流程跑通、加 1~3 个号试水 | 1~3 | 否，用完关 |
| **B. 随身备用** | 外出时接上，回家切回主节点 | 1~5 | 否，按需 |
| **C. 常驻** | 代替小主机 | ≤10 | 是，但要改电源策略 |

**绝大多数人应该选 A。** 笔记本合盖就睡、换 Wi-Fi 就重连、电池怕满电久放——它是"移动工位"，不是服务器。

## 二、平台支持

上游只发 Linux/Windows 二进制，**没有 macOS 版**。所以：

| 你的笔记本 | 能不能跑 | 怎么跑 |
|---|---|---|
| Linux（Ubuntu/Debian） | ✅ 原生 | 直接 `./scripts/install.sh` |
| Windows | ✅ 通过 WSL2 | 在 WSL 里 clone + 跑（路径用 `/mnt/d/...`） |
| macOS | ✅ 原生（源码构建 + launchd） | 直接 `./scripts/install.sh`，见 [`02c-deploy-mac.md`](02c-deploy-mac.md)；但笔记本合盖就睡，当常驻节点要先改电源策略 |

> macOS 没有官方 darwin 二进制，装的是本机从钉死 tag 源码构建的版本（不走 release 哈希）。
> 真机未验证，交易边界见 `02c` 第一节与第九节。

## 三、姿态 A：验证机（推荐）

### Windows + WSL2

```powershell
# 1. 装 WSL（若没有）
wsl --install -d Ubuntu-24.04

# 2. 进 WSL，装依赖
wsl
sudo apt update && sudo apt install -y curl jq openssl tar coreutils

# 3. 跑安装（从 Windows 盘 clone，注意用 /mnt/d 路径）
cd /mnt/d/
git clone <仓库地址> trae-pool-gateway
cd trae-pool-gateway
chmod +x scripts/*.sh scripts/hooks/* tests/*.sh
./scripts/install.sh
```

WSL 里通常没有 systemd，`install.sh` 会自动降级成 nohup 并打印警告——**这正好符合"验证机"定位**：不需要开机自启，用完关掉。

用完：

```bash
kill "$(cat data/tw2api.pid)"    # 停服务
# 凭证留在 auths/，下次 ./scripts/install.sh 会复用
```

### Linux 笔记本

```bash
sudo apt update && sudo apt install -y curl jq openssl tar coreutils
git clone <仓库地址> trae-pool-gateway && cd trae-pool-gateway
chmod +x scripts/*.sh && ./scripts/install.sh
```

有 systemd 且用 sudo 跑时，会装成系统服务（开机自启）。

## 四、姿态 C：常驻（要改电源策略）

只有确实没有别的机器时才这么做。

### Linux

```bash
# 合盖不睡
sudo sed -i 's/^#\?HandleLidSwitch=.*/HandleLidSwitch=ignore/' /etc/systemd/logind.conf
sudo sed -i 's/^#\?HandleLidSwitchExternalPower=.*/HandleLidSwitchExternalPower=ignore/' /etc/systemd/logind.conf
sudo systemctl restart systemd-logind
```

### WSL2 常驻

WSL 跟宿主一起睡。宿主必须：

```powershell
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0
powercfg /change disk-timeout-ac 0
```

并设自动登录，否则重启后卡在登录界面，WSL 不会起来。

> WSL 常驻只适合"临时补位"，不适合当主力节点——宿主睡眠、系统更新都会让它断。

## 五、笔记本特有的风险

| 风险 | 说明 | 处理 |
|---|---|---|
| **网络漂移** | 家里/公司/手机热点轮换，出口 IP 一直变 | 固定在同一个网络；到处飘会让同池出口 IP 一天换三个城市，比机房 IP 更异常 |
| 合盖休眠 | 服务中断 | 按上节配置，或接受"用时才开" |
| 电池 | 长期插电 100% 会鼓包 | 开电池保护（限 80%），或定期放电 |
| 散热 | 合盖放包里 / 床上会降频 | 放硬平面，别堵风口 |
| 系统更新重启 | 半夜重启 = 服务没了 | 关自动更新，或设维护窗口 |
| 和人的使用抢资源 | 你在用电脑时它在跑 | 只验证时不常驻 |

## 六、如果一定要随身用

正确形态是**笔记本只当客户端**：

```
笔记本（工作用） ── Tailscale ──► 家里小主机（真正的常驻节点）
                                      └─ 号池
```

反过来（笔记本当节点、人到处跑）是风控上最差的形态之一，不要做。

## 七、验收

- [ ] `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7864/healthz` = 200
- [ ] `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7864/panel/` = 200
- [ ] 合盖再打开后，`./scripts/healthcheck.sh` 仍全绿
- [ ] 重启后进程还在（如果打算常驻）
- [ ] `auths/` 已备份，且知道备份在哪

## 八、一句话

笔记本的正确用法是**验证**，不是**常驻**。花 500 块买台 N100 放家里，比花一晚上跟电源管理搏斗便宜得多。
