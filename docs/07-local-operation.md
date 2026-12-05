# 本机日常运行（Windows + WSL）

## 端点

**只有一个端口：7864。7865 已于 2026-12-05 关闭，不要再配。**

| 用途 | 地址 |
|---|---|
| **客户端接入** | `http://127.0.0.1:7864/v1` |
| **面板** | `http://127.0.0.1:7864/panel/` |
| 成本看板（可选） | `python3 scripts/cost_report.py --serve` → `http://127.0.0.1:7866/cost` |

API Key 在 `config/config.json` 的 `api_key`。面板本机免登录（源码级补丁注入）。

> **2026-12-05：7865 彻底关闭（用户原话「这是好多次了，这个问题出现无数次」）**
>
> **为什么关**：7865 只是 `scripts/port-alias.py` 的纯 TCP 中继，链路是
> `Windows 客户端 → wslrelay → port-alias(7865) → 网关(7864)`。
> **wslrelay 在网关或中继重启后会把 7865 的转发卡死** —— 症状是
> 「WSL 内 200、Windows 侧全超时」，Windows 侧 netstat 能看到 7865 上堆着 CLOSE_WAIT。
> 2026-12-05 一天内断了三次，每次都要手动重建。
>
> **为什么不修 wslrelay**：它是 WSL 自带的端口转发，没有配置入口；
> AGENTS.md 第 13 条写明「重建只能 `wsl --shutdown`」，代价是 WSL 里所有进程死掉。
>
> **怎么根治**：去掉这一层。7864 在 Windows 侧实测稳定（10/10 请求 200，平均 859ms，
> 最大 1066ms），根本不需要中继。
>
> **`.env` 里 `TW2API_ALIAS_PORT=0` 固化这个决定**。要临时恢复：
> `TW2API_ALIAS_PORT=7865 bash scripts/start-all.sh`。
>
> **所有客户端 Base URL 必须改成 `http://127.0.0.1:7864/v1`**（DSH 的
> `profiles/desktop/cordis.patch.yml` 已改）。

## 启动 / 停止

```bash
bash scripts/autostart.sh            # 幂等：起网关+快照，并拉起看门狗（开机自启用这个）
bash scripts/start-all.sh            # 只起网关+快照，不管看门狗
bash scripts/start-all.sh --status   # 看进程状态与 healthz
bash scripts/start-all.sh --restart  # 重启全部
bash scripts/start-all.sh --stop     # 停止全部
```

`start-all.sh --status` 认 `TW2API_PORT`，端口改了也能查（不再硬编码 7864）。

**成本看板**（可选，独立进程，不占 7864）：

```bash
python3 scripts/cost_report.py --serve          # 起在 127.0.0.1:7866
python3 scripts/cost_report.py --port 7867      # 换端口
python3 scripts/cost_report.py                  # 或者只看终端表格
```

## 开机自启与自动恢复

Windows 启动项：`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\trae-pool-gateway.vbs`

它调 `scripts/autostart.sh`，做两件事：

1. `start-all.sh` —— 起网关 + 用量快照
2. 拉起 `scripts/watchdog.sh` —— **进程崩了自动重启**

### 为什么要有看门狗

开机自启只跑一次。如果 `tw2api` 之后崩溃、被 OOM 杀掉、或被误杀，**没有任何东西会重启它** ——
表现就是"机器明明开着，网关却挂了"（2026-12-05 就是这样：晚上 19:34 还在跑，早上发现不通）。

看门狗每 30 秒查一次 `/healthz`，**连续 3 次失败**（约 90 秒）才执行 `start-all.sh --restart`，
避免上游抖动误判。日志：`data/watchdog.log`。

```bash
# 看门狗状态
pgrep -af watchdog.sh
tail -20 data/watchdog.log

# 只检查一次（rc=0 健康）
bash scripts/watchdog.sh --once
```

### 实测

- 沙箱用真实二进制 `kill -9` 网关 → **5 秒内自动恢复**
- 生产间隔 30s × 3 次阈值 → 最坏约 90 秒恢复

### 开机空窗（看门狗管不到）

Windows 启动 → WSL 冷启动 → 加载 20 个账号，**约 2.5 分钟**（实测 03:18:30 启动，03:21:03 就绪）。
这段时间客户端会连不上，属预期。看门狗从 autostart 跑完才开始工作。

### WSL localhost 转发失效

Windows 访问 `localhost:7864` 返回 000、但 WSL 内 `curl 127.0.0.1:7864` 正常：
`wsl --shutdown` 后重新触发启动项（或直接跑 `bash scripts/autostart.sh`）。

> 注意：`wsl --shutdown` 会杀掉 WSL 里所有进程，之后必须重跑 `autostart.sh`。

## 为什么只剩一个端口

原来的设计是三个进程各管一件事：

```
客户端 → 7865 注入壳 → 7864 网关 → 官方
                ↓
           7866 面板代理（改面板 HTML）
```

问题是**这两层壳都是「在别人的二进制外面打补丁」**：

- 7865 那个壳存在的唯一理由，是上游二进制不发 `session_id`（企业网关会回 4001）
- 7866 存在的唯一理由，是上游面板显示积分而不是金额

而 `app/tw2api` **是我们自己编译的代码**（`scripts/build-patched.sh` 从钉死的 tag 重新 clone、
打补丁、`go build`），所以这两件事都可以直接改源码：

| 原来在壳里做 | 现在在哪 |
|---|---|
| 7865 补 `session_id` | `internal/upstream/payload.go` 的 `PrepareBody` |
| 7866 注入免登录 | `internal/panel/index.go` 的 `appScript`（只给回环请求） |
| 7866 改写面板 API | `internal/panel/panel.go` + `app.js` 源码补丁 |

**收益**：进程从 4 个降到 2 个（网关 + 快照），少两个故障点。
历史上所有「服务挂了」的事故都出在那两个 Python 壳上（backlog 只有 5、`Content-Length` 解析崩溃）。
