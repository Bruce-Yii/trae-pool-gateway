# 本机日常运行（Windows + WSL）

## 端点

| 用途 | 地址 |
|---|---|
| **客户端接入（推荐）** | `http://localhost:7865/v1` |
| 网关本体（面板/内部） | `http://localhost:7864` |
| 面板 | `http://localhost:7864/panel/` |

API Key 在 `config/config.json` 的 `api_key`。

**为什么客户端必须用 7865**：企业租户网关强制要求每个请求带 `session_id`，网关不发这个字段，`scripts/tenant-shim.py` 在 7865 上补注入；直连 7864 会收到上游 `200 + event:error 4001`，且缓存不生效。

## 启动 / 停止

```bash
bash scripts/start-all.sh     # 幂等：网关 + 注入壳 + 用量快照
pkill -x tw2api; pkill -f tenant-shim; pkill -f snapshot-usage
```

Windows 开机自启：`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\trae-pool-gateway.vbs`
（登录后调用 `wsl.exe -e bash .../scripts/start-all.sh`，约 15 秒可用）

WSL 的 localhost 转发偶尔失效（Windows 访问 `localhost:7865` 返回 000）：`wsl --shutdown` 后重新触发启动项即可。

## 自检

```bash
bash scripts/healthcheck.sh   # 服务 / 注入壳 / 池子 / 策略
```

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
http://127.0.0.1:7865/cost        # 页面，60 秒自动刷新
http://127.0.0.1:7865/cost/api    # JSON
```

挂在注入壳（7865）上，和客户端 API 同一个入口，不占额外端口。

内容：按模型 / 按账号 / 按小时的 token 与费用。费用按 TRAE 企业版官方公式换算：

```
费用 = (输入 − 缓存命中) × 输入单价 + 输出 × 输出单价 + 缓存命中 × 缓存单价
```

页面同时显示「原价」与「折后」（企业版限时半价活动 5 折）。

数据源是网关的 `/panel/api/usage`，只读，每 10 分钟另存一份到 `data/usage-history.jsonl`（重启不丢）。

命令行模式：

```bash
python3 scripts/cost_report.py                # 终端表格
python3 scripts/cost_report.py --html out.html
```
## 端口与环境变量

| 变量 | 默认 | 用途 |
|---|---|---|
| `TW2API_PORT` | 7864 | 网关监听端口 |
| `TW2API_SHIM_PORT` | 7865 | 注入壳监听端口（企业号客户端就填这个） |

两个端口都可以改，改完记得同时改客户端 Base URL。安装时可 `--no-shim` 跳过注入壳（个人号不需要）。

## systemd / launchd 方式（服务器与 Mac）

```bash
# Linux
sudo ./scripts/install.sh              # 自动装网关 + 注入壳两个 systemd 服务
sudo ./scripts/install.sh --no-shim    # 个人号：只装网关
systemctl status trae-pool-gateway trae-tenant-shim

# macOS
./scripts/install.sh                   # 自动装两个 launchd 服务
launchctl print gui/$(id -u)/com.trae.pool-gateway
launchctl print gui/$(id -u)/com.trae.tenant-shim
```