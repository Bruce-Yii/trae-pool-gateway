# 策略覆盖层：在上游 config.example.json 之上打补丁。
# 用法：jq --arg api_key "$KEY" -f config/policy.jq upstream-config.json > config/config.json
#
# 设计原则（把上游当 SDK）：
#   1. 不复制上游 schema —— 以上游发布的 config.example.json 为唯一真相，
#      上游新增字段自动带过来，我们只覆盖策略相关的几个 key。
#   2. 要覆盖的 key 必须在上游存在；不存在就报错，而不是悄悄新增一个死配置。
#      这样上游改字段名时 install 会立刻失败，而不是"看起来跑起来了但策略没生效"。

def req($p):
  if getpath($p) == null
  then error("上游配置缺少字段 \($p | join("."))，可能 schema 变了。先跑 scripts/upstream-sync.sh")
  else . end;

def setv($p; $v): req($p) | setpath($p; $v);

# 本仓**自有**的扩展字段（app/tw2api 不认识，只给我们自己的脚本读）。
#
# 为什么不能复用 setv：setv 的语义是「覆盖上游 config.example.json 里已有的字段，
# 上游删了就报错」。而下面这个 model_suspects 上游永远不会有 —— 用 setv 会让
# install.sh 直接 die，等于自己把安装流程搞死。
#
# 为什么又值得加（而不是"死配置"）：读它的不是网关，是
#   scripts/pool-guard.sh          → 可疑模型还在可调用列表里就 warn
#   scripts/healthcheck.sh --models → 只测这几个已知可疑的模型
#   scripts/model-identity-check.py → 身份自检的目标名单
# 三个读者都在仓库里、都写了断言，所以它不是没人读的字段。
#
# ⚠ 已知边界：app/tw2api 的 Config 结构体没有这个字段，所以
#   ① 网关加载时会忽略它（Go 默认忽略未知 JSON 键，不会报错）
#   ② **面板保存配置会把它整个丢掉**（cmd/server/config.go 的 SaveFile 按结构体
#      Marshal，未知键不落盘）。丢了就跑 scripts/apply-policy.sh 补回来。
#     这是「策略层字段」的固有代价，不是 bug —— 策略本来就不该由面板托管。
def setx($p; $v): setpath($p; $v);

# setreal —— 上游**真实消费**、但 config.example.json 里没列出的字段。
#
# 为什么不能用 setv：setv 要求字段出现在 config.example.json 里（那是它的设计目的 ——
# 上游改字段名时 install 当场失败）。但上游的 example 文件并不完整：
# v2026.11.25.1753 的 config.example.json 顶层只有 listen/api_key/auth_dir/state_file/
# default_model/cooldown/schedule/upstream/pool/session_sticky/prompt —— **没有 logging 段**。
# 而 logging.* 在 Go 侧是真实存在的（下面每个字段都给了行号，可复核）：
#
#   cmd/server/config.go:132-137   Config.Logging 结构体（5 个 json tag）
#   cmd/server/config.go:196-197   Default() 里的默认值
#   cmd/server/config.go:451-456   normalize() 里 <=0 时回落默认
#   cmd/server/main.go:153-155     reqlog.Config{Enabled, RetentionDays, MaxBytes} 从这里取
#   cmd/server/main.go:158-161     开了会打「[reqlog] 请求归档 …」日志
#
# 所以这不是「编一个死配置」：网关真的读它。用 setx 会让读者以为没人消费，
# 用 setv 会让 install 直接 die（字段不在 example 里）。第三种写法才如实。
#
# **代价（必须记住）**：这一族字段失去了 setv 的「上游改名就报错」保护。
# 升级上游后请手工核一次（一条命令）：
#   grep -c 'RequestArchiveEnabled\|RequestArchiveMaxMB\|RequestArchiveRetentionDays' \
#     work/upstream-src/cmd/server/config.go
# 期望 ≥ 6。若变成 0，说明字段改名了，这个策略块已静默失效，要跟着改。
def setreal($p; $v): setpath($p; $v);

# ── 可疑模型清单（AGENTS.md 第 19 条「模型名 ≠ 实际跑的模型」）──────────────
# 依据全部是实测，不是推测。detected_at 是**第一次测出来**的日期。
#
# glm-5.4：
#   · 2026-12-05 问「你是什么模型？只回答模型名称，不要解释。」→ 3/3 次答「豆包」
#     （对照组 glm-5.3 3/3 答「GLM」，DeepSeek 答「DeepSeek」→ 不是问法的问题）
#   · 26 号账号官方账单：197 条记在 Doubao-Seed-Evolving 名下 ¥32.6419；
#     同时间窗网关日志 196 条 glm-5.4-max，token 逐条相等（195/196，时间差 0-1 秒）
#   · 金额：官方 ¥32.6419 ≈ 豆包价 ¥32.6385；按 GLM 价算则是 ¥52.05（差 60%）
#   · 待验证：**IDE 直连**（不经本网关）是否也是豆包。本清单只覆盖网关这条路，
#     没有证据说 TRAE 对 IDE 也这样路由，不要拿它当「glm-5.4 这个模型坏了」的结论。
#
# minimax-m4（注意：与最初的口头结论不同，实测更复杂）：
#   · 2026-12-04T04 那小时：请求 136 / 失败 135 / 成功 1（不是「136 次全失败」）。
#     唯一成功的那次是 440287488 号，pt=50 ct=17。逐号看 9 个号全 0 成功、
#     1 个号 15/16 失败 —— 是**账号面普遍失败**，不是个别号的问题。
#     同小时对照：DeepSeek-V4.1-Flash-1017 成功率 99%（722 次），所以不是整池挂了。
#   · 2026-12-05 复测：3/3 次 200 成功，但**自称「豆包」**（与 glm-5.4 同一症状）。
#     即「失败」这一面今天不再复现，但「路由到豆包」这一面复现了。
#   · 失败那 135 次的错误码取不到：data/tw2api.log 从 2026-12-04 08:20 才开始记，
#     04 点那段没有日志；data/usage.json 只存计数不存错误码。**不许编原因。**

# 鉴权：install.sh 生成后注入
setv(["api_key"]; $api_key)

# 监听：上游默认 ":7864"（等于 0.0.0.0，全网卡可达）。
# 本方案要求只绑回环，公网打不到；对外访问一律走 tailscale。
| setv(["listen"]; "127.0.0.1:" + ($port // "7864"))

# 签到：必须关。依据 TraeWorkAssistant #190 —— BLOCKED 集中在签到链路，
# 且签到是设备维度，同机多号必然顶掉。
| setv(["schedule", "checkin_enabled"]; false)

# 保活：必须关。
# 企业号的 refreshToken 绑设备，网关侧 refresh 必然 401（session_dead），
# 上游对 session_dead 计数，累计 3 次直接把号 disabled（丢出池子）。
# 2026-12-04 实测：10 个号各累计到 1，再保活 2 轮全池全灭。
# token 有效期内直接跑即可，过期就重新登录。
| setv(["schedule", "keepalive_enabled"]; false)
| setv(["schedule", "keepalive_hours"]; [4])

# 余额刷新放慢，减少上游请求密度
| setv(["schedule", "balance_refresh_enabled"]; true)
| setv(["schedule", "balance_refresh_minutes"]; 15)

# 池：低并发 + 早熔断。依据 #206 —— 一个模型的 429 会被记成账号级冷却
| setv(["pool", "max_in_flight"]; 2)
| setv(["pool", "breaker_threshold"]; 2)
| setv(["pool", "breaker_cooldown"]; "30m")
| setv(["pool", "breaker_cooldown_max"]; "4h")
| setv(["pool", "degrade_threshold"]; 3)

# 限流冷却：命中就停久一点，不做快速换号重试
| setv(["cooldown", "soft_rate"]; "60s")
| setv(["cooldown", "soft_rate_max"]; "2h")

# 会话粘性短一点，避免单个号被长会话吃满
| setv(["session_sticky", "ttl"]; "1h")

# 企业租户网关：缓存池只在这个入口分配（实测 99.9%），消费端 api5-normal 恒 0%。
# 依据：2026-12-03 实测，同一账号同一 body：
#   消费端 cache_read=0；
#   企业端（console.enterprise.trae.cn）第二次 cache_read=28032/28044=99.9%，扣费 0.7855 -> 0.0835。
# host_discovery 必须关，否则 TNC 自动发现会把基址改回消费端。
| setv(["upstream", "agent_host"]; "https://console.enterprise.trae.cn")
| setv(["upstream", "host_discovery"]; false)

# ── 请求记录落盘（P-10，2026-12-05 开）────────────────────────────────────
#
# 现状：启动日志一直是
#   [reqlog] 请求记录仅存内存（最近 100 条）；开启 logging.request_archive_enabled 可跨重启保留
# 后果：重启后查不到历史请求，排障只能翻 data/tw2api.log 的文本行 —— 而那是自由文本，
# 没有 request id / token / 耗时 的结构化字段。
#
# **开之前先审了「会不会无限增长」，结论：不会。** 三道闸都在上游源码里（可复核）：
#
#   ① 总量上限  internal/reqlog/reqlog.go:519-520
#        if it.path != w.path && (it.mtime.Before(cutoff) || total > w.cfg.MaxBytes) {
#            if err := os.Remove(it.path); err == nil { total -= it.size }
#      → 超过 MaxBytes 就删最老的；同时按 RetentionDays 删过期。
#   ② 每分钟执行  reqlog.go:323/331   ticker := time.NewTicker(time.Second) → w.prune()
#   ③ 单文件上限  reqlog.go:27/146/364  defaultFileMax = 16MB，写满就换分片，
#      不会出现一个巨大文件。
#   ④ 队列满不阻塞  reqlog.go:307-317  enqueue 走 select/default，满了只 dropped.Add(1)，
#      **不会让日志写盘拖慢模型请求**。
#
# 上限 = 64MB（request_archive_max_mb），保留 7 天，两者取先到者。
# 我们只写请求元数据（模型/账号标签/token/耗时/来源），不写提示词和响应正文。
#
# 为什么显式写满 4 个字段而不是只开开关：默认值在 Go 里（7 天 / 64MB），
# 但「默认值」和「策略」是两件事 —— 上游改默认值时我们不该被动跟着变。
# 显式写死，改的时候必须在 diff 里显形。
#
# 代价：data/requests/ 会开始长文件（最多 64MB）。它已在 .gitignore 的 data/ 下，不会入库。
# 注意：归档段**改了要重启**才生效（cmd/server/config.go:594-598 的 RestartFields 会如实提示）。
| setreal(["logging", "request_archive_enabled"]; true)
| setreal(["logging", "request_archive_retention_days"]; 7)
| setreal(["logging", "request_archive_max_mb"]; 64)
# 目录留空 = 自动用 state_file 同级的 requests/（= data/requests）。
# 不写死路径，这样改 state_file 时归档跟着搬，不会分叉到两个地方。
| setreal(["logging", "request_archive_dir"]; "")

# 可疑模型清单（读它的全是本仓脚本，见 setx 的注释）
#
# 语义：**需要持续监控的模型** —— 不是「坏模型黑名单」。
# 一个模型进这份清单有两个原因之一：
#   ① 曾被证实错路由（现已修复，留着防 TRAE 再改路由）
#   ② 自报身份不稳定（模型自我认知训练不足，非路由问题）
# 所以「在清单里」不等于「不能用」，`pool-guard` 的 warn 语义是
# 「这东西还能被调到，调用它要自己知道」。
#
# 这两个模型在 2026-12-05 的实际状态（依据见 docs/PROBLEMS-2026-12-05.md 三之五 / 三之八）：
#   glm-5.4     R35 修好路由（根因是 FetchModels 漏拉 4 个 function 面），
#               官方账单记 GLM-5.4、金额按 8/28/2 与账单逐位吻合 → **已修复**
#   minimax-m4  同上，官方账单记 MiniMax-M4 → **已修复**
#   两者都保留在清单里，是因为 TRAE 随时可能再改路由，
#   而 `healthcheck.sh --models` 靠这份清单决定自检目标。
| setx(["model_suspects"]; {
    "glm-5.4": {
      "status": "fixed",
      "actual": "GLM-5.4",
      "reason": "曾被 TRAE 路由到 Doubao-Seed-Evolving（2026-12-05 之前）。根因在我们自己的 FetchModels 只拉 solo_work_lite / solo_coder 两个面，这三个模型只在另外四个面（chat_v3 / builder_v3 / solo_agent / solo_agent_remote）→ 被误判 PickOnly → 删 config_name → TRAE 回落豆包。R35 补拉四个面后修复，官方账单记 GLM-5.4、金额按 8/28/2 逐位吻合。修复前那 788 次调用已在数据层改名为 Doubao-Seed-Evolving。",
      "detected_at": "2026-12-05",
      "fixed_at": "2026-12-05",
      "confirmed_by": "官方账单记名 GLM-5.4 + 金额 43×8+426×28=¥0.012272 与账单 ¥0.0123 吻合（11139 号，2026-12-05 08:05~08:06）"
    },
    "minimax-m4": {
      "status": "fixed",
      "actual": "MiniMax-M4",
      "reason": "同 glm-5.4 的根因（R35 修好）。2026-12-04T04 那小时 136 次请求失败 135 次、成功 1 次（不是「全失败」）；修复后官方账单记 MiniMax-M4。模型自报身份仍不稳定（自称过 M3-Pro / Gemini 4 Carbon / M4-Pro），但那批「错报」横跨多个正常模型，属自我认知训练不足，不是路由错 —— 唯一可靠证据是账单记名。",
      "detected_at": "2026-12-05",
      "fixed_at": "2026-12-05",
      "confirmed_by": "官方账单记名 MiniMax-M4（11139 号 2026-12-05 07:51~07:56，6 条 token 逐条相等）"
    }
  })
