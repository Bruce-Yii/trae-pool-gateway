#!/usr/bin/env bash
# 仓库自检：语法 + 策略补丁 + 策略校验 + 备份。
#
# 关于 tests/fixtures/config.example.json：
#   它是上游 config.example.json 在某个版本的快照，只用于离线测试补丁逻辑。
#   上游 schema 变更时由 scripts/upstream-sync.sh 发现，然后更新这个 fixture。
#   它**不是**运行时配置 —— 运行时配置一律从上游拉，见 scripts/install.sh。
#
# 安全约束：检测到真实凭证（auths/ 非空）时跳过所有破坏性用例。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

fail=0
pass() { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; fail=1; }

FIXTURE=tests/fixtures/config.example.json

echo "── 1. shell 语法"
for f in scripts/*.sh scripts/hooks/*; do
  if bash -n "$f" 2>/dev/null; then pass "$f"; else bad "$f（语法错误）"; bash -n "$f"; fi
done

echo
echo "── 2. 策略补丁 config/policy.jq"
if ! command -v jq >/dev/null 2>&1; then
  echo "  SKIP：没有 jq"
  echo
  [ "$fail" -eq 0 ] && printf '\033[1;32m自检通过（部分跳过）\033[0m\n' || printf '\033[1;31m自检失败\033[0m\n'
  exit "$fail"
fi
[ -f "$FIXTURE" ] || { bad "缺少 $FIXTURE"; exit 1; }

if jq --arg api_key 'test-key-0123456789abcdef0123456789' --arg port 7864 -f config/policy.jq "$FIXTURE" > /tmp/_cfg.json 2>/tmp/_cfg.err; then
  pass "补丁可应用"
  [ "$(jq -r '.schedule.checkin_enabled' /tmp/_cfg.json)" = "false" ] && pass "签到被关掉" || bad "签到未关"
  [ "$(jq -r '.pool.max_in_flight' /tmp/_cfg.json)" = "2" ] && pass "并发压到 2" || bad "并发未压到 2"
  [ "$(jq -r '.api_key' /tmp/_cfg.json)" = "test-key-0123456789abcdef0123456789" ] && pass "api_key 已注入" || bad "api_key 未注入"
  # 未被策略覆盖的字段必须原样保留（证明我们没 fork schema）
  [ "$(jq -r '.upstream.max_function' /tmp/_cfg.json)" = "chat_v3" ] && pass "未覆盖字段原样保留" || bad "未覆盖字段被改动"
else
  bad "补丁应用失败"; cat /tmp/_cfg.err
fi

echo
echo "── 3. schema 漂移必须报错"
jq 'del(.pool.max_in_flight)' "$FIXTURE" > /tmp/_broken.json
if jq --arg api_key k --arg port 7864 -f config/policy.jq /tmp/_broken.json >/dev/null 2>&1; then
  bad "缺字段时应报错，实际通过了（说明补丁在悄悄加死配置）"
else
  pass "缺字段 → 报错"
fi

echo
echo "── 4. 复用纪律 reuse-guard"
if bash scripts/reuse-guard.sh >/tmp/_rg.out 2>&1; then
  pass "reuse-guard 通过"
else
  bad "reuse-guard 不通过："
  sed 's/^/      /' /tmp/_rg.out
  rm -f /tmp/_rg.out
fi

echo
echo "── 5. 锁文件一致性 upstream.lock"
if bash scripts/upstream-sync.sh --check >/tmp/_lock.out 2>&1; then
  pass "守卫/策略/版本与锁一致"
else
  bad "锁不一致（改过守卫或策略却没重建锁）："
  sed 's/^/      /' /tmp/_lock.out
fi
rm -f /tmp/_lock.out

echo
echo "── 6. 策略校验 pool-guard"

# 破坏性分支会 rm -f config/config.json / rm -rf auths data，
# 而本脚本被 pre-push 自动调用。原保护只看 auths/ 非空，
# 漏掉「已 install 但还没加号」这一态：那时 config.json 里有真 api_key，
# 一旦进分支，用户的 key 直接被删。
# 2026-12-04 沙箱复现：auths 空 + config.json 有效 → 跑完 config/auths/data 全消失。
# 所以保护条件扩为：有真实凭证 **或** 有已安装的 api_key。
HAS_CREDS=0
[ -d auths ] && [ -n "$(ls -A auths 2>/dev/null)" ] && HAS_CREDS=1
HAS_KEY=0
if [ -f config/config.json ]; then
  _k="$(jq -r '.api_key // empty' config/config.json 2>/dev/null)"
  [ -n "$_k" ] && HAS_KEY=1
fi

if [ "$HAS_CREDS" -eq 1 ] || [ "$HAS_KEY" -eq 1 ]; then
  [ "$HAS_CREDS" -eq 1 ] && echo "  SKIP：检测到真实凭证，不在生产环境做破坏性测试"
  [ "$HAS_CREDS" -eq 0 ] && echo "  SKIP：检测到已安装的 config.json（含 api_key），不做破坏性测试"
  echo "        （CI 的干净检出没有这两样，破坏性用例在那里会正常跑）"
else
  HAD_BACKUPS=0; [ -d backups ] && HAD_BACKUPS=1
  cleanup() { rm -f config/config.json; rm -rf auths data; [ "$HAD_BACKUPS" -eq 0 ] && rm -rf backups; }
  trap cleanup EXIT

  cp /tmp/_cfg.json config/config.json
  chmod 600 config/config.json 2>/dev/null || true
  mkdir -p auths && chmod 700 auths 2>/dev/null || true
  printf '{"userId":"1"}\n' > auths/a.json

  bash scripts/pool-guard.sh >/dev/null 2>&1 && pass "合规配置 → exit 0" || bad "合规配置应通过"

  jq '.schedule.checkin_enabled = true' config/config.json > /tmp/_p.json && mv /tmp/_p.json config/config.json
  bash scripts/pool-guard.sh >/dev/null 2>&1 && bad "签到开启应失败" || pass "签到开启 → exit 1"

  jq '.schedule.checkin_enabled = false' config/config.json > /tmp/_p.json && mv /tmp/_p.json config/config.json
  for i in $(seq 1 13); do printf '{"userId":"%s"}\n' "$i" > "auths/u$i.json"; done
  bash scripts/pool-guard.sh >/dev/null 2>&1 && bad "号数 14 应失败" || pass "号数超限 → exit 1"

  echo
  echo "── 7. backup"
  find auths -name 'u*.json' -delete
  if bash scripts/backup.sh >/dev/null 2>&1; then
    OUT="$(ls -1t backups/trae-pool-*.tar.gz 2>/dev/null | head -1)"
    if [ -n "$OUT" ] && tar tzf "$OUT" 2>/dev/null | grep -q 'auths/a.json'; then
      pass "产物可读且含 auths/a.json"
    else
      bad "产物缺失或不含凭证"
    fi
  else
    bad "backup.sh 执行失败"
  fi
fi

rm -f /tmp/_cfg.json /tmp/_cfg.err /tmp/_broken.json
echo
[ "$fail" -eq 0 ] && printf '\033[1;32m自检通过\033[0m\n' || printf '\033[1;31m自检失败\033[0m\n'
exit "$fail"
