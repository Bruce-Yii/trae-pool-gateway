# 交付说明（给接手的人看）

这份文档面向**第一次拿到这个仓库的人**。目标：30 分钟内在一台干净的 Linux 服务器上跑起来。

> 项目定位：自用级 Trae 号池网关。只服务本机 / 内网的几个人，不对外、不分发 Key。

---

## 一、这是什么

一句话：**把多个 Trae 账号聚合成一个 OpenAI 兼容的 API 端点**，并解决企业租户网关的两个硬问题（`session_id` 缺失、面板不显示金额）。

```
你的客户端（DSH / Cherry Studio / Claude Code）
        │  OpenAI 格式请求
        ▼
127.0.0.1:7864   app/tw2api（Go 单二进制）
        │  补 session_id、选号、粘性、缓存
        ▼
console.enterprise.trae.cn（TRAE 官方）
```

客户端两个端口都能用：**7865**（兼容入口，纯 TCP 中继）或 **7864**（规范入口）。
`/panel/` 是管理面板，`/v1/` 是 API。

> 7865 原本是发 `session_id` 的 Python 壳，功能已编进 `app/tw2api`；
> 端口保留为 `scripts/port-alias.py` 中继，**既有客户端不用改 Base URL**。

> 历史遗留：曾有 7865（session_id 注入壳）、7866（面板代理）两个 Python 进程，逻辑都已编进二进制。
> 7865 端口保留为兼容中继；7866 已彻底删除（成本看板改用 `cost_report.py --serve`）。
> **已全部编进二进制**，不再需要。如果你看到旧文档提到它们，那是过时的。

---

## 二、五分钟跑起来

### 前置条件

| 依赖 | 必需? | 说明 |
|---|---|---|
| Linux x86_64 | **是** | 服务器 / WSL 都行。macOS 见 `docs/02c-deploy-mac.md` |
| `curl jq openssl tar` | **是** | `sudo apt install -y curl jq openssl tar` |
| **Go 1.26.10+** | **是** | 仓库不含二进制，必须自己编译（见下）。约 5 分钟 |
| Python 3.8+ | 否 | 只有 `scripts/cost_report.py`（命令行对账）需要 |
| Node.js 18+ | 否 | 只有批量加号脚本 `scripts/batch-login.js` 需要 |

**为什么必须自己编译**：`app/tw2api` 是构建产物，不入库（9.7MB）。
`scripts/build-patched.sh` 会从钉死的上游 tag 重新 clone 源码、打 114 处补丁、
编译、并校验产物哈希与 `upstream.lock` 一致。

### 步骤

```bash
# 1. 克隆仓库
git clone https://github.com/Bruce-Yii/trae-pool-gateway.git /opt/trae-pool-gateway
cd /opt/trae-pool-gateway

# 2. 编译二进制（需要 Go 1.26.10+）
#    这一步会从钉死的 tag 重新 clone 上游源码、打 114 处补丁、编译。
#    约 3-5 分钟，需要联网。
bash scripts/build-patched.sh

# 3. 安装（生成 config、装 systemd 单元、起服务）
bash scripts/install.sh

# 4. 验收
bash scripts/healthcheck.sh
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7864/healthz   # 期望 200
```

**装 Go 1.26.10**（`build-patched.sh` 的 `go.mod` 要求 `>= 1.26.10`，1.23 会直接拒绝编译）：

```bash
# 官方源
wget https://go.dev/dl/go1.26.10.linux-amd64.tar.gz
sudo tar -C /usr/local -xzf go1.26.10.linux-amd64.tar.gz
export PATH=$PATH:/usr/local/go/bin
go version          # 期望 go1.26.10 linux/amd64

# 国内 go.dev 慢/不通时用镜像
# wget https://golang.google.cn/dl/go1.26.10.linux-amd64.tar.gz
```

**编译会联网**：拉上游源码（github.com）+ Go 模块（proxy.golang.org）。
国内网络建议先设 `export GOPROXY=https://goproxy.cn,direct`。

### 加账号

**方式一：面板点（一个一个加）**

```bash
# 打开面板（本机浏览器）
http://127.0.0.1:7864/panel/
```

面板里点「添加账号」，按提示用浏览器登录一个 Trae 账号。**账号凭证只落在 `auths/`，不入库。**

**方式二：CSV 批量加（有账号表时）**

仓库里带了 `scripts/batch-login.js`，用 CSV 一次加完。

**前置**：Node.js 18+、Chrome/Chromeium。仓库根有 `package.json`，装依赖就一条命令：

```bash
# 1. 装依赖（package.json 已声明 playwright-core）
npm install

# 2. 准备 CSV：每行「邮箱,密码」，# 开头是注释
cat > accounts.csv <<'CSV'
# 企业号清单
team011125@yiqiai.tech,你的密码
team011126@yiqiai.tech,你的密码
CSV
chmod 600 accounts.csv        # 里面有明文密码，权限收紧

# 3. 批量登录（--delay 20 = 每个号间隔 20 秒，避免风控）
node scripts/batch-login.js --csv accounts.csv --delay 20 --retry 2

# 4. 验收
ls auths/                     # 应该出现 trae-<uid>.json
bash scripts/healthcheck.sh
```

> 它用浏览器自动化，因为 Trae 的授权页要求真人填邮箱密码 + 勾协议。

**两个已知坑**：

1. **必须能启动真实浏览器**。脚本默认用系统 Chrome（`channel:"chrome"`）。
   纯 Linux 服务器上要先装：`sudo apt install -y chromium-browser`
   或 `npx playwright install --with-deps chromium`。
   WSL 里若报 `libasound.so.2: cannot open shared object file`，说明缺浏览器系统库，
   跑 `npx playwright install-deps chromium` 补。
2. **会被风控**。`--delay` 别低于 20 秒，一次别超过 10 个号。

**参数说明**：

| 参数 | 默认 | 说明 |
|---|---|---|
| `--csv <file>` | — | 账号表路径（每行 `邮箱,密码`） |
| `--delay <秒>` | 15 | 每个号之间等待，避免触发风控 |
| `--retry <次>` | 2 | 单个号失败重试次数 |
| `--headless` | 关 | 无头模式（服务器上没显示器时**必须**加这个） |

**它做了什么**（不是黑盒）：

```
打开 {consoleHost}/authorization（PKCE 授权）
  → 页面跳 /login，填邮箱密码，勾协议
  → 点「登录」→「继续使用此账号」
  → 回调 127.0.0.1:18200/authorize 拿 userJwt
  → 写 auths/trae-<uid>.json（权限 600）
```

**注意**：

- CSV 里有**明文密码**，用完删掉，别提交（`.gitignore` 已排除 `*.csv`）
- 登录态绑设备：`auths/` 里的 token 换机器不能用，所以**每个环境各登录一次**
- `accessToken` 14 天到期，**每 13 天重跑一次**（`scripts/relogin-due.js` 会自动挑快过期的）

**方式三：续期（13 天后）**

```bash
# 自动挑出「快到期」的号重登，每次最多 20 个
node scripts/relogin-due.js --csv accounts.csv --cycle 13 --max 20
```

---

## 三、你会看到什么

面板五个页面：

| 页面 | 显示什么 |
|---|---|
| **账号池** | 每个号的余额 / 总额（`¥14.00 / ¥40.00`）、状态、用量、最近成功 |
| **模型** | 27 个模型（`-max` 变体已合并，同价留上下文大的）、单价、已花 |
| **用量** | 请求数、token、缓存命中率、估算费用 |
| **配置** | 服务 / 排程 / 冷却 / 选号 / 会话粘性 / 上游 / 日志 / 计费口径（只读） |
| **运行日志** | 每条请求的结果、耗时、token、费用、请求 ID |

### 金额是怎么算的

**唯一公式**（官方原文）：

```
费用 = (输入 − 缓存命中) × 输入单价
     + 输出 × 输出单价
     + 缓存命中 × 缓存单价
再 × 0.5（套餐内限时 5 折，官方实现是逐项 token 四舍五入折半）
```

**单价表**：`scripts/cost_report.py` 的 `PRICE`（25 条官方刊例价），
和 Go 侧 `internal/usage/pricing.go` 的 `officialPricesCNY` **逐条一致**。
`build-patched.sh --verify` 会断言这一点。

**额度口径**：每席位 `¥40.00`（官方「基础会话总限额」）。
面板显示 `余额 / 总额`，超支会标红。

**边界**：只统计**经过本网关**的流量。IDE 直连和补全不经过，所以不等于官方账单。

---

## 四、二进制为什么带补丁

`app/tw2api` 是从 `misakano7545/traework2api-panel` 的 `v2026.11.25.1753` 源码编译的，
编译前打了 **114 处文本替换**（`scripts/build-patched.sh`）。

**为什么必须打补丁**（不是偏好，是硬需求）：

| 补丁 | 不改会怎样 |
|---|---|
| `payload.go` 补 `session_id` | 企业租户网关直接回 4001，**所有请求失败** |
| `index.go` 本机免登录 | 每次打开面板都要手输 API Key |
| `panel.go` + `app.js` 费用列 | 面板只显示积分（不参与扣费），看不到花了多少钱 |
| `pricing.go` 官方价表 | 主力模型 `DeepSeek-V4.1-Flash-1017` 查不到价，费用显示 `—` |

**补丁是文本替换，不是 fork**：每次编译都从钉死的 tag 重新 clone 源码再打补丁。
上游升级时补丁失配 → `build-patched.sh --verify` **报错**，不会静默失效。

**哈希锁定**：`upstream.lock` 记录 `builtSha256` + `patchScriptSha256` + 114 条 patch 清单。
`scripts/reuse-guard.sh` 第 9 条会核对磁盘二进制与锁是否一致。

---

## 五、日常运维

```bash
bash scripts/healthcheck.sh          # 健康检查（服务/池子/策略）
bash scripts/pool-guard.sh           # 策略不变量校验（改配置后必跑）
bash scripts/reuse-guard.sh          # 复用纪律（10 条硬规则）
bash scripts/backup.sh               # 打包 auths/data/config，保留 14 份
python3 scripts/cost_report.py       # 命令行费用报表
```

**改配置后**：`pool-guard.sh` 必须通过，否则说明改坏了策略。

**上游升级**：`scripts/upstream-sync.sh` 看契约 → 改 `.env` 的版本 → `--write` 重建锁 → `install.sh`。

---

## 六、这个仓库里有什么 / 没什么

### 有

```
scripts/    20 个脚本（安装、守卫、构建、备份、报表）
docs/       24 篇部署与运维文档（另有 169 篇官方文档副本在 docs/upstream/）
config/     policy.jq（策略补丁，install.sh 会把它应用到 config.json 上）
tests/      场景矩阵 15 条（install/healthcheck 改动必须跑）
deploy/     systemd 单元 + launchd plist 示例
upstream.lock  上游版本与哈希锁定
```

### 没有（正常）

```
app/tw2api      二进制不入库（1.9MB → 9.7MB，走 Release 或手工传）
auths/          账号凭证不入库
config/config.json  安装时生成，里面有 api_key
data/           运行时数据
.env            只有 .env.example，复制一份改
```

---

## 七、已知限制

| 限制 | 说明 |
|---|---|
| **只有 Linux x86_64 验证过** | macOS 路径实现了但没在真机跑过（`docs/02c-deploy-mac.md`） |
| **企业号需要企业管理员权限才能加** | 个人号走不了企业网关，缓存不会命中 |
| **签到默认关闭** | 企业号签到会暴露「一窝号在同一台机器」，且积分不参与扣费 |
| **金额是估算** | 只算经过网关的流量，不等于官方账单 |
| **补丁依赖上游 DOM 结构** | 上游改 `app.js` 的 `credCell` 或表头文字，补丁会失配（`--verify` 会报） |

---

## 八、遇到问题

1. `docs/11-troubleshooting.md` —— 按报错码和现象索引
2. `bash scripts/healthcheck.sh` —— 先看它说什么
3. 服务起不来看 `data/tw2api.log` 和 `journalctl -u trae-pool-gateway -n 50`

**最常见的两个坑**：

- **端口不通**：`config.json` 的 `listen` 必须是 `127.0.0.1:7864`（`policy.jq` 会强制）。绑 `0.0.0.0` 会被 `pool-guard.sh` 拒绝。
- **所有请求 4001**：二进制没打 `session_id` 补丁。用发布方给的二进制，或自己 `build-patched.sh`。

---

## 九、更新到最新版本

上游（`app/tw2api` 的源码来源）或面板补丁更新后，同步到你那台服务器：

```bash
cd /opt/trae-pool-gateway

# 1. 先看有什么变化（不落地，安全）
git fetch origin
git log --oneline HEAD..origin/main      # 别人改了什么
git diff --stat HEAD..origin/main        # 改了哪些文件

# 2. 备份（凭证 + 数据，出问题能回滚）
bash scripts/backup.sh

# 3. 拉代码
git pull --ff-only origin main
#    --ff-only：拒绝产生本地合并提交。有本地改动时会直接报错而不是悄悄合并，
#    这正是你要的——有问题应该显式处理，不要自动合并。

# 4. 重新编译（补丁变了就必须重编）
bash scripts/build-patched.sh

# 5. 重启
bash scripts/start-all.sh --restart

# 6. 验收
bash scripts/healthcheck.sh
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7864/healthz   # 期望 200
```

**注意**：

- `git pull` 只动**代码**，不碰 `auths/`、`config/config.json`、`data/`（都在 `.gitignore` 里）。
  所以更新不会丢账号，也不会重置你的 `api_key`。
- **必须重编**：`app/tw2api` 是构建产物不入库。只 `git pull` 不编译，跑的还是旧二进制。
- 编译后 `reuse-guard` 会核对二进制哈希与 `upstream.lock` 一致；不一致会拒绝。
- 想回滚：`git reset --hard <旧提交>` 后重跑 `build-patched.sh`。
  凭证和数据不在 git 里，不受影响。

**如果你没有改过任何文件**，上面 1-6 步就是全部。
**如果你改过**（比如调了 `config/policy.jq`），先 `git stash` 再更新，然后 `git stash pop`。

---

## 十、给接手者的一句话

**这个项目的所有设计决定都是被具体故障打出来的**，不是拍脑袋。

`docs/04-risk.md` 写了为什么某些事**不做**（代理池、指纹伪造、批量登录），
`docs/12-billing.md` 写了金额怎么算、为什么这么算。

**改之前先读这两份。**
