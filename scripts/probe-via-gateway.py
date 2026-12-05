#!/usr/bin/env python3
"""用**网关自己的链路**验证指定号能不能用（走完整反代，不是直连上游）。

## 为什么需要它

`probe-accounts.py` 直连 TRAE，证明的是「号本身能用」。
但用户实际走的是**网关**：选号、注入 session_id、模型映射、header 组装、
max 上下文触发……任何一环出问题，直连能过、网关不能过。

所以需要第二个判据：**走 7864/v1/chat/completions 发真实请求，确认落在目标号上**。

## 怎么固定到指定号

网关没有「指定账号」的 HTTP 参数（选号是加权随机，见 `pool.go` PickExcluding）。
所以只能：**暂停其它所有号 → 只剩目标可选 → 发请求 → 立刻恢复**。

### 与第一版（把号池搞挂的那版）的关键差异

第一版坑了两次，这次三条硬保证：

1. **每个号测完立刻恢复全部**，不是等整个循环结束。
   第一版是循环跑完才 finally 恢复，中途一崩全军覆没。
2. **恢复用 call_quiet，单个失败绝不中断**。
   第一版 finally 里第一个 unpause 撞 409 抛异常，后面 17 个号恢复全跳过。
3. **finally 无条件把「非 disabled」的号全部 unpause**，再按快照回滚原本 paused 的。
   第一版按 `reason` 判断原始 paused 状态 —— 但 `Paused` 是 `omitempty`
   （false 时不出现在 JSON 里）、且 `Unpause` 后 `reason` 不清空，判据根本不可靠。

### 验证落在目标号上

请求发出去后读 `data/tw2api.log` 最新一行，看账号列是不是目标号。
不是就说明选号没锁住，本次结果作废（不冤枉号）。

## 用法

    python3 scripts/probe-via-gateway.py              # 测所有「冷却中」的号
    python3 scripts/probe-via-gateway.py --all        # 测全部 20 个
    python3 scripts/probe-via-gateway.py --account 11125
    python3 scripts/probe-via-gateway.py --dry-run

## 成本

每号一次 `max_tokens=64` + 短 prompt ≈ 50-100 token ≈ ¥0.0002。
"""
import argparse
import json
import os
import re
import signal
import sys
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("TW2API_PORT", "7864")
BASE = "http://127.0.0.1:%s" % PORT
LOG = os.path.join(ROOT, "data", "tw2api.log")
STATE = os.path.join(ROOT, "data", "state.json")

with open(os.path.join(ROOT, "config", "config.json"), encoding="utf-8") as fh:
    KEY = json.load(fh)["api_key"]

PROBE_MODEL = "cn:DeepSeek-V4.1-Flash-1017"
PROBE_BODY = {
    "model": PROBE_MODEL,
    "messages": [{"role": "user", "content": "用一句话说明你是谁。"}],
    "max_tokens": 64,
    "stream": False,
}

# 进程被 Ctrl-C / kill 时也要恢复号池
_RESTORE_ON_EXIT = []


def _sig(signum, frame):
    print("\n收到信号 %s，恢复号池后退出" % signum, file=sys.stderr)
    for fn in _RESTORE_ON_EXIT:
        try:
            fn()
        except Exception:
            pass
    sys.exit(130)


signal.signal(signal.SIGINT, _sig)
signal.signal(signal.SIGTERM, _sig)


def call(path, method="GET", body=None, timeout=120):
    """会抛异常的调用（读状态用）。"""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        BASE + path, data=data, method=method,
        headers={"Authorization": "Bearer " + KEY, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read().decode("utf-8", "replace")
        return r.status, (json.loads(raw) if raw.strip() else {})


def call_quiet(path, method="POST", body=None):
    """绝不抛异常。恢复路径必须用它。"""
    try:
        call(path, method, body, timeout=20)
        return True
    except Exception:
        return False


def overview():
    return call("/panel/api/overview")[1]["accounts"]


def snapshot_paused():
    """从 state.json 读真实的 paused 集合。

    不从 overview 读：`Paused` 是 `json:"paused,omitempty"`，false 时不输出；
    `reason` 在 Unpause 后不清空，拿它判断会把「已恢复」误判成「仍暂停」。
    """
    try:
        with open(STATE, encoding="utf-8") as fh:
            acc = json.load(fh).get("accounts", {})
    except Exception:
        return set()
    return {uid for uid, v in acc.items() if v.get("paused")}


def full_restore(orig_paused):
    """把号池恢复到「可用」状态。**无条件执行，绝不抛异常。**

    顺序很重要：
      ① 先把所有非 disabled 的号 unpause —— 保证号池一定能选到号（这是底线）
      ② 再把启动时就 paused 的号恢复成 paused（尊重用户原始意图）
    如果 ② 中途失败，① 已经保证服务可用。
    """
    try:
        for a in overview():
            if a.get("disabled"):
                continue
            call_quiet("/panel/api/accounts/%s/unpause" % a["uid"])
    except Exception:
        pass
    for uid in orig_paused:
        call_quiet("/panel/api/accounts/%s/pause" % uid)


def log_size():
    try:
        return os.path.getsize(LOG)
    except Exception:
        return 0


def wait_new_account_line(from_offset, timeout=20.0):
    """等日志新增一行请求记录，返回 (原始行, 账号串)。

    日志是在请求**完成之后**才写的，所以不能固定 sleep 几百毫秒 ——
    实测一次 max_tokens=64 的请求可能跑 10 秒以上。这里轮询新增部分，
    最多等 timeout 秒。
    """
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with open(LOG, "rb") as fh:
                fh.seek(from_offset)
                new = fh.read().decode("utf-8", "replace")
        except Exception:
            new = ""
        for line in reversed(new.splitlines()):
            m = re.search(r"\| (cn:[^|]+) \| ([^|]*) \| (\d{3}) \|", line)
            if m:
                return line, (m.group(2) or "").strip()
        time.sleep(0.4)
    return None, None


def probe_once():
    req = urllib.request.Request(
        BASE + "/v1/chat/completions", data=json.dumps(PROBE_BODY).encode(),
        method="POST",
        headers={"Authorization": "Bearer " + KEY, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=180) as r:
            d = json.loads(r.read())
        txt = (d.get("choices") or [{}])[0].get("message", {}).get("content", "")
        return True, "HTTP 200  %r" % txt[:40]
    except urllib.error.HTTPError as e:
        return False, "HTTP %s  %s" % (e.code, e.read().decode("utf-8", "replace")[:180])
    except Exception as e:
        return False, "ERR %s" % str(e)[:120]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--account", help="只测某个号")
    ap.add_argument("--all", action="store_true", help="测全部，默认只测冷却中的")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    orig_paused = snapshot_paused()
    accs = overview()

    if args.account:
        targets = [a for a in accs if a["nickname"] == args.account]
    elif args.all:
        targets = [a for a in accs if not a.get("disabled")]
    else:
        targets = [a for a in accs if a.get("cooling") and not a.get("disabled")]

    if not targets:
        print("没有要测的号")
        return

    if args.dry_run:
        print("计划用网关链路测 %d 个号:" % len(targets))
        for a in targets:
            print("  %-7s uid=%-11s %-8s reason=%s" % (
                a["nickname"], a["uid"],
                "冷却中" if a.get("cooling") else "可用", (a.get("reason") or "")[:20]))
        print("\n做法：暂停其它号 -> 发一次真实请求 -> 立刻恢复全部")
        print("每号一次 max_tokens=64，成本 < ¥0.0002")
        return

    print("用网关链路验证（每测完一个立刻恢复号池）")
    print("=" * 96)
    print("%-7s %-10s %-8s %-12s %s" % ("号", "结果", "落在", "耗时", "详情"))
    print("-" * 96)

    results = []
    _RESTORE_ON_EXIT.append(lambda: full_restore(orig_paused))

    for t in targets:
        nick, uid = t["nickname"], t["uid"]
        t0 = time.time()
        # 锁号：暂停其它非 disabled 号
        try:
            # 先清冷却 —— 关键！`paused` 只是不参与选号，**冷却中的号照样选不到**
            # （实测不清冷却直接测，网关回 503 no_healthy_account，会误判成「号不能用」）
            call_quiet("/panel/api/accounts/%s/clear-cooldown" % uid)
            for a in overview():
                if a["uid"] == uid or a.get("disabled"):
                    continue
                call_quiet("/panel/api/accounts/%s/pause" % a["uid"])
            call_quiet("/panel/api/accounts/%s/unpause" % uid)
            time.sleep(1.0)

            off = log_size()          # 发请求前的日志偏移
            ok, detail = probe_once()
            _, landed = wait_new_account_line(off, timeout=25)
        except Exception as e:
            ok, detail, landed = False, "脚本异常 %s" % str(e)[:80], None
        finally:
            # 测完这一个立刻恢复全部 —— 不等循环结束
            full_restore(orig_paused)

        # 校验是否真的落在目标号（落在别的号说明没锁住，结果作废）
        landed_nick = (landed or "").split("(")[0] if landed else ""
        locked = (landed_nick == nick)
        if locked:
            verdict = detail
        else:
            # 作废时也要把「请求本身成功没有」写出来，否则看不出是锁号失败还是请求失败
            verdict = "锁号失败(落在%s)｜请求%s" % (landed or "未知", detail[:40])
        results.append(dict(nick=nick, uid=uid, ok=ok and locked, locked=locked,
                            landed=landed, detail=detail, cooling=bool(t.get("cooling"))))
        print("%-7s %-10s %-8s %-12s %s" % (
            nick, "能用" if (ok and locked) else "不能用",
            landed_nick or "?", "%.1fs" % (time.time() - t0), verdict[:56]))
        sys.stdout.flush()

    print("-" * 96)
    ok_n = sum(1 for r in results if r["ok"])
    print("共 %d 个号：%d 能用，%d 不能用" % (len(results), ok_n, len(results) - ok_n))
    bad = [r for r in results if not r["ok"]]
    if bad:
        print()
        for r in bad:
            why = "没锁住号" if not r["locked"] else r["detail"]
            print("  %-7s %s" % (r["nick"], why))

    # 恢复后再验一次，必须没有 paused 残留
    left = snapshot_paused() - orig_paused
    if left:
        print("⚠ 仍有号处于 paused（非启动时状态）：%s" % ", ".join(sorted(left)), file=sys.stderr)
        full_restore(orig_paused)
    else:
        print("号池状态已恢复（无新增 paused）")

    out = os.path.join(ROOT, "work", "takeover", "probe-via-gateway.json")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(results, fh, ensure_ascii=False, indent=2)
    print("结果已存 %s" % out)


if __name__ == "__main__":
    main()
