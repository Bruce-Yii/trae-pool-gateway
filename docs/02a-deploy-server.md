# 02a 服务器方案（云主机 / VPS）

适用：家里没地方放机器、经常停电、公司没有固定住所，但需要 7×24 在线。

> 通用步骤（装依赖、跑 `install.sh`、加号、客户端配置）与 `02-deploy.md` 完全一致，本篇只写**差异**和**服务器特有的风险**。

> **企业号（tob_online 租户）必读**：企业号要走 `console.enterprise.trae.cn` 才有 prompt 缓存，
> 需要在服务器上额外跑一个 `session_id` 注入壳（`scripts/tenant-shim.py`，监听 7865）。
> 完整步骤见本文第八节。个人号不需要这一步，但缓存恒为 0。

## 一、先认清：服务器不是"升级版小主机"

| 维度 | 家宽小主机 | 云服务器 |
|---|---|---|
| 出口 IP | 真住宅，独占 | 机房网段，**被重点标记的 IP 类型** |
| 关联性 | 低 | 固定 IP 是 10 个号的**共同祖先**（新引入的关联维度） |
| 成本 | 5~10 元/月 | 50~100 元/月 |
| 稳定性 | 家里断电就没了 | 更好 |
| 备案 | 不需要 | **不开 80/443 就不需要** |
| 网络 | 家宽 NAT | 安全组要自己配 |

**结论：服务器解决的是可用性，不是隐蔽性。** 不要因为"服务器更稳"就把号池扩到 20、30 个——稳定性越高，一次风控事件波及的面越大。

## 二、机器选择

| 项 | 建议 | 说明 |
|---|---|---|
| 规格 | 2C2G | 网关是 IO 密集，不跑模型；1C1G 也能跑但没余量 |
| 系统盘 | 40G 起 | 数据只有几 MB，镜像和日志占大头 |
| 带宽 | 3~5M | 流式 token 流量很小 |
| 地域 | 跟着账号区域走 | 国内号用国内机房；**国际号**（trae.ai）用境外或家宽更自然，国内机房访问 trae.ai 属跨境流量 |
| 系统 | Debian 12 / Ubuntu 22.04+ | 和 `scripts/*.sh` 的假设一致 |

> 如果只能用境外机器：功能和稳定性没问题，但**账号风控风险上升**，建议把池子压到 5 个以内。

## 三、部署差异

### 1. 安全组（云控制台）

**只开 SSH，其它全关。**

| 方向 | 端口 | 源 | 说明 |
|---|---|---|---|
| 入站 | 22 | 你的固定 IP（或运维跳板） | 不要 `0.0.0.0/0` |
| 入站 | 其它 | — | **全关**，包括 7864 |
| 出站 | 全部 | — | Tailscale、下载上游二进制、调上游都需要 |

Tailscale 走的是**出站** UDP 打洞，所以不需要在安全组开任何入站端口。

### 2. 系统防火墙

```bash
sudo ./scripts/harden.sh
```

`harden.sh` 在服务器上是完整可用的（`ufw` + `ss` 都有）。跑完后复核：

```bash
sudo ufw status verbose
ss -ltn | grep 7864     # 必须只有 127.0.0.1:7864
```

安全组和 ufw 是两层，都要配。

### 3. 组网

```bash
sudo ./scripts/expose-tailnet.sh
```

和家宽完全一样。**不要**用 `tailscale funnel`，也不要把 7864 映射到公网。

### 4. 备份要拉走

服务器上的备份只防"容器重建"，不防"云主机没了"。加一条异地同步：

```bash
# 在你自己电脑上，每天拉一次
rsync -avz --delete root@<服务器>:/opt/trae-pool-gateway/backups/ ~/trae-pool-backups/
```

或者用对象存储（`rclone sync backups remote:trae-pool`）。

## 四、服务器特有的坑

| 坑 | 原因 | 处理 |
|---|---|---|
| 云厂商快照 ≠ 备份 | 快照是整盘，恢复慢且可能带旧状态 | 单独做 `backups/` 的异地同步 |
| 云主机 IP 会变（弹性 IP 未绑） | 停机重开可能换 IP | 绑弹性 IP，或用 tailscale 域名访问（不依赖 IP） |
| 云盘 IOPS 低 | 小规格云盘 4K 随机写很差 | 日志走 journald（有轮转），别把日志写爆 |
| 被扫描 | 公网 IP 每天被扫 | 安全组全关 + ufw，7864 绝不暴露 |
| 时间不同步 | 影响 token 过期判断 | `timedatectl` 确认 NTP 正常 |
| 云监控/告警缺失 | 挂了不知道 | 加一条定时 curl `/healthz` 的告警（Uptime Kuma 或云监控） |

## 五、完整部署流程（企业号版）

以下是在一台干净的 Ubuntu 22.04/24.04 上从零到可用的完整命令序列。

### 1. 机器准备

```bash
sudo apt update && sudo apt install -y curl jq openssl tar git python3 ufw
```

`python3` 是给 `session_id` 注入壳用的（企业号必需）。

### 2. 拉代码并装

```bash
git clone <你的仓库> /opt/trae-pool-gateway
cd /opt/trae-pool-gateway
./scripts/install-hooks.sh
sudo ./scripts/install.sh
```

装完会打印面板地址和 API Key，先记下来。

### 3. 上传账号凭证（在本地做，不要在服务器上登录）

**批量登录必须在有 Chrome 的机器上做**，服务器不要装浏览器、不要存明文密码。

```bash
# 本地（Windows/Mac）登录，生成 auths/
node batch-login.js --csv accounts.csv --delay 20 --retry 2 --headless

# 同步到服务器
rsync -avz auths/ root@<服务器>:/opt/trae-pool-gateway/auths/
ssh root@<服务器> 'chmod 700 /opt/trae-pool-gateway/auths && systemctl restart trae-pool-gateway'
```

### 4. 确认企业网关基址（企业号必需）

```bash
jq '{agent_host: .upstream.agent_host, discovery: .upstream.host_discovery}' config/config.json
# 期望：{"agent_host":"https://console.enterprise.trae.cn","discovery":false}
```

`policy.jq` 已经写入这两项。如果面板保存过配置导致回退，跑 `./scripts/apply-policy.sh`。

### 5. session_id 注入壳（企业号必需，install.sh 已自动装）

`sudo ./scripts/install.sh` 在检测到 `python3` 时会自动安装并启动 `trae-tenant-shim.service`，不需要手动写 unit。

验证：

```bash
systemctl status trae-tenant-shim --no-pager | head -5
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7865/healthz   # 期望 200
```

**为什么需要它**：企业租户网关强制要求每个请求带 `session_id`，缺失直接返回 `200 + event:error 4001`，且缓存不生效。壳只做"补一个随机 UUID"，不解析业务协议。

**个人号不需要**它（消费端不强制 `session_id`），安装时加 `sudo ./scripts/install.sh --no-shim` 可跳过。

#### 手动兜底（install 时没有 python3、或想自定义端口）

```bash
sudo apt install -y python3
sudo tee /etc/systemd/system/trae-tenant-shim.service >/dev/null <<'UNIT'
[Unit]
Description=Trae enterprise gateway session_id shim
After=trae-pool-gateway.service
Requires=trae-pool-gateway.service

[Service]
Type=simple
User=__USER__
WorkingDirectory=__DIR__
Environment=TW2API_PORT=7864
Environment=TW2API_SHIM_PORT=7865
ExecStart=/usr/bin/env python3 __DIR__/scripts/tenant-shim.py
Restart=always
RestartSec=5
StandardOutput=append:__DIR__/data/tenant-shim.log
StandardError=append:__DIR__/data/tenant-shim.log

[Install]
WantedBy=multi-user.target
UNIT
sudo sed -i "s#__DIR__#/opt/trae-pool-gateway#g; s#__USER__#$USER#g" /etc/systemd/system/trae-tenant-shim.service
sudo systemctl daemon-reload && sudo systemctl enable --now trae-tenant-shim
```

### 6. 验证缓存真的生效

```bash
KEY="$(jq -r .api_key config/config.json)"
BODY='{"model":"DeepSeek-V4.1-Flash","max_tokens":8,"messages":[{"role":"user","content":"重复前缀测试文本重复前缀测试文本重复前缀测试文本"}]}'

for i in 1 2; do
  curl -s -X POST http://127.0.0.1:7865/v1/chat/completions \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d "$BODY" | jq -c '{prompt:.usage.prompt_tokens, cached:.usage.cached_tokens}'
done
```

期望：第二次 `cached` 接近 `prompt`（实测 28k prompt 时 99.9%）。

### 7. 组网与加固

```bash
sudo ./scripts/expose-tailnet.sh   # 走 tailnet，不开公网端口
sudo ./scripts/harden.sh           # ufw 只留 SSH + tailscale0
```

### 8. 开机自启

`install.sh` 已装 systemd 服务并 `enable`。注入壳用第 5 步的 unit（`enable --now`）。两者都会随机器启动。

### 9. 验收

```bash
./scripts/healthcheck.sh      # 服务 / 注入壳(7865) / 池子 / 策略 全绿
systemctl status trae-pool-gateway trae-tenant-shim
curl -s http://127.0.0.1:7864/healthz
```

## 六、公网端点：能开，但要配对

上游 README 的原话：

> `api_key`（或 `api_keys`）为空时 `/v1/*` 与 `/panel/api/*` 不鉴权，仅适合 `127.0.0.1` 或可信内网；**公网部署必须设密钥并前置 HTTPS 反代与访问限流**。

上游没有多 Key 机制（源码只有单个 `api_key`），所以**这个 Key 对 7864 面板同时是管理员钥匙**——拿到它就能看凭证、删号、改配置。

**这条结论的适用范围只有 7864 面板，不要推广成"所有本地端点都要鉴权"：**

| 端点 | 鉴权现状 | 拿到它能看到什么 |
|---|---|---|
| `7864/panel/api/*` | 受 `api_key` 保护 | 看凭证、删号、改配置 —— 这是真正的管理员面 |
| `7864/v1/*` | 受 `api_key` 保护 | 调模型 |
| `7865/v1/*` | 转发给 7864，同样受 `api_key` 保护 | 调模型 |
| `7866/panel/*` | **免登录**（`AUTOLOGIN_PATCH` 把 Key 写进 localStorage，这是补丁的一部分） | 打开面板即管理员视角：看凭证、改配置 |
| `7866/cost`、`7866/cost/api` | **无鉴权** | 10 个号的 uid/nick/逐号 token 与费用汇总 |

实测依据（`docs/AUDIT-2026-12-04.md` P0-2）：不带 `Authorization` 打 `7866/panel/` 返回 200，
页面里含完整 `api_key`。

7864 / 7865 / 7866 三个端口都只绑 `127.0.0.1`。**本项目的信任边界是"这台机器"，不是"每个端点"**：
能连上回环端口的进程本来就有同等权限，所以 7866 不额外加 Key 是有意为之，不是漏了
（依据：用户 2026-12-04 明确否决「给本地端口加鉴权」，见 `WORK-LEDGER.md` N-07）。

**一旦把这些端口经反代 / tailscale 暴露给他人，上面的"本机信任边界"就不成立了**——那时
7866 的免登录必须自己加一层访问控制，不能只靠 `api_key`。

三种做法：

| 方案 | 面板安全 | 说明 |
|---|---|---|
| **Tailscale（推荐）** | ✅ | 不开公网端口，面板和 API 一起安全；tailnet 成员默认可达 |
| 反代只放 `/v1` | ⚠️ | 必须 HTTPS + 限流；面板 404 |
| 裸开 7864 | ❌ | 等于把号池交出去 |

反代示例（Caddy）：

```caddy
trae.example.com {
    @api path /v1/* /healthz
    handle @api {
        reverse_proxy 127.0.0.1:7865    # 注意：企业号要指到注入壳
    }
    respond 404
}
```

**关键细节**：反代目标要写 **7865**（注入壳），不是 7864，否则企业号全 4001。另外必须开 `underscores_in_headers on`（Nginx）或确保不丢 `session_id` 类头。

如果确实要远程看面板，反代到 **7866**（有补丁的那个），别反代 7864——7864 是原版面板，
显示的是积分不是金额。但 7866 免登录，所以反代它时**必须**在反代层加认证。

## 七、成本

| 项 | 金额 |
|---|---|
| 轻量应用服务器 2C2G | 约 60~100 元/月（年付更便宜） |
| 弹性 IP | 通常含/几元 |
| 备份存储 | 几元 |
| **合计** | **约 70~110 元/月** |

对比家宽小主机 5~10 元/月：贵 10 倍，换来的是可用性。如果机器只是为了"几个人用"，这笔钱花得不值；如果是"不能断"的场景，可以接受。

## 八、验收（在通用清单之外加几条）

- [ ] 安全组入站只有 22，且源是固定 IP
- [ ] `sudo ufw status` 显示 active，且只有 OpenSSH 和 tailscale0
- [ ] `curl http://<公网IP>:7864/healthz` **不通**（超时或拒绝）
- [ ] `timedatectl` 显示 NTP synchronized: yes
- [ ] 异地备份任务已配置并跑过一次
- [ ] 有一条外部可达性告警

## 九、什么时候该换回家宽小主机

- 你算完账发现 70 元/月 × 12 已经超过一台 N100
- 你发现号损频率和 IP 类型强相关（机房 IP 更容易被标记）
- 你不需要 7×24，只是"晚上和周末用"

这三种情况占多数，所以默认推荐仍然是家宽小主机。
