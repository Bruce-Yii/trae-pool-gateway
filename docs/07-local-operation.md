# 本机日常运行（Windows + WSL）

## 端点

**只有一个端口：7864。**

| 用途 | 地址 |
|---|---|
| **客户端接入** | `http://localhost:7864/v1` |
| **面板** | `http://localhost:7864/panel/` |
| 成本看板（可选） | `python3 scripts/cost_report.py --serve` → `http://127.0.0.1:7866/cost` |

API Key 在 `config/config.json` 的 `api_key`。面板本机免登录（源码级补丁注入）。

> **2026-12-04 变更**：7865（`session_id` 注入壳）和 7866（面板代理）已删除。
> 两个功能都编进了 `app/tw2api`：
> - `session_id` 在 `internal/upstream/payload.go` 的 `PrepareBody` 里补
> - 面板免登录在 `internal/panel/index.go` 的 `appScript` 里注入（只给回环请求）
>
> 客户端配置里的 `7865` 要改成 `7864`。

## 启动 / 停止

```bash
bash scripts/start-all.sh            # 幂等：网关(7864) + 用量快照
bash scripts/start-all.sh --status   # 看进程状态与 healthz
bash scripts/start-all.sh --restart  # 重启全部
bash scripts/start-all.sh --stop     # 停止全部
```

**成本看板**（可选，独立进程，不占 7864）：

```bash
python3 scripts/cost_report.py --serve          # 起在 127.0.0.1:7866
python3 scripts/cost_report.py --port 7867      # 换端口
python3 scripts/cost_report.py                  # 或者只看终端表格
```

Windows 开机自启：`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\trae-pool-gateway.vbs`
（登录后调用 `wsl.exe -e bash .../scripts/start-all.sh`，约 15 秒可用）

WSL 的 localhost 转发偶尔失效（Windows 访问 `localhost:7864` 返回 000）：`wsl --shutdown` 后重新触发启动项即可。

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
