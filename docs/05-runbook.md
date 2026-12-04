# 05 Runbook

## 日常

| 频率 | 动作 | 命令 |
|---|---|---|
| 每天 | 健康自检 | `./scripts/healthcheck.sh` |
| 每天 | 看面板号池状态、积分、429 计数 | 浏览器打开 `https://<主机名>.ts.net/` |
| 每周 | 策略校验 + 号池盘点 | `./scripts/pool-guard.sh` |
| 每周 | 看用量趋势，决定要不要缩池 | 面板用量页 |
| 每月 | 演练一次恢复：解一份备份到临时目录验证能读 | 见下方「恢复」 |

cron 建议：

```cron
0 4 * * *  /opt/trae-pool-gateway/scripts/backup.sh  >> /var/log/trae-pool-backup.log 2>&1
0 8 * * *  /opt/trae-pool-gateway/scripts/healthcheck.sh >> /var/log/trae-pool-health.log 2>&1
```

## 故障分级

| 级别 | 定义 | 响应 |
|---|---|---|
| P1 | 整池被风控（403 / BLOCKED 连续出现） | 立即整池停，24h 后再评估 |
| P2 | 大量 429 / 请求成功率显著下降 | 降并发、缩池、换模型，观察 24h |
| P3 | 单号失效 / refresh 失败 | 摘号、换库存、继续跑 |
| P4 | 容器挂 / 端口不通 | 重启、看日志、回滚版本 |
| P5 | api_key 泄露 | 轮换 Key，重发客户端配置 |

---

## P1 整池被风控

**症状**：日志里 403 / `4015` / `4019` / `BLOCKED` 连续出现，多个号同时失败。

```bash
# 1. 先停，不要继续压
sudo systemctl stop trae-tenant-shim trae-pool-gateway

# 2. 看有多少号被点名
./scripts/healthcheck.sh        # 403 计数
sudo journalctl -u trae-pool-gateway -n 500 --no-pager | grep -E '403|4015|4019|BLOCKED'

# 3. 备份现场
./scripts/backup.sh

# 4. 面板里逐个试：官方客户端能否正常登录
#    - 能登录的号 → 禁用 24h 后再启用
#    - 不能登录的号 → 直接摘掉，换库存

# 5. 24h 后只恢复 2~3 个号，观察一天，再决定是否恢复全部
sudo systemctl start trae-pool-gateway
```

**不要**：换号重试、加大并发、开代理、批量重新登录。任何"反制"动作都会让平台从"标记"升级到"处置"。

## P2 429 风暴

**症状**：`429` 频繁，但 403 没有。

```bash
# 降并发（改 config/config.json 后重启，或面板改）
jq '.pool.max_in_flight = 1' config/config.json > /tmp/c.json && mv /tmp/c.json config/config.json
sudo systemctl restart trae-pool-gateway

# 换到冷门/低倍率模型，避开高峰模型
# 面板 → 模型 → 把高频模型从候选里临时关掉
```

观察 24h，恢复到 `max_in_flight=2` 后如果 429 复发，说明池子产能已经到顶，**缩池或缩用户**，不要加号。

## P3 单号失效

```bash
# 1. 面板找到该号 → 禁用
# 2. 从 auths/ 摘掉（不要直接删，先归档）
mkdir -p auths/_dead && mv auths/<account>.json auths/_dead/
# 注意：_dead 目录不能被网关读到，确认网关只扫 auths/*.json 一层
# 3. 从库存补一个（按 docs/03-accounts.md 的流程）
# 4. ./scripts/pool-guard.sh
```

## P4 服务起不来

```bash
systemctl status trae-pool-gateway trae-tenant-shim --no-pager
sudo journalctl -u trae-pool-gateway -n 100 --no-pager
sudo systemctl start trae-pool-gateway trae-tenant-shim

# 还是起不来 → 看启动日志
tail -50 data/tw2api.log
# 二进制坏了 → 重新装（会重新校验 sha256）
sudo ./scripts/install.sh
```

`auths/` 在安装目录里，重装不会动它（install.sh 保留已存在配置与凭证）。

## P5 api_key 泄露

```bash
# 1. 生成新 Key
NEW=$(openssl rand -hex 24)
jq --arg k "$NEW" '.api_key = $k' config/config.json > /tmp/c.json && mv /tmp/c.json config/config.json
chmod 600 config/config.json
sudo systemctl restart trae-pool-gateway trae-tenant-shim
# 2. 把新 Key 发给成员，旧的立即作废
```

## 恢复

```bash
# 从备份还原（先停服务）
sudo systemctl stop trae-tenant-shim trae-pool-gateway
mkdir -p /tmp/restore && tar xzf backups/trae-pool-<时间戳>.tar.gz -C /tmp/restore
# 核对 /tmp/restore/auths 的号数、config/config.json 的 api_key
cp -a /tmp/restore/auths/. auths/
cp /tmp/restore/config/config.json config/config.json
chmod 700 auths && chmod 600 config/config.json
sudo systemctl start trae-pool-gateway trae-tenant-shim
./scripts/healthcheck.sh
```

## 仓库同步（本机 ↔ GitHub）

### 正确方式：配一次凭据助手，然后普通 `git push` / `git pull`

```bash
# 一次性配置（token 从 gh 取；WSL 里没装 gh 会自动退回调 Windows 侧的 gh）
install -m 755 scripts/git-credential-gh.sh ~/.local/bin/git-credential-gh.sh
git config --global credential.helper '!'"$HOME/.local/bin/git-credential-gh.sh"

# 之后正常用
git fetch origin
git push origin main
```

`scripts/git-credential-gh.sh` 每次现取 token（`gh auth token`），**不落盘**。
取 token 顺序：`GITHUB_TOKEN` 环境变量 → 本机 `gh` → Windows 侧 `gh`（WSL）。

### 错误方式（踩过的坑）

```bash
# ❌ 不要把 token 拼进 remote URL（下面用占位符示意，别照抄）
git push "https://<USER>:<TOKEN>@github.com/owner/repo.git" main
```

**两个后果**：

1. token 会进 shell 历史 / 进程列表 / `git remote -v`，容易泄漏
2. **`git push <url>` 不更新 `refs/remotes/origin/main`** ——
   于是 `git status` 显示「ahead 76」，其实早就推上去了；
   反过来也可能以为同步了其实没有。2026-12-04 就因为这个误判过一次。

判断是否同步，只看这个（不要凭 `git status` 的 ahead 数猜）：

```bash
git fetch origin
git rev-parse HEAD origin/main     # 两行 sha 相同 = 已同步
git rev-list --count origin/main..HEAD   # 0 = 没有未推送
```

### 推送前会自动跑守卫

`install-hooks.sh` 装的 pre-push 会跑 `reuse-guard`（10 条）+ `smoke`，
不通过直接拒绝推送。**这是好事，别用 `--no-verify` 绕过。**

---

## 升级

```bash
# 1. 看 release notes，确认 config 字段没变
# 2. 备份
./scripts/backup.sh
# 3. 改 .env 的 TW2API_VERSION 后重装（会按新版本重新校验哈希）
sudo ./scripts/install.sh
# 4. 验收
./scripts/healthcheck.sh && ./scripts/pool-guard.sh
```

失败就改回旧版本号重跑第 3 步；`upstream.lock` 里钉的是当前版本的哈希，换版本要先跑 `./scripts/upstream-sync.sh --write`。

## 退出（什么时候该收手）

出现以下任意组合，说明这套东西已经到了生命周期的终点，按顺序收尾：

1. 库存可用号 < 20，且一周内掉号 ≥ 3
2. 连续两次整池风控，间隔不到一周
3. 官方客户端对多个号也无法登录

收尾动作：

```bash
./scripts/backup.sh          # 留最后一份现场
sudo systemctl disable --now trae-pool-gateway   # 停服并取消开机自启
# 通知使用者切换到商业 API（提前准备，别等挂了才说）
```

留着的备份是"以后想复盘/迁移"用的，不是"以后重启"。**这批号用完了就是用完了。**
