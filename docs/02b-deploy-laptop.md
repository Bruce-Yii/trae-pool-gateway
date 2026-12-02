# 02b 笔记本方案

适用：临时验证、手头只有一台笔记本、出差/外出时需要算力。

> 通用步骤与 `02-deploy.md` 一致。本篇写**笔记本特有的约束**——核心只有一个：**笔记本不是常开设备。**

## 一、先选姿态，别混着用

| 姿态 | 用途 | 号池规模 | 是否常驻 |
|---|---|---|---|
| **A. 验证机（推荐）** | 把方案跑通、加 1~3 个号试水 | 1~3 | 否，用完关 |
| **B. 随身备用** | 外出时接上，回家了切回主节点 | 1~5 | 否，按需 |
| **C. 常驻** | 代替小主机 | ≤10 | 是，但要改电源策略 |

**绝大多数人应该选 A。** 笔记本合盖就睡、换 Wi-Fi 就重连、电池还怕满电久放——它是"移动工位"，不是"服务器"。把它当归宿设备用，你会花大量时间在和电源管理搏斗，而不是用算力。

## 二、姿态 A：验证机（推荐）

```bash
# 1. 装 Docker（三选一）
#    macOS   : brew install colima docker docker-compose
#    Windows : 装 Docker Desktop，或 WSL2 + Docker Engine
#    Linux   : curl -fsSL https://get.docker.com | sh

# 2. 起 Docker 运行时
#    macOS: colima start --cpu 2 --memory 2
#    Windows: 启动 Docker Desktop

# 3. 起网关
git clone <仓库> trae-pool-gateway && cd trae-pool-gateway
chmod +x scripts/*.sh tests/*.sh
./scripts/install.sh

# 4. 只在本机用，不组网（最简单）
#    客户端 Base URL: http://127.0.0.1:7864/v1
```

**不装 Tailscale 也能用**，本机回环访问就够验证。要给别人用再上组网。

用完：

```bash
docker compose stop     # 停服务，凭证留在 auths/
# 要彻底清：docker compose down（auths/ 还在宿主机，不会丢）
```

## 三、姿态 C：常驻（要改电源策略）

只有确实没有别的机器时才这么做。三个系统分别处理。

### macOS

```bash
# 永不休眠（接电源时）
sudo pmset -a sleep 0 disksleep 0 displaysleep 10
# 断电恢复后自动开机
sudo pmset -a autorestart 1
# 保持网络唤醒
sudo pmset -a womp 1
```

合盖会睡，两种绕过方式：
- 接外接显示器 + 电源，进入 clamshell 模式（部分机型需要外接键鼠）
- 或 `caffeinate -s -i` 常驻进程（但合盖仍可能睡，取决于机型）

另外：**关掉自动更新和自动重启**（系统设置 → 通用 → 软件更新），否则半夜重启，网关就没了。

Docker 用 Colima 更稳（不依赖 GUI 登录），见 `02-deploy.md` 的 macOS 说明。

### Windows

```powershell
# 接电源时永不休眠
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0
powercfg /change disk-timeout-ac 0
# 合盖不操作
powercfg /setacvalueindex SCHEME_CURRENT 4f971e89-eebd-4455-a8de-9e59040e7347 5ca83367-6e45-459f-a27b-476b1d01c936 0
powercfg /setactive SCHEME_CURRENT
```

Docker 有两种：
- **Docker Desktop**：装完好用，但 Windows 更新/重启后需要用户登录才会起来
- **WSL2 + Docker Engine**：在 `wsl.conf` 里开 `systemd=true`，用 `systemd` 起 docker，比 Desktop 更适合无人值守；但 WSL 在宿主睡眠后可能挂掉

不管哪种，**都要设置自动登录**，否则重启后卡在登录界面。

### Linux

```bash
# 合盖不睡
sudo sed -i 's/^#\?HandleLidSwitch=.*/HandleLidSwitch=ignore/' /etc/systemd/logind.conf
sudo sed -i 's/^#\?HandleLidSwitchExternalPower=.*/HandleLidSwitchExternalPower=ignore/' /etc/systemd/logind.conf
sudo systemctl restart systemd-logind
```

## 四、笔记本特有的风险

| 风险 | 说明 | 处理 |
|---|---|---|
| **网络漂移** | 家里 Wi-Fi / 公司 Wi-Fi / 手机热点轮换，出口 IP 一直变 | 尽量固定在一个网络；要随身就用 Tailscale 组网，但**同时换出口 IP 会加重风控** |
| 合盖休眠 | 服务中断，Tailscale 断连 | 按上节配置；或干脆接受"用时才开" |
| 电池 | 长期插电 100% 会鼓包 | 开电池保护（限 80%），或定期放电 |
| 散热 | 合盖放包里、床上，风扇口堵住会过热降频 | 放硬平面，别堵风口 |
| 系统更新重启 | 半夜重启 = 服务没了 | 关自动更新，或设维护窗口 |
| 和人的使用抢资源 | 你在用电脑时它在跑网关 | `docker compose` 的资源限制；或只验证时不常驻 |

## 五、如果一定要随身用

推荐组合：

```
笔记本（工作用） ── Tailscale ──► 家里小主机（真正的常驻节点）
                                      └─ 号池
```

也就是**主节点永远在家，笔记本只是客户端**。反过来（笔记本当节点、人到处跑）在风控上是最差的形态之一：同一个号池的出口 IP 一天换三个城市，比固定的机房 IP 可疑得多。

## 六、验收

- [ ] 客户端能访问 `http://127.0.0.1:7864/v1`（或 tailnet 地址）
- [ ] 合盖后重新打开，`./scripts/healthcheck.sh` 仍全绿
- [ ] 切换 Wi-Fi 后，tailnet 地址仍可访问（如果用了 Tailscale）
- [ ] 重启电脑后，`docker compose ps` 里服务自动起来了（如果打算常驻）
- [ ] `auths/` 已备份，且知道备份在哪

## 七、一句话

笔记本的正确用法是**验证**，不是**常驻**。花 500 块买台 N100 放在家里，比花一晚上跟电源管理搏斗便宜得多。
