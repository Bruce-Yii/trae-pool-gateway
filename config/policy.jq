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