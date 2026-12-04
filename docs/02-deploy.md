# 02 部署

目标：一台裸机 → 几个人能用的 HTTPS 端点。全程约 15 分钟。

## 先选场景

| 场景 | 详细文档 | 机器 | 常开 | 出口 IP | 成本 | 适合 |
|---|---|---|---|---|---|---|
| **家宽小主机**（默认推荐） | 本篇 | N100 / NAS / 旧电脑 | 是 | 真住宅 | 5~10 元/月 | 大多数情况 |
| **云服务器** | [`02a-deploy-server.md`](02a-deploy-server.md) | 轻量云 2C2G | 是 | 机房网段 | 70~110 元/月 | 家里没条件、不能断 |
| **笔记本** | [`02b-deploy-laptop.md`](02b-deploy-laptop.md) | 现有笔记本 / WSL | 否（临时） | 随网络漂移 | 0 | 验证、外出 |
| **Mac mini** | [`02c-deploy-mac.md`](02c-deploy-mac.md) | M 系列 / Intel | 是 | 真住宅 | 已有则 0 | 手上闲置 Mac（**支持进行中，未真机验证**） |

**四者的通用步骤相同**，差异只在"机器怎么准备"和"网络怎么走"（macOS 额外走源码构建 + launchd）。

> 成熟度不同：家宽小主机 / 笔记本两条路已在本机实测跑通；云服务器与 Mac 两条路**代码已实现、
> 真机未验证**。第一次上线优先选前两条。

## 部署形态（已实测）

不再用容器。原因很直接：上游的 GHCR 包**匿名拉不到**（`manifest unknown`，三个 tag 都试过），
而 GitHub Release 提供了带 `checksums.txt` 的 Linux 二进制。所以部署 = 官方二进制 + systemd。

```
/opt/trae-pool-gateway/
├── app/tw2api            # 上游 release 二进制（sha256 校验过）
├── config/config.json    # 上游 example + policy 补丁
├── auths/                # 号池凭证
├── data/                 # 运行态 + 日志
└── backups/
```

安装脚本做的事：按架构下载 release → 用 `upstream.lock` 里的哈希校验 → 解包 → 生成配置 →
过两道硬闸（复用纪律 + 策略）→ 装 systemd → 等 `/healthz`。

**macOS 走另一条路**：上游只发 linux/windows 包，没有 darwin。但它是纯 Go（无 cgo、无平台特判），
`install.sh` 检测到 `darwin` 会自动调 `scripts/build-from-source.sh` 从源码构建，并用 launchd 托管。
这条路径**不走 release 哈希**：二进制由本机从钉死的 tag 编出来，可信度靠"锁声明 sourceBuild + 构建记录
与磁盘二进制自洽"（`reuse-guard` 第 9 条的 darwin 分支）。

> ⚠ **macOS 支持进行中，不是"已支持"。** 开发机是 Windows + WSL，**没有真 Mac 跑过**。
> 2026-12-04 用沙箱（假 `uname`/`go`/`launchctl`）把安装流程跑到 `rc=0`，但那不等于真机可用。
> 真机待验清单在 [`02c-deploy-mac.md`](02c-deploy-mac.md) 第六节，当前状态与已知卡点见
> `docs/WORK-LEDGER.md` 的「当前未验证 / 阻塞」。
> 手上有 Linux 机器就用 Linux 那条路，别为了试 macOS 路径把生产搭上去。
>
> 详见 [`02c-deploy-mac.md`](02c-deploy-mac.md)。

## 0. 前提

- 一台能 24h 开着的 Linux（Debian 12 / Ubuntu 22.04+），amd64 或 arm64
- 家里宽带（动态 IP 可以，Tailscale 不需要公网 IP）
- `curl jq openssl tar sha256sum`（脚本会检查）
- systemd（没有的话会降级成 nohup，仅用于验证）
- 一个 Tailscale 账号（免费版够用）

**不需要 Docker。**

## 1. 基础环境

```bash
sudo apt update && sudo apt install -y curl jq openssl tar coreutils ufw

# Tailscale
curl -fsSL https://tailscale.com/install.sh | sudo sh
sudo tailscale up
```

## 2. 取仓库并安装

```bash
git clone <仓库地址> trae-pool-gateway
cd trae-pool-gateway
chmod +x scripts/*.sh scripts/hooks/* tests/*.sh
./scripts/install-hooks.sh          # 装 pre-push 钩子（强烈建议）

sudo ./scripts/install.sh
```

必须带 `sudo`：要写 `/etc/systemd/system/`。没有 sudo 权限时会降级成 nohup 并明确警告。

## 3. 组网暴露

```bash
sudo ./scripts/expose-tailnet.sh
```

输出 `https://<主机名>.ts.net/`，只在 tailnet 内可达。脚本会先检查 7864 有没有绑到公网。

> 不要执行 `tailscale funnel`——那会暴露到公网。

## 4. 防火墙

```bash
sudo ./scripts/harden.sh
```

顺序是「放行 SSH → 放行 tailscale0 → 默认拒绝入站 → 启用」，不会把自己锁在外面。

## 5. 加账号

**一个一个来，间隔几分钟。** 面板地址是 **`/panel/`**（根路径是 404，已实测）：

```
http://127.0.0.1:7864/panel/
```

面板 → 添加账号 → **先选区域**：`国内版`（www.trae.cn，手机号登录）/ `国际版`（www.trae.ai，邮箱密码登录）。
选错区域登录页会跳到错误的域名，换票也会失败。

- 有图形界面：本机官方客户端登录同一账号 → 面板「扫描本地凭证」
- 无 GUI（服务器/WSL）：面板生成登录链接 → 自己电脑浏览器登录 → 复制地址栏
  `http://127.0.0.1:18080/authorize?auth_code=...` → 粘贴回面板（回调端口由上游写死为 18080）

> Trae 授权页只认 IDE 自己的 `127.0.0.1` 回调，不要把回调改成 tailnet 域名。


> **企业号（tob_online 租户）必须用 7865**：企业租户网关强制要求每请求带 `session_id`，
> 网关本体不发这个字段，需要 `scripts/tenant-shim.py` 注入（监听 7865 → 转发 7864）。
> 直连 7864 会收到上游 `200 + event:error 4001`，且 **prompt 缓存为 0%**。
>
> ```bash
> # 起注入壳（Linux）
> sudo systemctl enable --now trae-tenant-shim    # 或 nohup python3 scripts/tenant-shim.py &
> curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7865/healthz
> ```
>
> 客户端 Base URL 填 `http://127.0.0.1:7864/v1`（或 tailnet 域名对应 7865）。
> 个人号走 7864 即可，但缓存恒为 0。

## 6. 客户端配置

```
Base URL : https://<主机名>.ts.net/v1
API Key  : install.sh 打印的那个（或 config/config.json 的 api_key）
Model    : 先填 glm-5.2，再接模型列表
```

## 7. 验收清单

- [ ] `sudo systemctl status trae-pool-gateway` 是 active
- [ ] `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7864/healthz` = 200
- [ ] `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7864/panel/` = 200
- [ ] 不带 Key 调 `/v1/chat/completions` = 401
- [ ] `ss -ltn | awk 'NR>1{print $4}' | grep 7864` 只有 `127.0.0.1:7864`
- [ ] `./scripts/healthcheck.sh` 全绿（池子空时是警告，不是错误）
- [ ] `./scripts/reuse-guard.sh` 全绿
- [ ] 从另一台装了 tailscale 的机器能打开 panel；没装的打不开
- [ ] `crontab -e` 加了每日备份

## 8. 实测记录（2026-12-02，WSL Ubuntu 24.04）

```
install_exit       = 0
/healthz           = 200
/panel/            = 200
/v1 无 Key         = 401
/v1 有 Key 空模型  = 400（参数校验）
监听               = 127.0.0.1:7864（仅回环）
healthcheck_exit   = 0
reuse-guard        = PASS
```

## 9. 常见失败

| 现象 | 原因 | 处理 |
|---|---|---|
| `哈希不匹配` | 上游重发了 release | 核对后跑 `scripts/upstream-sync.sh --write` |
| `权限不足 /etc/systemd/system` | 没用 sudo | `sudo ./scripts/install.sh` |
| `/healthz` 30 秒不通 | 端口被占 / 配置错 | `journalctl -u trae-pool-gateway -n 50` |
| 面板能开但保存配置失败 | `config/` 不可写 | `sudo chown -R $USER:$USER config` |
| 重启后账号没了 | `auths/` 被删 | 从 `backups/` 恢复 |
| 面板打不开但 healthz 正常 | 访问了 `/` 而不是 `/panel/` | 用 `/panel/` |
