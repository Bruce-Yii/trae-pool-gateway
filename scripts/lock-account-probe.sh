#!/usr/bin/env bash
# 锁号验证模板：**无论成败都把号池恢复**（trap EXIT 保证）。
#
# ## 为什么必须用这个模板
#
# 2026-12-05 我三次因为「锁号后忘了恢复」把网关打挂（503 no_healthy_account，
# 日志里账号列为空）。三次都是同一个错：pause 了其它号，异常/手滑/注意力转移，
# unpause 没执行到。
#
# 结论：**锁号验证不能靠「记得恢复」，必须靠 trap。**
# 这个脚本只做一件事：把「暂停其它号 → 只留目标号 → 请求 → 恢复」变成一个
# 不可能漏掉恢复的原子操作。
#
# ## 用法
#
#   bash scripts/lock-account-probe.sh <账号昵称> <模型> [提示词]
#
# 例：
#   bash scripts/lock-account-probe.sh 11125 "cn:DeepSeek-V4.1-Flash-1017" "你好"
#
# 退出码：0 = 目标号调用成功（HTTP 200）；1 = 失败；2 = 参数/环境错误
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

NICK="${1:-}"
MODEL="${2:-}"
PROMPT="${3:-你好，用一句话介绍你自己}"

[ -n "$NICK" ] && [ -n "$MODEL" ] || {
  echo "用法: $0 <账号昵称> <模型> [提示词]" >&2
  exit 2
}

PORT="${TW2API_PORT:-7864}"
BASE="http://127.0.0.1:${PORT}"
KEY="$(jq -r '.api_key // ""' config/config.json 2>/dev/null || echo '')"
[ -n "$KEY" ] || { echo "读不到 api_key" >&2; exit 2; }

api() { curl -fsS --max-time 20 -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' "$@"; }
# 注意：这两个函数的参数是**纯 uid**，不要传完整 URL ——
# 它们自己拼 $BASE/panel/api/accounts/。第一版我传了完整 URL，结果 URL 里套 URL，
# pause/unpause 全部静默失败，锁号等于没锁（"此刻可选号"仍然 10 个）。
pause_uid()   { curl -s -o /dev/null --max-time 20 -X POST -H "Authorization: Bearer $KEY" \
                    -H 'Content-Type: application/json' -d '{}' \
                    "$BASE/panel/api/accounts/$1/pause" 2>/dev/null || true; }
unpause_uid() { curl -s -o /dev/null --max-time 20 -X POST -H "Authorization: Bearer $KEY" \
                    -H 'Content-Type: application/json' -d '{}' \
                    "$BASE/panel/api/accounts/$1/unpause" 2>/dev/null || true; }
enable_uid()  { curl -s -o /dev/null --max-time 20 -X POST -H "Authorization: Bearer $KEY" \
                    -H 'Content-Type: application/json' -d '{}' \
                    "$BASE/panel/api/accounts/$1/enable" 2>/dev/null || true; }
clear_uid()   { curl -s -o /dev/null --max-time 20 -X POST -H "Authorization: Bearer $KEY" \
                    -H 'Content-Type: application/json' -d '{}' \
                    "$BASE/panel/api/accounts/$1/clear-cooldown" 2>/dev/null || true; }

# 目标号 uid
TARGET_UID="$(
  api "$BASE/panel/api/overview" | python3 -c '
import json, sys
nick = sys.argv[1]
for a in json.load(sys.stdin)["accounts"]:
    if a["nickname"] == nick:
        print(a["uid"]); break
' "$NICK" 2>/dev/null
)"
[ -n "$TARGET_UID" ] || { echo "找不到账号 $NICK" >&2; exit 2; }

# 记录开始时「哪些号是 paused」——恢复时按这个还原，不误伤用户手动暂停的号。
ORIG_PAUSED="$(python3 -c '
import json
d = json.load(open("data/state.json", encoding="utf-8"))
for uid, v in d.get("accounts", {}).items():
    if v.get("paused") and not v.get("disabled"):
        print(uid)
' 2>/dev/null || true)"

RESTORED=0
restore() {
  [ "$RESTORED" = "1" ] && return
  RESTORED=1
  echo
  echo "=== 恢复号池（trap）==="
  # 先把本轮暂停的全部解回（保证服务可用），再按快照还原用户手动暂停的。
  api "$BASE/panel/api/overview" 2>/dev/null | python3 -c '
import json, sys
try:
    for a in json.load(sys.stdin)["accounts"]:
        if not a.get("disabled"):
            print(a["uid"])
except Exception:
    pass
' 2>/dev/null | while read -r uid; do
    [ -n "$uid" ] && unpause_uid "$uid"
  done
  # 按快照还原「本来就在暂停」的号（尊重用户手动操作）
  if [ -n "$ORIG_PAUSED" ]; then
    while read -r uid; do
      [ -n "$uid" ] && pause_uid "$uid"
    done <<< "$ORIG_PAUSED"
  fi
  bash scripts/unpause-all.sh 2>&1 | tail -3
}
trap restore EXIT INT TERM

echo "=== 准备：目标 $NICK ($TARGET_UID) ==="
enable_uid "$TARGET_UID"
clear_uid "$TARGET_UID"
sleep 0.5

echo "=== 暂停其它号 ==="
api "$BASE/panel/api/overview" | python3 -c '
import json, sys
me = sys.argv[1]
for a in json.load(sys.stdin)["accounts"]:
    if a["uid"] != me and not a.get("disabled"):
        print(a["uid"])
' "$TARGET_UID" | while read -r uid; do
  [ -n "$uid" ] && pause_uid "$uid"
done
sleep 0.8

echo "=== 此刻可选号 ==="
api "$BASE/panel/api/overview" | python3 -c '
import json, sys
d = json.load(sys.stdin)
ok = [a["nickname"] for a in d["accounts"]
      if not a.get("disabled") and not a.get("cooling")]
print("  " + (", ".join(ok) if ok else "无"))
'

echo
echo "=== 发请求 model=$MODEL ==="
OFF="$(stat -c%s data/tw2api.log 2>/dev/null || echo 0)"
CODE="$(curl -s -o /tmp/lock-probe-resp.json -w '%{http_code}' --max-time 180 \
  -X POST -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d "$(python3 -c '
import json, sys
print(json.dumps({"model": sys.argv[1],
                  "messages": [{"role": "user", "content": sys.argv[2]}],
                  "max_tokens": 80}))
' "$MODEL" "$PROMPT")" \
  "$BASE/v1/chat/completions" 2>/dev/null || echo 000)"
echo "HTTP $CODE"
head -c 300 /tmp/lock-probe-resp.json 2>/dev/null; echo
sleep 1

echo
echo "=== 日志（R42 / 结果）==="
tail -c +"$OFF" data/tw2api.log 2>/dev/null | grep -E "R42|\| [0-9]{3} \|" | head -5

[ "$CODE" = "200" ] && exit 0 || exit 1
