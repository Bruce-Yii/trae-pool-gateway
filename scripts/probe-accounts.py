#!/usr/bin/env python3
"""直连 TRAE 验证「token 还有效吗」——**结论不能当「号还能用」**。

## ⚠ 这个脚本的结论不可信（2026-12-05 实测推翻）

用户两次质疑后做了对照实验：

| 测法 | 结论 |
|---|---|
| 本脚本（直连） | 20/20 全部能调通 |
| `probe-via-gateway.py`（走网关） | 10 能用 / 8 不能用（全部 4220 额度用完） |

对已被网关判 4220 的 11125 连发 12 次大请求，**直连 12/12 全成功**；
同期官方用量 `consumed_amount 28.93 → 33.26`（+4.33）。

**原因**：直连扣积分，但**不经过「席位 Token 额度」检查**。
官方文档（`trae-enterprise_ai-chat-related-error-codes.md:149`）：

> 4220 | 席位内自带的 Token 额度已用完，且企业未开通按量计费。

所以直连能过 4220 = **绕过 TRAE 的额度控制**，不是「号还能用」。
这也不是可以拿来用的漏洞 —— 违反服务条款。

## 所以这个脚本只能用来

- 确认某个号的 `accessToken` 还没过期（返回 200 说明 token 有效）
- 排查「是号的问题还是网关的问题」（直连能过、网关不过 → 问题在网关侧）

**判断「号还能不能正常服务」必须用 `scripts/probe-via-gateway.py`。**

## 原用途（保留说明）

验证「能不能调通」—— 直连 TRAE 上游，完全不碰网关号池。

## 为什么改成直连（2026-12-05 事故）

第一版用「暂停其他所有号 + 只留目标」来固定账号，把 18 个号全 paused，
网关选不到号 -> 用户报「网关挂了」。

## 判据

「能调通」= TRAE 上游回 200 且正文正常。
「调不通」= 4xx/5xx，或业务错误码（如 4220 额度耗尽、4001 参数错误）。

**网关的「冷却」是它自己的熔断（上游抖动触发），不代表号废了。**
真正判断号能不能用，只能打一次真实请求。

## 用法

    python3 scripts/probe-accounts.py                # 全部号
    python3 scripts/probe-accounts.py --account 11141
    python3 scripts/probe-accounts.py --dry-run

## 成本

每号一次 `max_tokens=8` + 短 prompt ≈ 30-80 token ≈ ¥0.0001。20 号合计 < ¥0.01。
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request
import uuid

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 全部来自 internal/upstream/constants.go（与网关同一份事实）
AGENT_HOST = "https://api5-normal.mchost.guru"
EP_CHAT = "/api/agent/v3/llm_utils_chat"
APP_ID = "6eefa01c-1036-4c7e-9ca5-d891f63bfcd8"
IDE_VERSION = "3.4.11"
IDE_VERSION_CODE = "20260924"
FUNCTION = "solo_work_lite"
REFERER_BASE = "https://trae-api-cn.mchost.guru"
UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) TraeCN/1.107.1 Chrome/142.0.7444.235 Electron/39.2.7 Safari/537.36")

PROBE_MODEL = "DeepSeek-V4.1-Flash-1017"


def load_accounts():
    """读 auths/*.json -> [{nick, uid, token, ...}]"""
    out = []
    d = os.path.join(ROOT, "auths")
    for fn in sorted(os.listdir(d)):
        if not fn.endswith(".json"):
            continue
        with open(os.path.join(d, fn), encoding="utf-8") as fh:
            a = json.load(fh)
        acc, au = a.get("account", {}), a.get("auth", {})
        out.append(dict(
            nick=acc.get("nickname") or "", uid=str(acc.get("uid") or ""),
            token=au.get("accessToken") or "", device_id=au.get("deviceId") or "",
            machine_id=au.get("machineId") or "",
        ))
    return out


def headers(tok, device_id, machine_id):
    """与 SOLOHeaders 同口径（见 internal/upstream/headers.go）。"""
    trace = uuid.uuid4().hex + uuid.uuid4().hex[:16]
    span = uuid.uuid4().hex[:16]
    h = {
        "Content-Type": "application/json",
        "Accept": "*/*",
        "User-Agent": UA,
        "Authorization": "Cloud-IDE-JWT " + tok,
        "X-Ide-Token": tok,
        "X-App-Id": APP_ID,
        "X-App-Version": IDE_VERSION,
        "X-App-Version-Code": IDE_VERSION_CODE,
        "X-Ide-Version": IDE_VERSION,
        "X-Ide-Version-Code": IDE_VERSION_CODE,
        "X-Ide-Version-Type": "stable",
        "X-Device-Type": "windows",
        "X-Device-Cpu": "Intel",
        "X-OS-Version": "Windows 11 Pro",
        "X-Device-Brand": "83DG",
        "X-Harness": "1",
        "X-Agent-Host-Type": "0",
        "X-Bridge-Transport": "aha",
        "X-Lgw-Req-Sdk-Type": "3",
        "Package-Type": "stable_cn",
        "X-User-Region": "CN",
        "X-Lscbd-Aid": "787976",
        "X-Lscbd-Platform": "windows",
        "X-SS-DP": "787976",
        "X-Custom-Trace-Id": trace,
        "Traceparent": "00-%s-%s-01" % (trace[:32], span),
        "X-Flow-Traceparent": "04-%s-%s-01" % (trace[:32], span),
        "X-Request-Id": "req_" + str(uuid.uuid4()),
        "X-Ahanet-Timeout": "86400",
        "Referer": REFERER_BASE + EP_CHAT,
        "Sec-Fetch-Dest": "empty",
        "Sec-Fetch-Mode": "no-cors",
        "Sec-Fetch-Site": "none",
        "App-Version": IDE_VERSION,
        "Connection": "keep-alive",
        "Accept-Encoding": "gzip, deflate",
    }
    if machine_id:
        h["X-Machine-Id"] = machine_id
    if device_id:
        h["X-Device-Id"] = device_id
    return h


def probe(tok, device_id, machine_id):
    """发一次最小请求。返回 (ok, 结论, 详情)。

    注意：上游 `messages[].content` 要**数组**（`[{"type":"text","text":"..."}]`），
    不是 OpenAI 的字符串。传字符串会回 4001：
      json: cannot unmarshal string into Go struct field LLMRawMessage.messages.content
    """
    body = {
        "model": PROBE_MODEL,
        "messages": [{"role": "user", "content": [{"type": "text", "text": "hi"}]}],
        "max_tokens": 8,
        "stream": False,
        "session_id": str(uuid.uuid4()),
        # function 必须给：缺了回 2001「function is empty, cannot resolve model by usage」
        "function": FUNCTION,
    }
    req = urllib.request.Request(
        AGENT_HOST + EP_CHAT, data=json.dumps(body).encode(), method="POST",
        headers=headers(tok, device_id, machine_id))
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            raw = r.read()
        txt = raw.decode("utf-8", "replace")
        return judge(txt)
    except urllib.error.HTTPError as e:
        body_txt = e.read().decode("utf-8", "replace")
        ok, tag, detail = judge(body_txt)
        if not ok:
            return False, tag, "HTTP %s  %s" % (e.code, detail)
        return ok, tag, "HTTP %s  %s" % (e.code, detail)
    except Exception as e:
        return False, "网络错误", str(e)[:200]


def judge(txt):
    """判据：有非空 output = 能调通；有 event:error = 调不通。

    上游即使 200 也可能在 SSE 里回业务错误（如 4220 额度耗尽 / 4001 参数无效），
    所以不能只看 HTTP 状态码。
    """
    import re
    # 业务错误：event:error 后面那条 data 里的 code/message
    m = re.search(r"event:error\s*\n\s*data:(\{.*?\})", txt, re.S)
    if m:
        try:
            d = json.loads(m.group(1))
            return False, "业务错误", "code=%s %s" % (d.get("code"), (d.get("message") or "")[:120])
        except Exception:
            return False, "业务错误", m.group(1)[:150]

    # 正常：找所有 event:output 里的 response / reasoning_content
    out_chars = 0
    for mm in re.finditer(r"event:output\s*\n\s*data:(\{.*?\})\s*\n", txt, re.S):
        try:
            d = json.loads(mm.group(1))
        except Exception:
            continue
        out_chars += len(d.get("response") or "") + len(d.get("reasoning_content") or "")
    if out_chars > 0:
        return True, "能调通", "输出 %d 字符" % out_chars
    return False, "无输出", txt[:150].replace("\n", " ")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--account", help="只测某个号（昵称，如 11141）")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    accs = load_accounts()
    if args.account:
        accs = [a for a in accs if a["nick"] == args.account]
        if not accs:
            sys.exit("找不到号 %s" % args.account)

    # 读台账金额做参考（只读，不判断）
    spent = {}
    try:
        with open(os.path.join(ROOT, "data", "usage.json"), encoding="utf-8") as fh:
            u = json.load(fh)
        sys.path.insert(0, os.path.join(ROOT, "scripts"))
        import cost_report as cr
        for a in accs:
            spent[a["uid"]] = sum(
                cr.cost_of(b["m"], b["p"], b["c"], b.get("ch", 0),
                           cache_known=cr.cache_trusted(b)) or 0
                for b in u["buckets"] if b["u"] == a["uid"])
    except Exception as e:
        print("（读台账失败，金额列留空：%s）" % e, file=sys.stderr)

    if args.dry_run:
        print("计划直连测 %d 个号（不碰网关号池）：" % len(accs))
        for a in accs:
            s = spent.get(a["uid"], 0)
            print("  %-7s 已花 %6.2f  剩余 %6.2f" % (a["nick"], s, max(0, 40 - s)))
        print("\n每号一次最小请求（max_tokens=8），总成本 < ¥0.01")
        return

    print("直连 TRAE 上游逐号验证（不碰网关号池）")
    print("=" * 100)
    print("%-7s %10s %10s %-10s %s" % ("号", "已花", "剩余", "结论", "详情"))
    print("-" * 100)
    results = []
    for a in accs:
        if not a["token"]:
            print("%-7s %10s %10s %-10s %s" % (a["nick"], "-", "-", "无 token", "auths 里没 accessToken"))
            continue
        ok, tag, detail = probe(a["token"], a["device_id"], a["machine_id"])
        s = spent.get(a["uid"], 0)
        results.append(dict(nick=a["nick"], uid=a["uid"], ok=ok, tag=tag,
                            detail=detail, spent=s, remain=max(0, 40 - s)))
        print("%-7s %10.2f %10.2f %-10s %s" % (
            a["nick"], s, max(0, 40 - s), tag, detail[:60]))
        sys.stdout.flush()

    print("-" * 100)
    ok_n = sum(1 for r in results if r["ok"])
    print("共 %d 个号：%d 能调通，%d 调不通" % (len(results), ok_n, len(results) - ok_n))
    print()
    print("判据：上游 200 且正文正常 = 能调通。网关的「冷却」是它自己的熔断，不算判据。")

    out = os.path.join(ROOT, "work", "takeover", "probe-accounts.json")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(results, fh, ensure_ascii=False, indent=2)
    print("结果已存 %s" % out)


if __name__ == "__main__":
    main()
