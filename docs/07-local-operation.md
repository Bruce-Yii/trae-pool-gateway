# 本机日常运行（Windows + WSL）

## 端点

三个端口，各管一件事：

| 用途 | 地址 | 说明 |
|---|---|---|
| **客户端接入（推荐）** | `http://localhost:7865/v1` | 注入壳，补 `session_id` |
| 网关本体（内部） | `http://localhost:7864` | 上游原版，**没有**面板补丁 |
| **面板（用这个）** | `http://localhost:7866/panel/` | 面板代理：积分→元、免登录、模型单价 |
| 成本看板 | `http://localhost:7866/cost` | 挂在面板代理上 |
| 网关自带面板（原版） | `http://localhost:7864/panel/` | 没有补丁，只用于对照排障 |

API Key 在 `config/config.json` 的 `api_key`。

**面板代理在 7866，7865 会转发。** 具体转发规则（`scripts/tenant-shim.py` 的 `_forward_to_panel`）：

- `/v1/*` → 留在 7865，补完 `session_id` 再转发 7864
- `/panel/*`、`/cost*` → 转发到 **7866**（`scripts/panel-proxy.py`）

所以 `http://127.0.0.1:7865/cost` 也能打开，**但那是 7866 转发过来的**。排查时别被这个迷惑：
7865 通不代表 7866 活着，反之亦然。

**为什么客户端必须用 7865**：企业租户网关强制要求每个请求带 `session_id`，网关不发这个字段，`scripts/tenant-shim.py` 在 7865 上补注入；直连 7864 会收到上游 `200 + event:error 4001`，且缓存不生效。

**为什么面板要看 7866 而不是 7864**：7864 是上游原版面板，没有金额换算（显示积分）、没有免登录、模型页「倍率」列全是 `—`。7866 的 `panel-proxy.py` 在返回 HTML 前注入补丁。

## 启动 / 停止

```bash
bash scripts/start-all.sh            # 幂等：网关(7864) + 注入壳(7865) + 面板代理(7866) + 用量快照
bash scripts/start-all.sh --status   # 只看三进程状态与 healthz
bash scripts/start-all.sh --restart-panel   # 只重启面板代理，模型流量不受影响
pkill -x tw2api; pkill -f tenant-shim; pkill -f panel-proxy; pkill -f snapshot-usage
```

**改面板相关的东西只重启 7866**（`--restart-panel`）：7865 上挂着模型的 SSE 长连接，
重启它会打断正在跑的请求。这是拆 7866 的唯一目的。

Windows 开机自启：`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\trae-pool-gateway.vbs`
（登录后调用 `wsl.exe -e bash .../scripts/start-all.sh`，约 15 秒可用）

WSL 的 localhost 转发偶尔失效（Windows 访问 `localhost:7865` 返回 000）：`wsl --shutdown` 后重新触发启动项即可。

## 自检

```bash
bash scripts/healthcheck.sh   # 服务 / 注入壳 / 池子 / 策略
```

⚠ **`healthcheck.sh` 不检查 7866**（面板代理）。面板打不开时它可能仍然全绿，
要单独打一次：

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7866/panel/    # 期望 200
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7866/cost      # 期望 200
```

三个端口一次全测：

```bash
for p in 7864 7865 7866; do
  printf '%s -> %s\n' "$p" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$p/healthz" || echo 000)"
done
```

判读（重要，别只看一个 200 就以为面板好了）：

| 探测 | 200 说明什么 | 说明不了什么 |
|---|---|---|
| `7864/healthz` | 网关本体活着 | 面板代理、注入壳是否活着 |
| `7865/healthz` | 注入壳活着（它会转发到 7864） | 7866 是否活着 |
| `7866/healthz` | **只说明 7866 在监听**——这个路径会被代理到 7864，7864 的 200 会原样返回 | 面板补丁是否生效 |
| `7866/panel/` | 面板代理活着**且**补丁路径能出页面 | — |
| `7866/cost` | 看板能生成（它要读 `/panel/api/usage`，等于连网关也验了） | — |

所以「面板打不开」的排查要用 `7866/panel/`，不是 `7866/healthz`。

> 验收必须在 **Windows 侧**跑（AGENTS.md 第 13 条），WSL 内部 200 不算通过。

## 缓存验证

```bash
# 1) 面板实时聚合（72h 窗口，含历史冷启动流量）
curl -s -H "Authorization: Bearer $KEY" http://127.0.0.1:7864/panel/api/overview \
  | jq '{usage_hours, accounts: [.accounts[] | {uid, prompt: .usage.prompt_tokens, cache: .usage.cache_hit_tokens}]}'

# 2) 增量落盘（每 10 分钟一行，重启不丢）
tail -1 data/usage-history.jsonl | jq .
```

判断口径：
- **看增量，不看累计**。累计命中率掺了修复前的冷启动流量（约 22%），单请求看第二次是否 `cached_tokens > 0`
- 冷/热实测基线：28k prompt 第二次 `cached=28032/28044 = 99.9%`，扣费 0.78 -> 0.08

## 已知坑

| 现象 | 原因 | 处理 |
|---|---|---|
| 4001 `param is invalid` | 请求没带 session_id（用了 7864） | 客户端改 7865 |
| 模型名 4001 | 企业名录拼写不同（`DeepSeek-V4.1-Flash` 大写） | 用 `/v1/models` 返回的 id |
| Windows 连不上 7865 | WSL localhost 转发失效 | `wsl --shutdown` + 重新触发启动项 |
| 面板保存配置后策略回退 | 上游面板会写默认值 | `bash scripts/apply-policy.sh` |

## 成本看板

```
http://127.0.0.1:7866/cost        # 页面，60 秒自动刷新
http://127.0.0.1:7866/cost/api    # JSON
```

**看板挂在面板代理（7866）上**，和面板同一个进程（`scripts/panel-proxy.py`）。
`http://127.0.0.1:7865/cost` 也能打开——那是 7865 转发到 7866 的，不是独立实现。
7865 挂了 / 7866 挂了，两种情况下这两个地址的表现不同，排查时分开测（见
[`11-troubleshooting.md`](11-troubleshooting.md) 的「面板/看板打不开」）。

内容：按模型 / 按账号 / 按小时的 token 与费用。费用按 TRAE 企业版官方公式换算：

```
费用 = (输入 − 缓存命中) × 输入单价 + 输出 × 输出单价 + 缓存命中 × 缓存单价
```

单价表的唯一实现在 `scripts/cost_report.py` 的 `PRICE`（25 条），本文档
[`12-billing.md`](12-billing.md) 是它的镜像。页面同时显示「原价」与「折后」（企业版限时半价活动 5 折）。

数据源是网关的 `/panel/api/usage`，只读，每 10 分钟另存一份到 `data/usage-history.jsonl`（重启不丢）。

命令行模式：

```bash
python3 scripts/cost_report.py                # 终端表格
python3 scripts/cost_report.py --html out.html
python3 scripts/cost_report.py --serve        # 单独起一个看板（默认也绑 7866，会和面板代理抢端口）
```

> `--serve` 只用于没有面板代理的场景；本机跑 `start-all.sh` 时 7866 已被
> `panel-proxy.py` 占用，别用 `--serve`。

## 端口与环境变量

| 变量 | 默认 | 用途 |
|---|---|---|
| `TW2API_PORT` | 7864 | 网关监听端口 |
| `TW2API_SHIM_PORT` | 7865 | 注入壳监听端口（企业号客户端就填这个） |
| `TW2API_PANEL_PORT` | 7866 | 面板代理监听端口（面板 + `/cost`） |

三个端口都可以改，改完记得同时改客户端 Base URL。安装时可 `--no-shim` 跳过注入壳（个人号不需要）。

> 端口号目前**硬编码在多个脚本里**（`start-all.sh` 21 处等），没有单一事实源。
> 想改端口要全局搜 `7864` / `7865` / `7866`。统一到 `config/ports.env` 是待办（`TODO.md` 第 8 条），
> **那个文件还不存在**。

## systemd / launchd 方式（服务器与 Mac）

```bash
# Linux
sudo ./scripts/install.sh              # 自动装网关 + 注入壳两个 systemd 服务
sudo ./scripts/install.sh --no-shim    # 个人号：只装网关
systemctl status trae-pool-gateway trae-tenant-shim

# macOS（不要 sudo：launchd 是用户级服务 gui/$UID）
./scripts/install.sh                   # 自动装两个 launchd 服务（--no-shim 只装网关）
launchctl print gui/$(id -u)/com.trae.pool-gateway
launchctl print gui/$(id -u)/com.trae.tenant-shim
# 重启网关：launchctl kickstart -k gui/$(id -u)/com.trae.pool-gateway
# 看日志  ：tail -f data/tw2api.log
# 不要用 scripts/start-all.sh：它依赖 setsid/ss，且会和 KeepAlive 抢同一个端口
```