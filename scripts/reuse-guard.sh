#!/usr/bin/env bash
# 复用守卫：把"不重造上游"做成可执行、可审计、不可静默绕过的检查。
#
# 十条规则，每条对应一种真实偷懒方式：
#   1 配置副本        → 抄一份 schema
#   2 协议端点        → 自己实现了协议调用
#   3 compose 公网    → 面板暴露或本地 build
#   4 自解析观测      → 重写上游面板的日志/用量
#   5 latest          → 假钉扎
#   6 凭证入库        → auths/data 进 git
#   7 实现语言        → 仓库里出现 .py/.go/.ts/.rs，等于开始自研
#   8 外呼白名单      → 脚本偷偷连别的服务
#   9 镜像 digest     → tag 可被重指，部署后必须钉 digest
#  10 守卫自校验      → 改守卫/策略必须显式重建 upstream.lock
#
# 退出码：0 合规 / 1 违规
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

FAIL=0
ok()  { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn(){ printf '  \033[1;33m!\033[0m %s\n' "$*"; }
hdr() { printf '\n\033[1m%s\033[0m\n' "$*"; }

SELF="scripts/reuse-guard.sh"

# 哈希工具：Linux 常见 sha256sum，macOS 只有 shasum（没有 sha256sum）。
# 守卫必须两边都能算，否则在 darwin/精简环境上第 9、10 条会静默跳过 —— 跳过等于没检查。
file_sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# 所有规则都基于 `git ls-files` / `git grep`。没有 .git 时它们会静默返回空，
# 于是 10 条全部"通过"——这是最危险的假阳性（tar 分发、CI checkout 出错都会命中）。
#
# 但要区分两种「没有 .git」：
#   ① 真的丢了仓库（tar 分发、checkout 失败）→ 必须失败，否则等于没守卫
#   ② 场景矩阵的沙箱（tar 复制的临时副本）→ 本来就该没有 .git，不能因此拒绝
# 判据：沙箱会用 REUSE_GUARD_SANDBOX=1 显式声明。这是「我知道我在跑副本」，
# 不是「我为了让检查通过而关掉它」——两者语义完全不同，后者仍是禁止的
# （AGENTS.md 第 8 条）。
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  if [ "${REUSE_GUARD_SANDBOX:-0}" = "1" ]; then
    warn "沙箱模式（REUSE_GUARD_SANDBOX=1）：没有 .git，跳过所有基于 git 的规则"
    printf '\033[1;33m复用纪律：沙箱模式，git 规则未执行\033[0m\n'
    exit 0
  fi
  bad "当前目录不是 git 仓库 —— 守卫的 10 条规则全部无法执行"
  printf '      如果这是场景矩阵的沙箱，设 REUSE_GUARD_SANDBOX=1 显式声明\n'
  printf '\033[1;31m复用纪律不通过\033[0m —— 缺 .git，不是合规\n'
  exit 1
fi

hdr "1. 不允许提交上游配置副本"
# 原来只查 `^config/.*\.json$`，把副本放到仓库根 / docs / deploy / app 都能绕过。
# 例外：tests/fixtures/ 是测试夹具，本来就该有各种形状的配置。
# src/ 是**引入的完整源码**（2026-12-10 起代码就在本仓库），它自带的
# config.example.json 是源码模板，不是「我们的运行时配置副本」。
# 运行时配置仍然只由 install.sh 生成，规则对 config/ 目录继续生效。
copies="$(git ls-files 2>/dev/null | grep -E '(^|/)config[^/]*\.json$' \
          | grep -vE '^tests/fixtures/|^src/' || true)"
if [ -n "$copies" ]; then
  bad "仓库里出现 JSON 配置副本（运行时配置只能由 install.sh 生成）："
  printf '%s\n' "$copies" | sed 's/^/      /'
else
  ok "仓库里没有 config*.json 副本"
fi
if git ls-files 2>/dev/null | grep -qE '\.template$'; then
  bad "仓库里还有 .template 配置副本"
else
  ok "没有 .template 配置副本"
fi

hdr "2. 不允许自研 Trae 协议层"
# 强特征：出现即等于实现了协议调用。
# 弱特征（llm_utils_chat 这类服务名）只在「带路径或带引号」时才算实现，
# 否则会把解释「为什么必须补 session_id」的 docstring 也判违规。
PATTERN='passport/web|cloudide/api/v3|trae-api-cn|api\.trae\.cn'
WEAK='/api/agent/v3/(llm_raw_chat|llm_utils_chat|create_agent_task)|"(llm_raw_chat|llm_utils_chat|create_agent_task|ExchangeToken)"|'"'"'(llm_raw_chat|llm_utils_chat|create_agent_task|ExchangeToken)'"'"''
# 原来只扫 `scripts config`，把协议实现放仓库根或 docs 就绕过了。
# 现在扫全部 tracked 文件，只排除文档、work/ 与本守卫自己。
SCAN=(git grep -nE -- . ':!docs' ':!work' ':!*.md')
hits="$( { "${SCAN[@]}" "$PATTERN" 2>/dev/null; "${SCAN[@]}" "$WEAK" 2>/dev/null; } \
        | sort -u | grep -v "^${SELF}:" \
        | awk -F: '{ body=$0; sub(/^[^:]*:[0-9]+:/, "", body); if (body !~ /^[[:space:]]*(#|\/\/|\*)/) print }' \
        || true)"
if [ -n "$hits" ]; then
  bad "脚本/配置里出现 Trae 协议端点："
  printf '%s\n' "$hits" | sed 's/^/      /'
else
  ok "脚本不含协议端点"
fi

hdr "3. 部署单元必须是 systemd，且不引入第二套编排"
UNIT="deploy/trae-pool-gateway.service"
if [ -f "$UNIT" ]; then
  grep -qE '^ExecStart=.*app/tw2api.*-config' "$UNIT" && ok "ExecStart 指向上游二进制" || bad "ExecStart 没指向 app/tw2api"
  grep -qE '^Restart=always' "$UNIT" && ok "自动重启" || bad "缺 Restart=always"
  grep -qE '^ProtectSystem=strict' "$UNIT" && ok "文件系统保护" || warn "建议加 ProtectSystem=strict"
  grep -qE '0\.0\.0\.0' "$UNIT" && bad "unit 里有 0.0.0.0" || ok "unit 不含公网绑定"
else
  bad "缺少 $UNIT"
fi
# 原来只查 docker-compose.yml 一个文件名，compose.yaml / .yaml / override 都能绕过。
# src/ 里的 compose/Dockerfile 是引入源码自带的，我们不用它（部署走 systemd）。
# 规则只约束**我们自己维护的**部署文件。
compose_files="$(git ls-files 2>/dev/null | grep -iE '(^|/)(docker-)?compose([.\-][^/]*)?\.ya?ml$' | grep -v '^src/' || true)"
if [ -n "$compose_files" ]; then
  bad "出现容器编排文件 —— 已验证可用路径是二进制+systemd，不要维护两套部署："
  printf '%s\n' "$compose_files" | sed 's/^/      /'
else
  ok "没有第二套容器编排"
fi
if git ls-files 2>/dev/null | grep -E '^Dockerfile$|/Dockerfile$' | grep -qv '^src/'; then
  bad "出现 Dockerfile —— 同上"
else
  ok "没有 Dockerfile"
fi

hdr "4. 不自己解析上游的日志/用量/账号状态"
if grep -qE "grep -[a-zA-Z]* .*(429|403|BLOCKED)" scripts/healthcheck.sh 2>/dev/null; then
  bad "healthcheck.sh 还在解析日志风控码"
else
  ok "healthcheck 不解析上游日志"
fi
if grep -qE "jq .*(balance|quota|usage)" scripts/healthcheck.sh 2>/dev/null; then
  bad "healthcheck.sh 在解析余额/用量"
else
  ok "healthcheck 不解析余额/用量"
fi

hdr "5. 上游版本必须钉扎"
if grep -qE '^TW2API_VERSION=latest' .env.example 2>/dev/null; then
  bad ".env.example 仍是 latest"
elif grep -qE '^TW2API_VERSION=' .env.example 2>/dev/null; then
  V="$(grep -E '^TW2API_VERSION=' .env.example | cut -d= -f2)"
  ok "版本已钉扎：$V"
  if [ -f upstream.lock ]; then
    # 守卫只用 coreutils：不依赖 jq（Windows Git Bash 上通常没有 jq）
    locktag="$(sed -n 's/.*"tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
    [ "$locktag" = "$V" ] && ok "与锁里的版本一致" || bad "版本与 upstream.lock 不一致（锁=$locktag 仓库=$V）"
  fi
else
  bad ".env.example 缺少 TW2API_VERSION"
fi

hdr "6. 凭证与运行态不得入库"
if tracked="$(git ls-files 2>/dev/null | grep -E '^(auths|data|backups|app)/' || true)"; [ -n "$tracked" ]; then
  bad "凭证/运行态被 git 跟踪："
  printf '%s\n' "$tracked" | sed 's/^/      /'
else
  ok "auths/ data/ backups/ 未被跟踪"
fi

hdr "7. 仓库内不得出现实现语言（只允许胶水层）"
# .js：只允许 scripts/batch-login.js 和 relogin-due.js 这两个「浏览器自动化胶水」。
# 它们不实现任何业务逻辑，只是驱动 Playwright 填表单 + 收 token。
# 论证见 docs/04-risk.md「为什么允许 .js」。不是「开始用 JS 写网关」。
#
# .ps1：只允许 scripts/win/ 下的「Windows 进程生命周期胶水」
# （start/stop/watchdog/switch/rollback）。**不是无脑放开 .ps1** —— 限定目录，
# 这样有人往仓库根丢一个 PowerShell 实现仍然会被拦。
#
# 为什么必须允许：2026-12-06 做 Windows 原生版（根治 wslrelay 端口转发卡死），
# 而 Windows 没有 /bin/bash，进程管理只能用 PowerShell。
# 论证见 docs/04-risk.md「2026-12-06 放宽：允许 scripts/win/*.ps1」。
ALLOWED_RE='\.(sh|py|jq|ya?ml|md|json|lock|example|service|js)$|^scripts/win/[^/]+\.ps1$|(^|/)\.gitignore$|(^|/)\.gitattributes$|^scripts/hooks/[^/]+$'
# src/ 是引入的完整 Go + 前端源码（165 个 .go + app.js/index.html），
# 按「胶水层」规则去查它没有意义 —— 它不是胶水，是项目实现本身。
# 规则仍然约束 src/ 之外的一切（防止有人往仓库根丢实现）。
violations="$(git ls-files 2>/dev/null | grep -vE "$ALLOWED_RE" | grep -v '^src/' || true)"
if [ -n "$violations" ]; then
  bad "出现非胶水文件（等于开始自研实现）："
  printf '%s\n' "$violations" | sed 's/^/      /'
else
  ok "只有 shell / jq / yaml / md / json"
fi

hdr "8. 外呼地址必须命中白名单"
# go.dev：下载 Go 工具链（scripts/build-patched.sh 从源码构建用）。
# 论证见 docs/04-risk.md「为什么允许 go.dev」：上游二进制默认把失败请求的 token
# 也算进台账（金额偏高 +24.6%），必须在源码层修，而修就要 Go 工具链。
# api.trae.cn：batch-login.js 写进 auths 的 apiHost 字段（不是脚本自己外呼，
# 是给网关用的上游基址）。守卫按文本扫，分不清「写进配置」和「真的去连」。
#
# api5-normal.mchost.guru / trae-api-cn.mchost.guru：TRAE 官方 agent 网关
# （constants.go 的 AgentHost / RefererBaseCN），网关本体一直在连。
# scripts/probe-accounts.py 直连它逐号验证号还能不能用 —— 详见 docs/04-risk.md
# 「2026-12-05 白名单补两条」。这两个域名之前没被扫到，是因为常量在
# work/upstream-src（守卫排除该目录），不是新增依赖。
ALLOWED_HOSTS='^(raw\.githubusercontent\.com|github\.com|api\.github\.com|ghcr\.io|tailscale\.com|get\.docker\.com|127\.0\.0\.1|localhost|console\.enterprise\.trae\.cn|api\.trae\.cn|api5-normal\.mchost\.guru|trae-api-cn\.mchost\.guru|www\.apple\.com|go\.dev)$'
# 原来只扫 `scripts config`，.github/workflows 或仓库根的外呼都能绕过。
# src/ 里是引入源码，自带各种 API 地址（TRAE 各区域端点、示例配置等）。
# 那些不是「我们脚本的外呼」，是源码本身的常量。规则只扫我们自己的脚本。
urls="$(git grep -hoE 'https?://[A-Za-z0-9._:-]+' -- . ':!docs' ':!work' ':!*.md' ':!src' 2>/dev/null \
        | grep -v "^${SELF}" | sed -E 's#^https?://##' | cut -d: -f1 | cut -d/ -f1 | sort -u || true)"
offenders="$(printf '%s\n' "$urls" | grep -vE "$ALLOWED_HOSTS" | grep -v '^$' || true)"
if [ -n "$offenders" ]; then
  bad "脚本里出现白名单外的外呼地址："
  printf '%s\n' "$offenders" | sed 's/^/      /'
else
  ok "外呼只有上游/镜像/组网/安装源"
fi

hdr "9. 二进制哈希必须钉在锁里，且安装结果与锁一致"
# 只用 coreutils：sed 提取，不依赖 jq
lock_hash() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" upstream.lock | head -1; }
if [ ! -f upstream.lock ]; then
  bad "缺少 upstream.lock"
else
  miss=""
  for k in linux-amd64 linux-arm64; do
    [ -n "$(lock_hash "$k")" ] || miss="$miss $k"
  done
  [ -z "$miss" ] && ok "锁里有 amd64/arm64 二进制哈希" || bad "锁里缺哈希：$miss"

  # 关键：必须**直接哈希磁盘上的 app/tw2api**，不能只信 data/installed.json。
  # install.sh 会无条件下载官方 release 覆盖补丁版，然后把 release 哈希写进 installed.json，
  # 只信那个文件的话，磁盘上是「没有 PTErr 补丁的官方版」也会判绿。
  if [ ! -x app/tw2api ]; then
    bad "缺少 app/tw2api —— 二进制是必需产物，不存在不等于合法"
  else
    # macOS 没有 sha256sum（只有 shasum），用 file_sha 兜底：否则 actual 恒为空 → 永远 ✗
    actual="$(file_sha app/tw2api 2>/dev/null)"

    # 平台判定：上游只发 linux/windows 产物。darwin 上装的一定是源码构建，判据完全不同。
    OS_NAME="$(uname -s 2>/dev/null | tr '[:upper:]' '[:lower:]')"
    lock_tag="$(sed -n 's/.*"tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"

    # 情形一：源码级构建（有 sourceBuild 声明）
    src_hash="$(sed -n 's/.*"builtSha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
    src_tag="$(sed -n 's/.*"baseTag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"

    # 情形二：官方 release（有 installed.json）
    rel_hash=""
    if [ -f data/installed.json ]; then
      rel_hash="$(sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' data/installed.json | head -1)"
    fi

    if [ "$OS_NAME" = "darwin" ]; then
      # darwin 上 sourceBuild.builtSha256 是 Linux 补丁构建的哈希，跨平台不可比
      # （同一份源码在不同 Go 版本/架构上编出的二进制本来就不同；钉一个本机算出来的
      #  哈希等于自欺）。所以 darwin 钉三件真能核对的事：
      #   ① 锁显式声明 sourceBuild 且 baseTag == tag（不是悄悄本机乱编）
      #   ② 装的是源码构建，构建版本 == 锁的 tag
      #   ③ 磁盘二进制 == 构建记录（防装完被替换）
      isrc="$(sed -n 's/.*"source"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' data/installed.json 2>/dev/null | head -1)"
      iv="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' data/installed.json 2>/dev/null | head -1)"
      if [ "$isrc" != "git" ]; then
        bad "darwin 上装的不是源码构建（data/installed.json 没有 source=git）—— 无从与锁对账"
      elif [ -z "$src_tag" ] || [ "$src_tag" != "$lock_tag" ]; then
        bad "锁没声明 sourceBuild（baseTag=${src_tag:-空} ≠ tag=$lock_tag）：源码构建必须先声明再装"
      elif [ "$iv" != "$lock_tag" ]; then
        bad "构建源版本与锁不一致（installed=${iv:-空} 锁=$lock_tag）"
      elif [ -n "$rel_hash" ] && [ "$actual" = "$rel_hash" ]; then
        ok "源码构建产物与构建记录一致（tag=$iv，锁已声明 sourceBuild）"
      else
        bad "app/tw2api 与构建记录哈希不符（二进制被换过？重跑 scripts/install.sh）"
      fi
    elif [ -n "$src_hash" ] && [ "$actual" = "$src_hash" ]; then
      ok "二进制与锁的 sourceBuild 一致（源码级构建，补丁在位）"
    elif [ -n "$rel_hash" ] && [ "$actual" = "$rel_hash" ]; then
      ok "二进制与锁的 release 一致（官方产物）"
    elif [ -n "$src_hash" ] && [ -n "$rel_hash" ] && [ "$actual" != "$src_hash" ] && [ "$actual" != "$rel_hash" ]; then
      bad "二进制哈希与锁里任何声明都不符（磁盘=${actual:0:16}… src=${src_hash:0:16}… rel=${rel_hash:0:16}…）"
    elif [ -n "$src_hash" ]; then
      bad "二进制与 sourceBuild 声明不符 —— 可能是 install.sh 用官方 release 覆盖了补丁版"
      printf '      磁盘=%s\n      锁内=%s\n' "${actual:0:16}…" "${src_hash:0:16}…"
    elif [ -n "$rel_hash" ]; then
      bad "二进制与安装时的 release 哈希不符（磁盘=${actual:0:16}… 记录=${rel_hash:0:16}…）"
    else
      bad "锁里既没有 sourceBuild.builtSha256 也没有 data/installed.json —— 无法证明二进制来源"
    fi
  fi

  # 9b. patchScriptSha256 必须与磁盘上的 build-patched.sh 一致。
  #
  # 为什么单列一条：AGENTS.md 第 6 条①要求锁里记录这个字段，但原来**没有任何地方
  # 核对它**（2026-12-05 由子代理发现：锁里 afcb7069，实际 a3d4f221，守卫全绿）。
  # 后果：补丁脚本被改过、锁没重建，二进制和「锁声称的补丁集」已经脱节，
  # 而规则 9 只比二进制哈希 —— 重建二进制时顺手更新 builtSha256 就又能过。
  # 这条让「改了补丁脚本但没重建锁」当场显形。
  want_ps="$(sed -n 's/.*"patchScriptSha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
  if [ ! -f scripts/build-patched.sh ]; then
    warn "没有 scripts/build-patched.sh，跳过补丁脚本哈希核对"
  elif [ -z "$want_ps" ]; then
    warn "锁里没有 sourceBuild.patchScriptSha256（老锁），跳过核对"
  else
    got_ps="$(file_sha scripts/build-patched.sh)"
    if [ "$want_ps" = "$got_ps" ]; then
      ok "补丁脚本哈希与锁一致"
    else
      bad "scripts/build-patched.sh 与 upstream.lock 不一致（锁=${want_ps:0:16}… 实际=${got_ps:0:16}…）—— 改了补丁脚本必须跑 scripts/upstream-sync.sh --write 重建锁"
    fi
  fi

  # 9c. 锁必须如实说「这个二进制是谁编的」。
  #
  # 2026-12-05 实测的漏洞：--write 每次都把 patchScriptSha256 刷成当前脚本、
  # patches 也按当前脚本重建，但 builtSha256 只在二进制变了时才更新。
  # 于是「改了 build-patched.sh 但没重建二进制」会写成一份自相矛盾的锁：
  #   patchScriptSha256 = 新脚本 / patches = 126 条 / builtSha256 = 旧二进制（只含 124 条）
  # 锁不报错、规则 9 只比哈希，谎报查不出来。
  # 实测证据：磁盘二进制 strings 里找不到 T2a/S5d 的独有标记（maxWhy / __costMeta）。
  #
  # 现在 --write 会写 builtFromPatchScriptSha256 + binaryStale。这里只 warn 不 bad：
  # 「改了补丁没重建二进制」是合法的工作中间态（重建要中断服务），
  # 但必须显形 —— 否则读锁的人会以为磁盘二进制含全部补丁。
  if [ -n "$want_ps" ]; then
    stale="$(sed -n 's/.*"binaryStale"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p' upstream.lock | head -1)"
    built_from="$(sed -n 's/.*"builtFromPatchScriptSha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
    if [ "$stale" = "true" ]; then
      warn "锁标记 binaryStale=true：patches 清单描述的是**当前补丁脚本**，不是磁盘上这个二进制"
      printf '      二进制由旧脚本编出（builtFrom=%.16s…，当前脚本=%.16s…）\n' "$built_from" "$want_ps"
      printf '      要让两者一致：bash scripts/build-patched.sh（会重启网关，先确认可中断）\n'
    elif [ -n "$built_from" ] && [ "$built_from" != "$want_ps" ]; then
      bad "锁自相矛盾：builtFromPatchScriptSha256=${built_from:0:16}… 但 patchScriptSha256=${want_ps:0:16}… 且未标 binaryStale"
    elif [ -n "$built_from" ]; then
      ok "锁如实声明二进制由当前补丁脚本编出"
    else
      warn "锁里没有 builtFromPatchScriptSha256（老锁）—— 跑 upstream-sync.sh --write 补上"
    fi
  fi
fi

hdr "10. 守卫与策略未被静默改动"
if [ ! -f upstream.lock ]; then
  bad "缺少 upstream.lock（跑 scripts/upstream-sync.sh --write 生成）"
elif ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  # macOS 没有 sha256sum 但有 shasum。原先只认 sha256sum，等于在 macOS 上把自校验整条跳过。
  warn "既没有 sha256sum 也没有 shasum，跳过自校验"
else
  want_guard="$(sed -n 's/.*"guardSha256":[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
  want_policy="$(sed -n 's/.*"policySha256":[[:space:]]*"\([^"]*\)".*/\1/p' upstream.lock | head -1)"
  got_guard="$(file_sha "$SELF")"
  got_policy="$(file_sha config/policy.jq)"
  if [ -n "$want_guard" ] && [ "$want_guard" = "$got_guard" ]; then
    ok "守卫未被改动"
  else
    bad "守卫文件与 upstream.lock 不一致 —— 改守卫必须跑 scripts/upstream-sync.sh --write 并说明理由"
  fi
  if [ -n "$want_policy" ] && [ "$want_policy" = "$got_policy" ]; then
    ok "策略补丁未被改动"
  else
    bad "config/policy.jq 与 upstream.lock 不一致 —— 改策略必须重建锁"
  fi
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m复用纪律通过\033[0m\n'
else
  printf '\033[1;31m复用纪律不通过\033[0m —— 修掉 ✗，不要绕过\n'
fi
exit "$FAIL"
