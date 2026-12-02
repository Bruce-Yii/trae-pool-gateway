# 02 部署

目标：一台裸机 → 几个人能用的 HTTPS 端点。全程约 30 分钟。

## 先选场景

| 场景 | 详细文档 | 机器 | 常开 | 出口 IP | 成本 | 适合 |
|---|---|---|---|---|---|---|
| **家宽小主机**（默认推荐） | 本篇 | N100 / NAS / 旧电脑 | 是 | 真住宅 | 5~10 元/月 | 大多数情况 |
| **云服务器** | [`02a-deploy-server.md`](02a-deploy-server.md) | 轻量云 2C2G | 是 | 机房网段 | 70~110 元/月 | 家里没条件、不能断 |
| **笔记本** | [`02b-deploy-laptop.md`](02b-deploy-laptop.md) | 现有笔记本 | 否（临时） | 随网络漂移 | 0 | 验证、外出 |

**三者的通用步骤完全相同**（本篇第 1~7 节：装依赖 → `install.sh` → 组网 → 加号 → 客户端 → 验收）。差异只在"机器怎么准备"和"网络怎么走"，见各自文档。

> 一句话原则：**常开的机器要固定在家里，随身设备只当客户端。** 让笔记本当节点、人到处跑，是风控上最差的形态。

---

## 0. 前提

- 一台能 24h 开着的 Linux（Debian 12 / Ubuntu 22.04+），x86 或 arm 都行
- 家里宽带（动态 IP 完全可以，Tailscale 不需要公网 IP）
- Docker + Docker Compose v2
- 一个 Tailscale 账号（免费版最多 3 用户 / 100 设备，够用）

## 1. 基础环境

```bash
# Docker
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"   # 重新登录生效

# Tailscale
curl -fsSL https://tailscale.com/install.sh | sudo sh
sudo tailscale up

# 工具
sudo apt install -y jq curl openssl ufw
```

验证：`docker compose version`、`tailscale status`、`jq --version` 都有输出。

## 2. 取仓库并初始化

```bash
git clone <这个仓库的地址> trae-pool-gateway
cd trae-pool-gateway
chmod +x scripts/*.sh

./scripts/install.sh
```

`install.sh` 会：生成 `config/config.json`（随机 48 位 `api_key`）→ 建 `auths/ data/ backups/` 并设 700 → 跑策略校验 → 拉镜像 → 起容器 → 等 `/healthz` → 打印 Key 和下一步。

> 如果报 `config/config.json 已存在`，说明之前跑过；要重来加 `--force`（会让旧 Key 失效，客户端要重配）。

## 3. 组网暴露

```bash
sudo ./scripts/expose-tailnet.sh
```

输出 `https://<主机名>.ts.net/`，这是**只在 tailnet 内可达**的地址。脚本会先检查 7864 有没有绑到公网，绑了会直接拒绝执行。

> 千万别跑 `tailscale funnel` —— 那是把服务推到公网，和本项目的前提冲突。

## 4. 防火墙

```bash
sudo ./scripts/harden.sh
```

顺序是「放行 SSH → 放行 tailscale0 → 默认拒绝入站 → 启用」，不会把自己锁在外面。

云服务器如果有安全组，同步把入站规则收成只留 SSH。

## 5. 加第一个号

**不要批量。** 一个一个来，中间隔开几分钟。

方式 A（推荐，最稳）：**客户端扫描**
1. 在这台主机上装官方 Trae CN 客户端（或用已有的 Windows 机器，见方式 B）
2. 用其中一个号登录客户端
3. 面板 → 添加账号 → 扫描本地凭证

方式 B（没有图形界面时）：**OAuth 粘贴回调**
1. 面板 → 添加账号 → 选国内版 → 生成登录链接
2. 在**你自己的电脑浏览器**里打开链接，用那个号的邮箱密码登录
3. 登录成功后地址栏会跳到 `http://127.0.0.1:<port>/authorize?auth_code=...`（浏览器会报打不开，正常）
4. 把**完整地址**复制，粘贴回面板
5. 面板显示「已登录」

> 为什么不能直接改回调地址：Trae 授权页只认它自己 IDE 的那条 `127.0.0.1` 回调，换成 tailnet 域名/别的端口会被拒——这是上游 README 实测过的结论。

## 6. 客户端配置

任选一个支持 OpenAI 兼容协议的工具（Cherry Studio / Chatbox / Cline / Claude Code）：

```
Base URL : https://<主机名>.ts.net/v1
API Key  : install.sh 打印的那个
Model    : 先填 glm-5.2（模板里的 default_model），再接模型列表
```

先跑一句 hello，确认返回正常、面板里积分有扣减。

## 7. 验收清单

全部打勾才算部署完成：

- [ ] `./scripts/healthcheck.sh` 全绿
- [ ] `./scripts/pool-guard.sh` 全绿
- [ ] `ss -ltn | grep 7864` 显示 `127.0.0.1:7864`（**不是** `0.0.0.0`）
- [ ] 从**另一台**装了 tailscale 的机器能打开 `https://<主机名>.ts.net/`
- [ ] 从**没装** tailscale 的设备访问同一地址不通
- [ ] 客户端能正常对话，面板用量有增长
- [ ] `crontab -e` 加了每日备份：`0 4 * * * /path/to/scripts/backup.sh`
- [ ] 关掉一个号（面板里禁用），请求能自动落到另一个号上

## 8. 常见部署失败

| 现象 | 原因 | 处理 |
|---|---|---|
| `/healthz` 一直不通 | 镜像拉不动 / 架构不对 | `docker compose logs --tail=50` |
| 面板能开但保存配置失败 | `config.json` 挂成了 `:ro` | 改 `docker-compose.yml` 去掉 `:ro` |
| tailscale serve 报错 | 版本参数不同 | 脚本已做探测；仍失败看 `sudo tailscale serve --help` |
| 浏览器打不开 `http://127.0.0.1:<port>/authorize?...` | 正常，这是回调地址 | 复制整条 URL 去面板粘贴 |
| 客户端 401 | Key 不对 / 空 Key | 看 `config/config.json` 的 `api_key`，空值 = 不鉴权但只接受本机 |
| 容器重启后账号没了 | `auths/` 没挂载 | 检查 compose 的 volumes |
