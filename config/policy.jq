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

# 可疑模型清单（读它的全是本仓脚本，见 setx 的注释）
| setx(["model_suspects"]; {
    "glm-5.4": {
      "actual": "Doubao-Seed-Evolving",
      "reason": "TRAE 服务端把 glm-5.4__max 路由到豆包（2026-12-05 实测：问「你是什么模型」3/3 次答「豆包」，对照组 glm-5.3 答「GLM」）。账单侧同样按 Doubao-Seed-Evolving 记名、按 6/30/1.2 计费。待验证：IDE 直连是否也是豆包。",
      "detected_at": "2026-12-05"
    },
    "minimax-m4": {
      "actual": "豆包（自称，具体型号未确认）",
      "reason": "2026-12-04T04 小时请求 136 次、失败 135 次、成功 1 次（不是「全失败」）；同小时 DeepSeek 成功率 99%，故非整池故障。2026-12-05 复测 3/3 次 200 但自称「豆包」——失败面未复现，路由到豆包这一面复现。失败那 135 次的错误码已不可考（日志 12-04 08:20 才开始记录）。",
      "detected_at": "2026-12-05"
    }
  })
