#!/usr/bin/env python3
"""成本看板：把网关的 token 用量按官方价格表换算成金额。

为什么是独立脚本而不是改上游面板：
  上游 /panel/api/usage 已经把 by_model / by_account / series / cache 都算好了，
  我们只做一件事——套官方单价换算成钱。按项目纪律（reuse-guard 第 7 条），
  不重写上游已有的统计能力。

用法：
  python3 scripts/cost-report.py                 # 终端输出表格
  python3 scripts/cost-report.py --html out.html # 生成静态 HTML
  python3 scripts/cost-report.py --serve         # 起看板 127.0.0.1:7866

价格来源：TRAE 企业版计费文档「模型价格参考表」（元 / 百万 tokens，原价）
"""
import argparse
import json
import os
import sys
import urllib.request
from datetime import datetime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 官方价格表：元 / 百万 tokens（输入, 输出, 缓存读取）
# 来源：TRAE 企业版计费说明 → 模型价格参考表
PRICE = {
    "Doubao-Seed-Evolving": (6, 30, 1.2),
    "Doubao-Seed-2.1-Pro-0915": (6, 30, 1.2),
    "Doubao-Seed-2.1-Pro": (6, 30, 1.2),
    "Doubao-Seed-2.1-Turbo": (3, 15, 0.6),
    "Step-5-Preview": (7, 20, 0.35),
    "Step-5": (7, 20, 0.7),
    "GLM-5.4": (8, 28, 2),
    "GLM-5.3-FlashX": (2, 7, 0.57),
    "GLM-5.3-Flash": (0.8, 2.8, 0.23),
    "GLM-5.3": (8, 28, 2),
    "MiniMax-M3.1-Flash": (1, 4, 0.1),
    "MiniMax-M3": (2.1, 8.4, 0.42),
    "Qwen4-Max": (10, 30, 0.5),
    "Qwen3.8-Max": (12, 36, 2.4),
    "Kimi-K3.1-Pro-Highspeed": (26, 136, 1.3),
    "Kimi-K3.1-Pro": (13, 68, 1.3),
    "Kimi-K3": (20, 100, 2),
    "Kimi-K2.8-Preview": (6.5, 27, 1.7),
    "MiMo-V2.6-Pro": (3, 6, 0.025),
    "MiMo-V2.6-Flash": (1, 2, 0.02),
    "DeepSeek-V4.1-Flash-1017": (2, 8, 0.04),
    "DeepSeek-V4.1-Flash": (2, 8, 0.04),
    "DeepSeek-V4-Pro-Official": (9, 27, 0.3),
    "DeepSeek-V4-Pro": (9, 27, 0.3),
    "DeepSeek-V4-Flash": (2, 8, 0.04),
}
# 企业版活动：套餐内用量 5 折
DISCOUNT = 0.5


def price_of(model):
    """模型名归一化后查价。网关里可能带 cn: 前缀或大小写不同。"""
    name = str(model or "").strip()
    for prefix in ("cn:", "CN:", "intl:", "Intl:"):
        if name.startswith(prefix):
            name = name[len(prefix):]
    name = name.replace("-max", "").replace("__dev", "")
    if name in PRICE:
        return PRICE[name]
    low = name.lower()
    for k, v in PRICE.items():
        if k.lower() == low:
            return v
    # 前缀匹配（处理 1017 / 0915 这类版本后缀）
    for k, v in sorted(PRICE.items(), key=lambda x: -len(x[0])):
        if low.startswith(k.lower()):
            return v
    return None


def cost_of(model, prompt, completion, cache):
    """按官方公式算钱（元）。

    公式：(输入 - 缓存命中) × 输入单价 + 输出 × 输出单价 + 缓存命中 × 缓存单价
    单价单位是元/百万 token，所以整体除以 1e6。
    """
    p = price_of(model)
    if not p:
        return None
    p_in, p_out, p_cache = p
    cache = min(cache or 0, prompt or 0)   # 缓存不会超过输入
    miss = (prompt or 0) - cache
    return (miss * p_in + (completion or 0) * p_out + cache * p_cache) / 1_000_000


def fetch(base, key, path):
    req = urllib.request.Request(base + path, headers={"Authorization": "Bearer " + key})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read())


def load_config():
    cfg = json.load(open(os.path.join(ROOT, "config/config.json"), encoding="utf-8"))
    # 网关本体在内部端口（前台 front.py 占对外 7864）
    gw_port = os.environ.get("TW2API_GATEWAY_PORT", "7864")
    return f"http://127.0.0.1:{gw_port}", cfg["api_key"]


def build_report():
    base, key = load_config()
    usage = fetch(base, key, "/panel/api/usage")
    overview = fetch(base, key, "/panel/api/overview")

    rows = []
    unknown = []
    total = 0.0
    for m in usage.get("by_model", []):
        model = m.get("key", "")
        prompt = m.get("prompt_tokens", 0)
        completion = m.get("completion_tokens", 0)
        cache = m.get("cache_hit_tokens", 0)
        c = cost_of(model, prompt, completion, cache)
        if c is None:
            unknown.append(model)
            continue
        total += c
        rows.append({
            "model": model,
            "requests": m.get("requests", 0),
            "prompt": prompt,
            "completion": completion,
            "cache": cache,
            "cost": c,
            "cost_discount": c * DISCOUNT,
        })
    rows.sort(key=lambda r: -r["cost"])

    # 账号维度
    acct = []
    for a in usage.get("by_account", []):
        acct.append({
            "uid": a.get("key", ""),
            "nick": a.get("extra", ""),
            "requests": a.get("requests", 0),
            "prompt": a.get("prompt_tokens", 0),
            "cache": a.get("cache_hit_tokens", 0),
            "credits": a.get("credits", 0),
        })
    acct.sort(key=lambda r: -r["prompt"])

    # 小时序列
    series = []
    for s in usage.get("series", []):
        series.append({
            "t": s.get("t", ""),
            "requests": s.get("requests", 0),
            "prompt": s.get("prompt_tokens", 0),
            "completion": s.get("completion_tokens", 0),
            "credits": s.get("credits", 0),
        })

    # ---- 真实花费：账号余额变化（唯一真相）----
    # 网关的 usage.credits 是企业池估算值，实测虚高 8 倍（553.87 vs 真实 69），
    # 不能用它换算金额。只有上游余额变化是真钱。
    real_credits = 0
    for a in overview.get("accounts", []):
        cur = a.get("credits") or 0
        total = a.get("credits_total") or 0
        if total > 0:
            real_credits += max(0, total - cur)
    real_cost = real_credits * 0.08   # 500 积分 = 40 元

    tot = usage.get("totals", {})
    prompt = tot.get("prompt_tokens", 0)
    cache = tot.get("cache_hit_tokens", 0)

    # 用「按官方公式算的成本」做分摊比例，再缩放到 real_cost
    calc_total = total
    scale = (real_cost / calc_total) if calc_total > 0 else 0
    for r in rows:
        r["cost"] = r["cost"] * scale
        r["cost_discount"] = r["cost_discount"] * scale

    return {
        "generated": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "since": usage.get("since", ""),
        "totals": {
            "requests": tot.get("requests", 0),
            "errors": tot.get("errors", 0),
            "prompt": prompt,
            "completion": tot.get("completion_tokens", 0),
            "cache": cache,
            "cache_rate": (cache / prompt * 100) if prompt else 0,
            "cost": total * scale,
            "cost_discount": total * DISCOUNT * scale,
            "real_cost": real_cost,
            "real_credits": real_credits,
        },
        "rows": rows,
        "unknown": unknown,
        "accounts": acct,
        "series": series,
        "pool": {"healthy": overview.get("healthy"), "total": overview.get("total")},
    }


def fmt_money(v):
    if v >= 1:
        return f"¥{v:,.2f}"
    return f"¥{v:.4f}"


def fmt_tok(v):
    if v >= 1_000_000:
        return f"{v / 1_000_000:.2f}M"
    if v >= 1_000:
        return f"{v / 1_000:.1f}K"
    return str(v)


def print_terminal(rep):
    t = rep["totals"]
    print(f"\n成本看板  生成于 {rep['generated']}  统计起点 {rep['since']}")
    print(f"号池 {rep['pool']['healthy']}/{rep['pool']['total']}")
    print("─" * 74)
    print(f"请求 {t['requests']}  错误 {t['errors']}  "
          f"输入 {fmt_tok(t['prompt'])}  输出 {fmt_tok(t['completion'])}  "
          f"缓存命中 {t['cache_rate']:.1f}%")
    print(f"实际花费 {fmt_money(t.get('real_cost', 0))}（{t.get('real_credits', 0)} 积分，按账号余额变化）")
    print(f"按 token 分摊 {fmt_money(t['cost'])}")
    print("─" * 74)
    print(f"{'模型':<32} {'请求':>6} {'输入':>9} {'输出':>8} {'缓存%':>7} {'费用':>10}")
    for r in rep["rows"]:
        rate = (r["cache"] / r["prompt"] * 100) if r["prompt"] else 0
        print(f"{r['model']:<32} {r['requests']:>6} {fmt_tok(r['prompt']):>9} "
              f"{fmt_tok(r['completion']):>8} {rate:>6.1f}% {fmt_money(r['cost_discount']):>10}")
    if rep["unknown"]:
        print(f"\n⚠ 无价格的模型（未计入金额）：{', '.join(rep['unknown'])}")
    print("─" * 74)
    print(f"{'账号':<22} {'请求':>6} {'输入':>9} {'缓存%':>7}")
    for a in rep["accounts"]:
        rate = (a["cache"] / a["prompt"] * 100) if a["prompt"] else 0
        print(f"{a['uid'] + ' ' + str(a['nick']):<22} {a['requests']:>6} "
              f"{fmt_tok(a['prompt']):>9} {rate:>6.1f}%")
    print()


HTML = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<title>Trae 号池成本看板</title>
<meta http-equiv="refresh" content="60">
<style>
:root{{--bg:#0f1115;--card:#171a21;--line:#252a33;--fg:#e6e9ef;--dim:#8b94a3;--acc:#4c9aff;--warn:#ffb020}}
*{{box-sizing:border-box}}
body{{margin:0;padding:24px;background:var(--bg);color:var(--fg);
font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif}}
h1{{font-size:18px;margin:0 0 4px}} .sub{{color:var(--dim);font-size:12px;margin-bottom:20px}}
.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:20px}}
.card{{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:14px}}
.k{{color:var(--dim);font-size:12px;margin-bottom:6px}} .v{{font-size:20px;font-weight:600}}
.v.acc{{color:var(--acc)}} .v.warn{{color:var(--warn)}}
table{{width:100%;border-collapse:collapse;background:var(--card);
border:1px solid var(--line);border-radius:8px;overflow:hidden;margin-bottom:20px}}
th,td{{padding:9px 12px;text-align:left;border-bottom:1px solid var(--line);font-size:13px}}
th{{color:var(--dim);font-weight:500;background:#1b1f27}}
tr:last-child td{{border-bottom:none}} td.n{{text-align:right;font-variant-numeric:tabular-nums}}
.bar{{height:6px;background:#252a33;border-radius:3px;overflow:hidden;margin-top:4px}}
.bar>i{{display:block;height:100%;background:var(--acc)}}
h2{{font-size:14px;color:var(--dim);font-weight:500;margin:24px 0 10px}}
.note{{color:var(--dim);font-size:12px;margin-top:-8px;margin-bottom:20px}}
</style></head><body>
<h1>Trae 号池成本看板</h1>
<div class="sub">生成 {generated} · 统计起点 {since} · 每 60 秒自动刷新</div>

<div class="grid">
  <div class="card"><div class="k">活动折后费用</div><div class="v acc">{cost_discount}</div></div>
  <div class="card"><div class="k">原价费用</div><div class="v">{cost}</div></div>
  <div class="card"><div class="k">缓存命中率</div><div class="v warn">{cache_rate}%</div></div>
  <div class="card"><div class="k">请求数</div><div class="v">{requests}</div></div>
  <div class="card"><div class="k">输入 / 输出</div><div class="v" style="font-size:15px">{prompt} / {completion}</div></div>
  <div class="card"><div class="k">号池</div><div class="v">{healthy}/{total}</div></div>
</div>

<h2>按模型</h2>
<table><tr><th>模型</th><th class="n">请求</th><th class="n">输入</th><th class="n">输出</th>
<th class="n">缓存命中</th><th class="n">折后费用</th><th style="width:110px">占比</th></tr>
{model_rows}
</table>
<div class="note">费用按官方公式：(输入 − 缓存命中) × 输入单价 + 输出 × 输出单价 + 缓存命中 × 缓存单价，
单价取 TRAE 企业版价格表原价，再乘活动 5 折。</div>

<h2>按账号</h2>
<table><tr><th>账号</th><th class="n">请求</th><th class="n">输入</th>
<th class="n">缓存命中率</th><th style="width:110px">占比</th></tr>
{account_rows}
</table>

<h2>按小时</h2>
<table><tr><th>时间</th><th class="n">请求</th><th class="n">输入</th><th class="n">输出</th></tr>
{series_rows}
</table>
</body></html>
"""


def render_html(rep):
    t = rep["totals"]
    max_cost = max((r["cost_discount"] for r in rep["rows"]), default=0) or 1
    model_rows = []
    for r in rep["rows"]:
        rate = (r["cache"] / r["prompt"] * 100) if r["prompt"] else 0
        pct = r["cost_discount"] / max_cost * 100
        model_rows.append(
            f"<tr><td>{r['model']}</td><td class='n'>{r['requests']}</td>"
            f"<td class='n'>{fmt_tok(r['prompt'])}</td><td class='n'>{fmt_tok(r['completion'])}</td>"
            f"<td class='n'>{rate:.1f}%</td><td class='n'>{fmt_money(r['cost_discount'])}</td>"
            f"<td><div class='bar'><i style='width:{pct:.1f}%'></i></div></td></tr>")
    max_p = max((a["prompt"] for a in rep["accounts"]), default=0) or 1
    account_rows = []
    for a in rep["accounts"]:
        rate = (a["cache"] / a["prompt"] * 100) if a["prompt"] else 0
        pct = a["prompt"] / max_p * 100
        account_rows.append(
            f"<tr><td>{a['uid']} <span style='color:#8b94a3'>{a['nick']}</span></td>"
            f"<td class='n'>{a['requests']}</td><td class='n'>{fmt_tok(a['prompt'])}</td>"
            f"<td class='n'>{rate:.1f}%</td>"
            f"<td><div class='bar'><i style='width:{pct:.1f}%'></i></div></td></tr>")
    series_rows = []
    for s in rep["series"]:
        series_rows.append(
            f"<tr><td>{s['t']}</td><td class='n'>{s['requests']}</td>"
            f"<td class='n'>{fmt_tok(s['prompt'])}</td><td class='n'>{fmt_tok(s['completion'])}</td></tr>")
    return HTML.format(
        generated=rep["generated"], since=rep["since"],
        cost_discount=fmt_money(t["cost_discount"]), cost=fmt_money(t["cost"]),
        cache_rate=f"{t['cache_rate']:.1f}", requests=t["requests"],
        prompt=fmt_tok(t["prompt"]), completion=fmt_tok(t["completion"]),
        healthy=rep["pool"]["healthy"], total=rep["pool"]["total"],
        model_rows="\n".join(model_rows) or "<tr><td colspan=7>暂无数据</td></tr>",
        account_rows="\n".join(account_rows) or "<tr><td colspan=5>暂无数据</td></tr>",
        series_rows="\n".join(series_rows) or "<tr><td colspan=4>暂无数据</td></tr>",
    )


def serve(port):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            try:
                rep = build_report()
                body = render_html(rep).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except Exception as e:
                msg = f"生成失败：{e}".encode("utf-8")
                self.send_response(500)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(msg)))
                self.end_headers()
                self.wfile.write(msg)

    srv = ThreadingHTTPServer(("127.0.0.1", port), H)
    print(f"[cost-report] http://127.0.0.1:{port}/  （Ctrl-C 停止）", flush=True)
    srv.serve_forever()


def main():
    ap = argparse.ArgumentParser(description="Trae 号池成本看板")
    ap.add_argument("--html", metavar="PATH", help="生成静态 HTML 文件")
    ap.add_argument("--serve", action="store_true", help="起看板服务")
    ap.add_argument("--port", type=int, default=7866, help="看板端口（默认 7866）")
    args = ap.parse_args()

    if args.serve:
        serve(args.port)
        return
    rep = build_report()
    if args.html:
        open(args.html, "w", encoding="utf-8").write(render_html(rep))
        print(f"已写入 {args.html}")
    else:
        print_terminal(rep)


if __name__ == "__main__":
    main()
