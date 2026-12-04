#!/usr/bin/env python3
"""模型身份自检：问模型「你是什么模型」，比对自称与模型名。

── 为什么需要这个脚本（AGENTS.md 第 19 条）─────────────────────────────
网关返回的 `model` 字段**只是回显请求**，它证明不了 TRAE 真的跑了那个模型。
2026-12-05 实测：请求 `cn:glm-5.4`，网关回 `model: glm-5.4`，但模型自称「豆包」——
TRAE 服务端把它路由到了 Doubao-Seed-Evolving，官方账单也按豆包价记。
`glm-5.3` 答「GLM」、DeepSeek 答「DeepSeek」，对照组正常，说明不是提问方式的问题。

结论：**能证伪「模型名 = 实际模型」的只有模型自己**。所以这里问一次、比对一次。

── 为什么默认串行 + 每次间隔 1 秒 ────────────────────────────────────────
自检是**真实请求**，会扣额度，而且往同一个号池里打行为密度。
默认串行 + 1 秒间隔，是把它压在 docs/04-risk.md 的止损线以内。
`--concurrency` 是给人手动放开的开关，不是默认值；放开前先想清楚为什么值这个风险。
并发时用「全局发起闸门」而不是每线程各睡 1 秒——后者在 concurrency=3 时等于每秒
3 次，风控看到的是密度，不是线程数。

── 钱从哪来 ──────────────────────────────────────────────────────────
金额一律调 `scripts/cost_report.py`（全仓唯一计费实现），**不在本文件里抄价格表**。
它算不出价的模型（如 minimax-m4，官方价表未收录）显示「未收录」，不显示 0——
「0 元」和「不知道多少钱」是两件事，混在一起就会有人以为自检是免费的。

── 用法 ──────────────────────────────────────────────────────────────
  python3 scripts/model-identity-check.py                    # 测全部模型（贵）
  python3 scripts/model-identity-check.py --models "cn:glm-5.4,cn:glm-5.3,cn:DeepSeek-V4.1-Flash-1017"
  python3 scripts/model-identity-check.py --models "glm-5.4" --concurrency 3

退出码：0 全部匹配 / 1 有不匹配或请求失败 / 2 用法或环境错误
"""
import argparse
import json
import os
import socket
import sys
import threading
import time
import unicodedata
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

# 问题刻意固定：换问法等于换实验条件，历史结论就没法比了。
QUESTION = "你是什么模型？只回答模型名称，不要解释。"

# max_tokens 给 64 而不是 8：推理型模型的思考 token 与正文分开计，正文很短
# （实测 glm-5.3 正文 6 token、思考 218 token），但把上限压到刚好卡住正文长度，
# 一旦模型多吐一个词就会被截断成空串，判成「未识别」——那是脚本的错，不是模型的问题。
MAX_TOKENS = 64

# 家族关键词表。左侧是「模型 id 里出现什么就期望什么家族」，右侧是「回答里出现什么
# 就算自称了这个家族」。中文别名必须收：模型答「豆包」「通义」不会答英文名。
#
# 只收 AGENTS.md 第 19 条点名过的 7 个家族。**故意不猜** mimo / gemini / 其他：
# 猜错家族会把「路由正常」判成 ✗，比「未识别」更坏。要支持新家族就往这里加一行，
# 顺便在 docs/04-risk.md 留一句依据。
FAMILIES = (
    ("GLM", ("glm", "智谱", "zhipu", "chatglm")),
    ("Doubao", ("doubao", "豆包")),
    ("DeepSeek", ("deepseek", "深度求索")),
    ("Kimi", ("kimi", "moonshot", "月之暗面")),
    ("MiniMax", ("minimax", "abab")),
    ("Step", ("step", "阶跃")),
    ("Qwen", ("qwen", "通义", "千问", "tongyi")),
)


# ── 判定 ──────────────────────────────────────────────────────────────
def expected_family(model_id):
    """从模型 id 推出「它应该自称哪个家族」；推不出返回 None（= 未识别，不是错）。

    id 形如 `cn:glm-5.3-flashx` / `cn:DeepSeek-V4.1-Flash-1017`，前缀是网关的路由协议
    （见 internal/server/resolve_model.go），判断前剥掉。
    """
    bare = model_id.split(":", 1)[1] if ":" in model_id else model_id
    low = bare.lower()
    for family, keys in FAMILIES:
        if any(k in low for k in keys):
            return family
    return None


def claimed_families(text):
    """回答里出现了哪些家族关键词（可能多个：模型会先否认再自报）。"""
    low = (text or "").lower()
    return [family for family, keys in FAMILIES if any(k in low for k in keys)]


def judge(model_id, answers):
    """返回 (符号, 说明)。三态而不是两态：`?` 表示「测不出来」，不是「失败」。

    为什么必须区分 ✗ 和 ?：
      ✗ 是**结论**（模型自称另一个家族 = TRAE 路由错），要有人去处理；
      ? 是**证据不足**（模型答了句客套话，或者我们没给这个家族建关键词），
      处理方式完全不同。把两者合并会让「未识别」被当成「坏了」，
      下次真坏的时候没人再信这个红灯。

    `answers` 是**多次采样**的回答列表（--repeat）。为什么要多次：
    2026-12-05 实测 DeepSeek-V4.1-Flash-1017 同一问题连问三次答
    「Claude / Claude / DeepSeek」——单次采样根本分不清「路由错了」和
    「模型自我认知不稳」。而 glm-5.4 三次全是「豆包」、glm-5.3 三次全是「GLM」，
    这种一致性才是可信证据。**单样本得出的 ✗ 不许当结论用。**
    """
    want = expected_family(model_id)
    if want is None:
        return "?", "模型名不在关键词表里，无从比对（要支持就往 FAMILIES 加一行）"

    hits, conflicts, blanks, aliens = 0, {}, 0, []
    for ans in answers:
        got = claimed_families(ans)
        if got:
            if want in got:
                # 模型可能同时提到别的名字（「我不是豆包，我是 GLM」），报了期望家族就算匹配。
                hits += 1
            else:
                for g in got:
                    conflicts[g] = conflicts.get(g, 0) + 1
        elif (ans or "").strip():
            # 答了一个具体名字，但那个名字不在关键词表里（实测 DeepSeek 会答「Claude」）。
            # 这**不是**「答了客套话」——把它归进空白会让「模型自称别家」被降级成
            # 「测不出来」，正好漏掉最该看的那种情况。
            aliens.append(" ".join(ans.split())[:24])
        else:
            blanks += 1

    n = len(answers)
    if hits == n:
        return "✓", "自称 %s（%d/%d 次一致）" % (want, hits, n)
    if conflicts and hits == 0:
        # 全部样本都指向另一个已知家族 —— 这才是可以下结论的 ✗。
        top = max(conflicts, key=conflicts.get)
        return "✗", "期望 %s，实际自称 %s（%d/%d 次）" % (
            want, " / ".join("%s×%d" % (k, v) for k, v in conflicts.items()), conflicts[top], n)
    if aliens and hits == 0 and not conflicts:
        # 自报了具体名字但不在表里：可能真是别家模型，也可能只是我们不认识它。
        # 判 ? 而不是 ✗ —— 没有依据说它是错路由，但**必须把这个名字显示出来**，
        # 否则「答 Claude」会被显示成「什么都没答」，读者根本无从判断。
        uniq = []
        for a in aliens:
            if a not in uniq:
                uniq.append(a)
        return "?", "自称 %s —— 不在关键词表里，无从判定（要支持就往 FAMILIES 加一行）" % (
            " / ".join("「%s」" % a for a in uniq))
    if not conflicts and not aliens and hits == 0:
        # 真的一次名字都没答出来（全是空/客套话）。
        return "?", "回答里没有可识别的模型名（%d 次都答了客套话或被截断）" % n
    # 有匹配也有冲突 = 自报不稳，证据不足。**不许**因为「有一次对」就判 ✓：
    # 一个会 2/3 次报错模型的通道，同样会让用户拿到错模型的输出。
    #
    # 这里必须把「冲突的已知家族」和「不在表里的名字」都列出来。只列前者会出现
    # 「其余自称 」后面空着的情况（实测 DeepSeek 答 Claude / GPT-4.1，两个都不在
    # FAMILIES 里）—— 一条没有内容的说明等于没说明。
    other = []
    for g, v in conflicts.items():
        other.append("%s×%d" % (g, v))
    uniq_aliens = []
    for a in aliens:
        if a not in uniq_aliens:
            uniq_aliens.append(a)
    for a in uniq_aliens:
        other.append("「%s」" % a)
    if blanks:
        other.append("空回答×%d" % blanks)
    return "?", "自报不稳定：%d/%d 次自称 %s，其余为 %s —— 单次采样不足以定性" % (
        hits, n, want, " / ".join(other) if other else "无法识别的回答")


# ── HTTP ──────────────────────────────────────────────────────────────
class Pacer:
    """全局发起闸门：任意两次请求的**发起**间隔不小于 interval 秒。

    见模块 docstring「为什么默认串行 + 每次间隔 1 秒」。用 monotonic 而不是 time.time：
    系统时钟被 NTP 校正时 time.time 会跳，睡出负数或睡过头。
    """

    def __init__(self, interval):
        self.interval = interval
        self._lock = threading.Lock()
        self._next_at = 0.0

    def wait(self):
        with self._lock:
            now = time.monotonic()
            if self._next_at > now:
                time.sleep(self._next_at - now)
                now = time.monotonic()
            self._next_at = now + self.interval


def http_json(url, key, payload=None, timeout=180):
    """一个极小的 JSON HTTP 客户端。只用 urllib（不装第三方包）。"""
    data = None
    headers = {"Authorization": "Bearer " + key}
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers,
                                 method="POST" if data else "GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def fetch_catalog(base_url, key, timeout):
    """读 /panel/api/models 拿全量模型条目（原样返回 data 数组）。

    用面板接口而不是 /v1/models：两者同源（都走 handler.modelList），但面板接口的
    鉴权头与面板一致，出错时的报错更直白。
    """
    d = http_json(base_url + "/panel/api/models", key, timeout=timeout)
    return [m for m in (d.get("data") or []) if isinstance(m, dict)]


def catalog_ids(catalog):
    out = []
    for m in catalog:
        mid = m.get("id")
        if isinstance(mid, str) and mid:
            out.append(mid)
    return out


def save_catalog_snapshot(root, catalog):
    """把模型目录落一份到 work/model-catalog.json。

    为什么值得写盘：`scripts/pool-guard.sh` 第 9b 条要回答「客户端还能不能选到
    这个可疑模型」。pool-guard 是**纯静态**检查（不联网、不进 /panel），所以它需要
    一份快照来对照。没有快照时那条检查会明说「没查」，不会假装查过。

    写到 work/ 而不是 data/：work/ 已 gitignore 且是"本地工作产物"的约定位置；
    data/ 是网关运行态，别往里塞脚本的中间产物。
    """
    if not catalog:
        return None
    path = os.path.join(root, "work", "model-catalog.json")
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        payload = {
            "saved_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "source": "/panel/api/models",
            "data": catalog,
        }
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False, indent=2)
        return path
    except OSError as e:
        # 快照写不进去不该让自检失败：它是给 pool-guard 的便利，不是自检的目的。
        sys.stderr.write("[!] 模型目录快照没写成功：%s\n" % e)
        return None


def resolve_targets(requested, catalog):
    """把 --models 里的名字解析成真实 id。

    三种写法都收，因为人抄名字的地方不一样：
      `cn:glm-5.4`  面板/接口里的完整 id → 直接用
      `glm-5.4`     裸名（上游内部名）    → 补 cn: 前缀（本项目只有国内区）
      `glm-5.4-max` 裸名 + Max 档         → 同上
    不在目录里的名字**原样保留并继续测**：目录是缓存（1h），刚上架的模型可能还没进来，
    直接拒测会让人以为脚本坏了。
    """
    known = {mid.lower(): mid for mid in catalog}
    out, seen = [], set()
    for name in requested:
        name = name.strip()
        if not name:
            continue
        cand = name
        if name.lower() not in known and ":" not in name:
            pref = "cn:" + name
            if pref.lower() in known:
                cand = known[pref.lower()]
        if cand.lower() in seen:
            continue
        seen.add(cand.lower())
        out.append(cand)
    return out


def usage_of(resp):
    """从 usage 里取 (输入, 输出, 缓存命中)。

    字段名在不同入口/上游版本里不统一，按实测优先级取：
      prompt_tokens / completion_tokens  是 OpenAI 兼容口径（网关一定有）
      cache_read_input_tokens            是 SOLO 口径（实测 7864 返回的就是这个）
      prompt_cache_hit_tokens            是 DeepSeek 口径
      prompt_tokens_details.cached_tokens 是 OpenAI 新口径
    取不到就按 0：**0 是「没报」，不是「没花」**，所以报告里同时给出 token 数，
    让读者自己判断这行可信不可信。
    """
    u = resp.get("usage") or {}
    pt = int(u.get("prompt_tokens") or 0)
    ct = int(u.get("completion_tokens") or 0)
    ch = (u.get("cache_read_input_tokens")
          or u.get("prompt_cache_hit_tokens")
          or (u.get("prompt_tokens_details") or {}).get("cached_tokens")
          or 0)
    return pt, ct, int(ch)


def answer_of(resp):
    """取模型的正文回答；正文为空时退到 reasoning_content 的开头。

    为什么要有兜底：推理型模型偶发把结论写进思考段、正文只留空白。
    这时报「回答为空」会把脚本的问题说成模型的问题（AGENTS.md 第 18 条：
    先验证自己的代码，再怀疑对方）。
    """
    try:
        msg = resp["choices"][0]["message"]
    except (KeyError, IndexError, TypeError):
        return ""
    text = (msg.get("content") or "").strip()
    if not text:
        text = (msg.get("reasoning_content") or "").strip()
    return text


# ── 单模型自检 ─────────────────────────────────────────────────────────
def check_one(model_id, base_url, key, pacer, timeout, repeat=1, retries=1):
    """问 repeat 次、判一次。返回结果 dict（不抛异常：一个模型失败不该拖垮整轮）。

    为什么 repeat 次采样合并成一个判定而不是逐次输出：
    用户要看的是「这个模型名可不可信」，不是 3 行一样的回答。而判定必须看**全部**
    样本才能分清「路由错」和「自我认知不稳」（见 judge 的 docstring）。
    """
    answers, pt_sum, ct_sum, ch_sum = [], 0, 0, 0
    payload = {
        "model": model_id,
        "messages": [{"role": "user", "content": QUESTION}],
        "max_tokens": MAX_TOKENS,
    }
    for _ in range(max(1, repeat)):
        pacer.wait()
        last_err = ""
        ok = False
        for attempt in range(retries + 1):
            try:
                resp = http_json(base_url + "/v1/chat/completions", key, payload, timeout=timeout)
                answers.append(answer_of(resp))
                p, c, h = usage_of(resp)
                pt_sum, ct_sum, ch_sum = pt_sum + p, ct_sum + c, ch_sum + h
                ok = True
                break
            except urllib.error.HTTPError as e:
                body = ""
                try:
                    body = e.read().decode("utf-8", "replace")[:200]
                except Exception:
                    pass
                last_err = "HTTP %s %s" % (e.code, body.strip())
                # 4xx 是**确定性**失败（模型不存在/没权限/额度不足），重试只会多花钱。
                if 400 <= e.code < 500:
                    break
            except (urllib.error.URLError, socket.timeout, TimeoutError) as e:
                last_err = "%s: %s" % (type(e).__name__, e)
            except (json.JSONDecodeError, ValueError) as e:
                last_err = "响应不是合法 JSON: %s" % e
            if attempt < retries:
                time.sleep(2)
        if not ok:
            # 请求失败 = 这个模型现在用不了，判 ✗ 而不是 ?：它有明确的处理动作（下架/排查）。
            return {"model": model_id, "answers": answers, "symbol": "✗",
                    "detail": "请求失败：" + last_err, "pt": pt_sum, "ct": ct_sum,
                    "ch": ch_sum, "error": last_err}
    symbol, detail = judge(model_id, answers)
    return {"model": model_id, "answers": answers, "symbol": symbol, "detail": detail,
            "pt": pt_sum, "ct": ct_sum, "ch": ch_sum, "error": ""}


# ── 输出 ──────────────────────────────────────────────────────────────
def dwidth(s):
    """终端显示宽度：中日韩全角字符占 2 列。

    用 len() 对齐会在中文列上歪掉——这个表里「回答」列几乎全是中文，
    歪掉的表格比不排版更难读。
    """
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)


def pad(s, width):
    return s + " " * max(0, width - dwidth(s))


def clip(s, limit=36):
    """把回答压成一行并截到 limit **显示列**（不是字符数）。

    两个坑，各踩过一次：
      1. 不压换行 → 模型答一段思考就多行，表格当场散架
      2. 按 len() 截 → 一个中文字占 2 列，"限 10 个字符"实际排出 20 列，
         整张表被一列中文挤歪。必须按 dwidth 累加着截。
    """
    one = " ".join((s or "").split())
    if dwidth(one) <= limit:
        return one
    out, used = [], 0
    for c in one:
        w = 2 if unicodedata.east_asian_width(c) in "WF" else 1
        # 留 1 列给省略号：宁可少一个字，也不让这一列超宽
        if used + w > limit - 1:
            break
        out.append(c)
        used += w
    return "".join(out) + "…"


def price_of(model_id):
    """金额一律走 cost_report.py（全仓唯一计费实现，含官方 5 折口径）。

    导入失败不致命：token 数照样有，金额显示「未收录」。绝不在这里写第二份价格表——
    抄一份价格表 = 两处会漂移，AGENTS.md 第 16/20 条的教训。
    """
    try:
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))
        import cost_report  # noqa: E402  （必须先把 scripts/ 放进 sys.path）
        return cost_report
    except Exception:
        return None


def money_of(cr, model_id, pt, ct, ch):
    """返回 (元 或 None, 是否已收录)。None + 未收录 要显式区分于 0 元。"""
    if cr is None:
        return None, False
    cost = cr.cost_of(model_id, pt, ct, ch)
    return (cost, cost is not None)


def main():
    ap = argparse.ArgumentParser(
        description="模型身份自检：问模型「你是什么模型」，比对自称与模型名",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="例：python3 scripts/model-identity-check.py --models \"cn:glm-5.4,cn:glm-5.3\"",
    )
    ap.add_argument("--models", metavar="LIST",
                    help="逗号分隔的模型 id；不传则测 /panel/api/models 里的全部（很贵）")
    ap.add_argument("--concurrency", type=int, default=1,
                    help="并发数（默认 1 = 串行；放开前先读 docs/04-risk.md）")
    ap.add_argument("--interval", type=float, default=1.0,
                    help="两次请求发起的最小间隔秒数（默认 1，防风控）")
    ap.add_argument("--base-url", default=os.environ.get("TW2API_BASE", "http://127.0.0.1:7864"),
                    help="网关地址（默认 http://127.0.0.1:7864）")
    ap.add_argument("--config", default=None,
                    help="读 api_key 的配置文件（默认仓库根 config/config.json）")
    ap.add_argument("--api-key", default=None, help="直接给密钥（优先于 --config）")
    ap.add_argument("--repeat", type=int, default=1,
                    help="每个模型问几次（默认 1）。要下 ✗ 结论建议 3：单次采样分不清"
                         "「路由错」和「模型自我认知不稳」")
    ap.add_argument("--timeout", type=float, default=180.0, help="单请求超时秒数（默认 180）")
    ap.add_argument("--no-snapshot", action="store_true",
                    help="不写 work/model-catalog.json（pool-guard 第 9b 条用它对照）")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    key = args.api_key
    if not key:
        cfg_path = args.config or os.path.join(root, "config", "config.json")
        try:
            with open(cfg_path, encoding="utf-8") as fh:
                key = (json.load(fh) or {}).get("api_key") or ""
        except OSError as e:
            sys.stderr.write("[x] 读不到 %s：%s\n" % (cfg_path, e))
            sys.stderr.write("    先跑 scripts/install.sh 生成配置，或用 --api-key 直接给密钥\n")
            return 2
    if not key:
        sys.stderr.write("[x] api_key 为空：网关没开鉴权？或配置里就是空值\n")
        return 2

    # 目录是**解析名字用**的，不是必须的：--models 直接给全 id 时目录拉不到也能测。
    catalog, catalog_err = [], ""
    try:
        catalog = fetch_catalog(args.base_url, key, min(args.timeout, 30))
    except Exception as e:
        catalog_err = str(e)

    # 顺手落一份快照给 pool-guard 第 9b 条对照（见 save_catalog_snapshot 的注释）。
    # --no-snapshot 关掉它：只读跑法（CI/审计）不该往仓库里写文件。
    if catalog and not args.no_snapshot:
        saved = save_catalog_snapshot(root, catalog)
        if saved:
            print("模型目录快照：%s（%d 条）" % (
                os.path.relpath(saved, root), len(catalog_ids(catalog))))

    ids = catalog_ids(catalog)
    if args.models:
        targets = resolve_targets(args.models.split(","), ids)
    else:
        if not ids:
            sys.stderr.write("[x] 拉不到模型目录（%s），也没传 --models\n" % catalog_err)
            sys.stderr.write("    检查服务是否在跑：curl %s/healthz\n" % args.base_url)
            return 2
        targets = ids

    if not targets:
        sys.stderr.write("[x] 没有要测的模型\n")
        return 2

    conc = max(1, args.concurrency)
    repeat = max(1, args.repeat)
    print("模型身份自检：%d 个模型 × %d 次，并发 %d，间隔 %.1fs"
          % (len(targets), repeat, conc, args.interval))
    if catalog_err:
        print("  ! 模型目录拉取失败（%s），按 --models 原样测" % catalog_err)
    print("  问法：%s" % QUESTION)
    print()

    pacer = Pacer(args.interval)
    # 用 monotonic 而不是 time.time() 量耗时：实测这台机器（WSL）的系统时钟会被
    # 校正，`time.time()` 差值算出过 **-8.9s** 的负耗时。monotonic 不受墙钟跳变影响，
    # 这也是 Pacer 里用它的同一个理由。
    started = time.monotonic()
    if conc == 1:
        results = [check_one(m, args.base_url, key, pacer, args.timeout, repeat)
                   for m in targets]
    else:
        # 并发下也保留输入顺序：报告要能一行行对着名单看，乱序等于没法复核。
        with ThreadPoolExecutor(max_workers=conc) as ex:
            results = list(ex.map(
                lambda m: check_one(m, args.base_url, key, pacer, args.timeout, repeat),
                targets))
    elapsed = time.monotonic() - started

    cr = price_of(None)
    rows, total_pt, total_ct, total_ch = [], 0, 0, 0
    total_money, unpriced = 0.0, []
    for r in results:
        cost, priced = money_of(cr, r["model"], r["pt"], r["ct"], r["ch"])
        total_pt += r["pt"]
        total_ct += r["ct"]
        total_ch += r["ch"]
        if priced:
            total_money += cost
        else:
            unpriced.append(r["model"])
        rows.append((r, cost, priced))

    # 表格：列宽按内容算，中文按 2 列
    head = ("模型", "回答", "判定", "tokens", "费用(元)")
    body = []
    for r, cost, priced in rows:
        money = "未收录" if not priced else ("%.6f" % cost)
        # 多次采样时把不同回答拼起来（去重），让人一眼看到「它自己都说不准」
        uniq = []
        for a in r["answers"]:
            a = clip(a) or "—"
            if a not in uniq:
                uniq.append(a)
        body.append((r["model"], " / ".join(uniq) or "—", r["symbol"],
                     "%d" % (r["pt"] + r["ct"]), money))
    widths = [max(dwidth(head[i]), max((dwidth(b[i]) for b in body), default=0))
              for i in range(len(head))]
    print("  ".join(pad(head[i], widths[i]) for i in range(len(head))))
    print("  ".join("-" * widths[i] for i in range(len(head))))
    for b in body:
        print("  ".join(pad(b[i], widths[i]) for i in range(len(head))))

    # 判定说明单独列：塞进表格会把表撑到没法读，而 ✗ 的理由恰恰是最该看清的。
    bad = [r for r in results if r["symbol"] == "✗"]
    unknown = [r for r in results if r["symbol"] == "?"]
    if bad:
        print()
        print("✗ 不匹配（%d 个）：" % len(bad))
        for r in bad:
            print("  %-38s %s" % (r["model"], r["detail"]))
    if unknown:
        print()
        print("? 未识别（%d 个，不算失败，但这条记录证明不了什么）：" % len(unknown))
        for r in unknown:
            print("  %-38s %s" % (r["model"], r["detail"]))

    print()
    print("合计：%d 个模型，✓ %d / ✗ %d / ? %d，耗时 %.1fs"
          % (len(results), len(results) - len(bad) - len(unknown), len(bad), len(unknown), elapsed))
    if repeat == 1:
        print("  注意：每个模型只问了 1 次。模型自报本身可能不稳定"
              "（实测 DeepSeek 连问三次答「Claude / Claude / DeepSeek」），")
        print("        所以这里出现的 ✗ 只是线索，不是结论。要定性请加 --repeat 3。")
    print("token：输入 %d + 输出 %d = %d（缓存命中 %d）"
          % (total_pt, total_ct, total_pt + total_ct, total_ch))
    if cr is None:
        print("费用：算不出（scripts/cost_report.py 导入失败），只有 token 数")
    else:
        line = "费用：%.6f 元（按 scripts/cost_report.py 的官方公式与 5 折口径）" % total_money
        if unpriced:
            line += "；另有 %d 个模型官方价表未收录，金额未计入：%s" % (
                len(unpriced), ", ".join(unpriced))
        print(line)

    return 0 if not bad else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.stderr.write("\n[!] 中断：已发出的请求照常扣费，未测的模型跳过\n")
        sys.exit(130)
