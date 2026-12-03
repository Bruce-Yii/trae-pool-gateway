# panel-proxy.py 退役计划

> 2026-12-04。状态：**已收缩，未删除**。本文说明它现在还剩什么职责、哪些已被源码补丁替代、删除前要做什么。

## 一句话

`panel-proxy.py` 原本是个 731 行的 HTTP 中间层，靠**注入 288 行 JS + 改写 3 个 API** 把面板的积分显示成元。
源码级补丁（`scripts/build-patched.sh`）现在能直接改上游 `app.js` 和 `panel.go`，那部分职责已经不需要它了。
**现在它只剩两件事**：`/cost` 看板、面板免登录。

## 它原来做什么（逐项）

原文件 731 行，职责可拆成 7 项。逐项给出「现在由谁负责」：

| # | 原来做什么 | 实现方式 | 现在由谁负责 | 状态 |
|---|---|---|---|---|
| 1 | 把面板额度列从「积分」改成「元」 | 注入 JS 覆盖 `fmtCredits` + `fixSum` 改 `#sCredits` | **源码补丁**：`app.js` 的 `credCell()` 元分支 + `fmtYuan()` | ✅ 已替代 |
| 2 | 把 `/panel/api/overview` 的 `credits` 改写成元 | `_rewrite_panel_api()` + `CREDIT_TO_YUAN = 0.08` | **源码补丁**：`panel.go` 的 `accountRow.CreditsYuan`（后端算好） | ✅ 已替代 |
| 3 | 把 `/panel/api/usage` 的 `credits` 改写成元 | 同上，20 处换算点 | **源码补丁**：`usage.go` 的 `Agg.Yuan`（按桶累加） | ✅ 已替代 |
| 4 | 把 `/panel/api/packages` 的 `remain`/`size` 改成元 | `data.get('items')`（**取错键，一直没生效**） | **不再需要**：额度构成页按积分显示是正确的（那是积分包） | ✅ 已删除 |
| 5 | 改文案：积分→额度、估算积分→估算费用 | `fixLabels()` + `TEXT_MAP` 14 条 | **源码补丁**：直接改 `app.js` 与 `index.html` 的表头文字 | ✅ 已替代 |
| 6 | 隐藏额度列/额度到期提醒/额度构成页 | `purgeQuota()` 7 个步骤 | **不再需要**：源码补丁显示元，不需要藏 | ✅ 已删除 |
| 7 | 模型页「倍率」列改官方单价 | `fixModelRate()` + 前端价格表 25 条 | **未替代**（低优先级）：见下 | ⚠️ 已删除，功能回退 |

### 第 7 项为什么直接删了

「倍率」列显示的是上游 `credit_rate`（积分倍率）。企业网关不返回该字段，所以全是 `—`。

原来用前端价格表补，但那需要**第三份价格表**（JS 一份、PY 两份），正是审计里
「`qwen4-max` JS 有价、PY 无价」漂移的来源。删掉它，让这一列保持 `—`（= 上游没给，不编数）
比维护第三份价格表更诚实。**如果以后要恢复**：走源码补丁，在 `panel.go` 的 models 响应里
加一个 `price_yuan` 字段，复用 `internal/usage` 的 `officialPricesCNY`，不要再写前端价格表。

## 它现在还剩什么

| 职责 | 为什么保留 | 能否也移到源码补丁 |
|---|---|---|
| `/cost` 看板 | 独立页面，读网关 `/panel/api/usage`，不进面板 | 不能直接：上游没有 `/cost` 路由，加路由要改 `panel.go` 的 mux。**但可以**——见下方步骤 |
| 面板免登录 | 把 `api_key` 注入 `localStorage`，用户不用手输 | 能：改 `app.js` 的 `storedKey()`，但会把 key 写进**二进制**（`go:embed`），比写在 `config/config.json` 更难轮换。**建议保留在代理层** |

### 关于免登录的一个已知取舍

免登录需要把 `api_key` 送到浏览器。现在由代理在运行时从 `config/config.json` 读，
所以**换 key 不用重编译**。

如果移到源码补丁（写进 `app.js`），key 就固化在二进制里：换 key 要重新构建。
审计 P0-2 提过「未鉴权即可从 7865/7866 拿到 api_key」——但用户已明确否决给本地回环端口加鉴权
（`WORK-LEDGER.md` N-07：「为什么要加鉴权，这是我电脑本地端口的」），
所以这是**已知且接受的边界**，不是缺陷。

## 删除步骤

前置条件：`bash work/bill-refactor/acceptance.sh` 全绿，且面板实测显示元。

### 阶段 1：让 `/cost` 不再依赖独立进程（可跳过）

如果想让面板一个地址看全（用户的原始诉求「不应该丢进去吗」）：

1. 在 `panel.go` 的 `New()` 里加路由：
   ```go
   p.mux.HandleFunc("GET /cost", p.costPage)
   p.mux.HandleFunc("GET /cost/api", p.costAPI)
   ```
2. 两个 handler 复用 `internal/usage` 的 `Snapshot()`，按 `officialPricesCNY` 算钱。
   **不要**再引 `cost_report.py`——那是 Python，Go 侧要用同一张表的 Go 版
   （`EstimateYuan` 已经在 `pricing.go` 里了）。
3. `cost_report.py` 保留为**终端/离线对账工具**，不再是运行时依赖。

做完这一步，`/cost` 由上游二进制直接提供，代理不再需要。

### 阶段 2：删代理进程

1. **改 `scripts/start-all.sh`**
   - `status()` 里删 `panel(7866)` 三行
   - `stop_all()` 里删 `pkill -f 'scripts/panel-proxy.py'`
   - `--restart-panel` 整个分支删掉
   - 启动段删掉「面板代理：7866」整块

2. **改 `scripts/tenant-shim.py`**
   - `PANEL_HOST` / `PANEL_PORT` 两个常量删掉
   - `_forward_to_panel()` 整个方法删掉
   - `do_GET` / `do_HEAD` 里 `if p.startswith("/panel") or p.startswith("/cost")` 两个分支删掉
     （直接 `_relay` 到 7864）

3. **改 `scripts/install.sh`**
   - `PANEL_PORT` 变量与相关 systemd 单元/日志路径删掉

4. **改 `scripts/healthcheck.sh`**
   - 7866 的健康检查删掉

5. **改 `docs/`**：`PROJECT.md` 的架构图、`07-local-operation.md`、`11-troubleshooting.md`、
   `02a/02b/02c` 里提到 7866 的地方

6. **删文件**：`scripts/panel-proxy.py`、`data/panel-proxy.log`（运行时）

7. **验**：
   ```bash
   bash work/bill-refactor/acceptance.sh
   grep -rn "7866\|panel-proxy" scripts/ docs/ deploy/   # 应为空
   bash tests/scenarios.sh
   ```

### 阶段 3：验收（Windows 侧，不是 WSL 内部）

按 `AGENTS.md` 第 13 条，服务端改动必须从 Windows 侧验：

```powershell
foreach ($p in @(7864, 7865)) {
  (Invoke-WebRequest "http://127.0.0.1:$p/healthz" -TimeoutSec 8 -UseBasicParsing).StatusCode
}
(Invoke-WebRequest "http://127.0.0.1:7865/panel/" -TimeoutSec 8 -UseBasicParsing).StatusCode
```

期望：`200 / 200 / 200`，且面板额度列显示 `¥X.XX / ¥40.00`。

## 为什么不现在直接删

三个原因：

1. **`/cost` 还没搬进面板**。直接删会丢掉这个功能（用户明确要过「一个地址看全」）。
2. **免登录只能留在代理层**（理由见上：换 key 不用重编译）。
3. **现在删掉就无法回滚验证**。上游 `app.js` 的补丁没在真机跑过（这台机器没有 Go，
   不能 `go build`）。先让代理跑着，等补丁二进制实测通过再删。

## 保留期间的红线

代理**不许**再做任何金额换算。计费唯一实现是 `scripts/cost_report.py`，
金额在后端由源码补丁算好（`credits_yuan`）。代理只转发。

`bash work/bill-refactor/acceptance.sh` 第 2、3 条会拦住「又加了一份价格表/公式」。
