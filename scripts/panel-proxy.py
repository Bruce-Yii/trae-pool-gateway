#!/usr/bin/env python3
"""面板代理：127.0.0.1:7866

职责（全部是面板相关，和模型流量完全隔离）：
  - 代理 /panel/app.js 并注入补丁（积分→元、免登录、模型单价、用量页真实花费）
  - /cost 成本看板

为什么单独一个进程：改补丁要重启进程。之前补丁和 session_id 注入在同一个
进程（7865），重启就把 DSH 的模型请求打断了。拆开后重启本进程不影响模型。

上游面板是 Go 二进制里 go:embed 的静态页，改不了源文件，只能在这一层代理改写。
"""
import http.client
import json
import os
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT = int(os.environ.get("TW2API_PORT", "7864"))
LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = int(os.environ.get("TW2API_PANEL_PORT", "7866"))
MAX_BODY = 64 * 1024 * 1024
CHUNK = 64 * 1024
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
              "te", "trailers", "transfer-encoding", "upgrade", "host"}

# 积分 → 元 换算（企业版：每席位 500 积分 = 40 元）
CREDIT_TO_YUAN = 0.08

def panel_api_key():
    """读本机 config/config.json 的 api_key，用于面板免登录。读不到返回空。"""
    try:
        cfg_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "config", "config.json")
        with open(os.path.abspath(cfg_path), encoding="utf-8") as fh:
            return json.load(fh).get("api_key", "") or ""
    except Exception:
        return ""

PANEL_PATCH = """
/* ---- trae-pool-gateway: 面板补丁（金额换算已在 API 层完成，这里只做非金额项）---- */
(function () {
  // 官方价格表（元/百万 tokens）：输入 / 输出 / 缓存命中
  // 企业网关不返回 credit_rate，模型页「倍率」列全是 —，用这个补
  var PRICE = {
    'Doubao-Seed-Evolving': [6, 30, 1.2],
    'Doubao-Seed-2.1-Pro-0915': [6, 30, 1.2],
    'Doubao-Seed-2.1-pro': [6, 30, 1.2],
    'Doubao-Seed-2.1-Turbo': [3, 15, 0.6],
    'Doubao-Seed-2.1-turbo': [3, 15, 0.6],
    'Step-5-Preview': [7, 20, 0.35],
    'Step-5': [7, 20, 0.7],
    'GLM-5.4': [8, 28, 2],
    'GLM-5.3-FlashX': [2, 7, 0.57],
    'GLM-5.3-Flash': [0.8, 2.8, 0.23],
    'GLM-5.3': [8, 28, 2],
    'MiniMax-M3.1-Flash': [1, 4, 0.1],
    'MiniMax-M3': [2.1, 8.4, 0.42],
    'Qwen4-Max': [10, 30, 0.5],
    'Qwen3.8-Max': [12, 36, 2.4],
    'Kimi-K3.1-Pro-Highspeed': [26, 136, 1.3],
    'Kimi-K3.1-Pro': [13, 68, 1.3],
    'Kimi-K3': [20, 100, 2],
    'Kimi-K2.8-Preview': [6.5, 27, 1.7],
    'MiMo-V2.6-Pro': [3, 6, 0.025],
    'MiMo-V2.6-Flash': [1, 2, 0.02],
    'DeepSeek-V4.1-Flash-1017': [2, 8, 0.04],
    'DeepSeek-V4.1-Flash': [2, 8, 0.04],
    'DeepSeek-V4-Pro': [9, 27, 0.3],
    'DeepSeek-V4-Flash': [2, 8, 0.04]
  };
  function priceOf(name) {
    if (!name) return null;
    var n = String(name).replace(/^cn:/i, '').replace(/-max$/, '').replace(/__dev$/, '');
    if (PRICE[n]) return PRICE[n];
    var low = n.toLowerCase();
    for (var k in PRICE) {
      if (k.toLowerCase() === low) return PRICE[k];
      if (low.indexOf(k.toLowerCase()) === 0) return PRICE[k];
    }
    return null;
  }

  // 文案：积分 → 额度（金额本身已由 API 换算，这里只改字）
  var TEXT_MAP = [
    ['积分构成', '额度构成'],
    ['积分合计', '额度合计'],
    ['积分到期提醒', '额度到期提醒'],
    ['全部刷新积分', '全部刷新额度'],
    ['该日到期」= 那天真正作废的积分', '该日到期」= 那天真正作废的额度'],
    ['周期刷新积分', '周期刷新额度'],
    ['按积分比例加成', '按额度比例加成'],
    ['窗口内到期的积分优先消耗', '窗口内到期的额度优先消耗'],
    ['积分到期分布', '额度到期分布'],
    ['积分≈', '实际花费(元)'],
    ['估算积分', '估算费用(元)'],
    ['剩余积分', '剩余额度'],
    ['每月登录积分', '每月登录额度'],
    ['按官方单价推算，不是上游回报值', '按账号余额变化计算'],
    ['积分', '额度']
  ];
  function fixLabels() {
    var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    var n;
    while ((n = w.nextNode())) {
      var t = n.nodeValue;
      if (!t || t.indexOf('积分') < 0) continue;
      var changed = t;
      for (var i = 0; i < TEXT_MAP.length; i++) {
        if (changed.indexOf(TEXT_MAP[i][0]) >= 0) {
          changed = changed.split(TEXT_MAP[i][0]).join(TEXT_MAP[i][1]);
        }
      }
      if (changed !== t) n.nodeValue = changed;
    }
  }

  // 模型页：倍率列改成官方单价（网关不返回 credit_rate）
  function fixModelRate() {
    var view = document.getElementById('view-models');
    if (!view) return;
    var tb = view.querySelector('table');
    if (!tb) return;
    var ths = tb.querySelector('tr').querySelectorAll('th');
    var rateCol = -1;
    for (var i = 0; i < ths.length; i++) {
      var t = ths[i].textContent.trim();
      if (t.indexOf('倍率') >= 0 || t.indexOf('单价') >= 0) { rateCol = i; break; }
    }
    if (rateCol < 0) return;
    if (ths[rateCol].textContent.trim().indexOf('倍率') >= 0) {
      ths[rateCol].textContent = '单价 元/百万';
      ths[rateCol].title = '输入 / 输出 / 缓存命中（元/百万 tokens）';
    }
    var rows = tb.querySelectorAll('tbody tr');
    for (var r = 0; r < rows.length; r++) {
      var tds = rows[r].children;
      if (!tds[rateCol]) continue;
      var cur = (tds[rateCol].textContent || '').trim();
      if (cur !== '—' && cur !== '') continue;
      var found = null;
      for (var c = 0; c < tds.length && !found; c++) {
        var sub = tds[c].querySelector('code, .nm, [data-id]');
        var sv = sub ? ((sub.getAttribute && sub.getAttribute('data-id')) || sub.textContent || '') : '';
        var sm = sv.match(/cn:[A-Za-z0-9._\-]+/);
        if (sm) { found = sm[0]; break; }
      }
      if (!found) continue;
      var p = priceOf(found);
      if (!p) continue;
      tds[rateCol].textContent = p[0] + ' / ' + p[1] + ' / ' + p[2];
    }
  }

  // ---- 覆盖 fmtCredits：金额统一输出「¥X.XX」----
  // 上游原实现只输出裸数字，且 0 显示「—」。
  // 数据层已经把值换算成元，所以这里只负责加货币符号 + 统一精度。
  if (typeof fmtCredits === 'function') {
    fmtCredits = function (v) {
      var n = Number(v);
      if (!isFinite(n)) n = 0;
      // 0 也显示 ¥0.00：真实花费为 0 就是 0，不是「没有数据」
      var s;
      if (n >= 100) s = n.toFixed(1);
      else if (n >= 1) s = n.toFixed(2);
      else s = n.toFixed(3);
      return '\u00a5' + s;
    };
  }

  // ---- 额度合计：格式化成「¥X.XX/¥Y.YY」----
  function fixSum() {
    var el = document.getElementById('sCredits');
    if (!el) return;
    var t = (el.textContent || '').trim();
    if (!t) return;
    var parts = t.split('/');
    var a = parseFloat(parts[0]);
    var b = parts[1] ? parseFloat(parts[1]) : NaN;
    if (isNaN(a)) return;
    var fixed = '\u00a5' + a.toFixed(2) + (isNaN(b) ? '' : '/\u00a5' + b.toFixed(2));
    if (t !== fixed) el.textContent = fixed;
  }

  // ---- 彻底移除 credits/额度 体系（数据失效，留着只会误导）----
  // 只保留：token 数、费用（token×官方单价）、缓存命中率
  function purgeQuota() {
    // 1) 隐藏「额度合计」统计卡（找 .k 文本是「额度合计」的父级 .stat）
    var stats = document.querySelectorAll('.stat');
    for (var i = 0; i < stats.length; i++) {
      var st = stats[i];
      var k = st.querySelector('.k');
      if (k && k.textContent.trim() === '额度合计') {
        st.style.display = 'none';
      }
    }
    // 2) 隐藏「国际额度（美元）」卡片
    var usdBox = document.getElementById('sCreditsUsdBox');
    if (usdBox) {
      var p = usdBox.closest('.stat') || usdBox.parentElement;
      if (p) p.style.display = 'none';
    }
    // 3) 隐藏导航「额度构成」
    var navs = document.querySelectorAll('.nav a');
    for (var j = 0; j < navs.length; j++) {
      var a = navs[j];
      var t = (a.textContent || '').trim();
      if (t === '额度构成' || t === '积分构成') {
        a.style.display = 'none';
      }
    }
    // 4) 隐藏「额度」列（th 与 td 用同一套列索引，避免错位）
    // 只隐藏「额度」这一列；「实际花费(元)」是要保留的（那是 token 计费的真实金额）
    var tables = document.querySelectorAll('table');
    for (var ti = 0; ti < tables.length; ti++) {
      var tb = tables[ti];
      var headRow = tb.querySelector('tr');
      if (!headRow) continue;
      var ths = headRow.querySelectorAll('th');
      var cols = [];
      for (var h = 0; h < ths.length; h++) {
        var ht = (ths[h].textContent || '').trim();
        if (ht === '额度' || ht === '额度≈') {
          cols.push(h);
        }
      }
      if (!cols.length) continue;
      for (var c = 0; c < cols.length; c++) {
        ths[cols[c]].style.display = 'none';
      }
      var rows = tb.querySelectorAll('tbody tr');
      for (var r = 0; r < rows.length; r++) {
        var tds = rows[r].children;
        for (var c2 = 0; c2 < cols.length; c2++) {
          if (tds[cols[c2]]) tds[cols[c2]].style.display = 'none';
        }
      }
    }
    // 5) 隐藏「额度到期提醒」整块
    // 容器 class 是 .box（不是 .card），h3 文本含「额度到期提醒」
    var h3s = document.querySelectorAll('h3');
    for (var m = 0; m < h3s.length; m++) {
      var ht2 = (h3s[m].textContent || '');
      if (ht2.indexOf('额度到期提醒') >= 0 || ht2.indexOf('到期提醒') >= 0) {
        var box = h3s[m].closest('.box') || h3s[m].closest('.card') || h3s[m].parentElement;
        if (box) box.style.display = 'none';
      }
    }
    // 兜底：按表格特征找（表头含「该日到期」「日均需耗」）
    var allTables = document.querySelectorAll('table');
    for (var at = 0; at < allTables.length; at++) {
      var atb = allTables[at];
      var ah = atb.querySelector('tr');
      if (!ah) continue;
      var aht = ah.textContent || '';
      if (aht.indexOf('该日到期') >= 0 || aht.indexOf('日均需耗') >= 0) {
        var wrap = atb.closest('.box') || atb.closest('.tbl-wrap') || atb.parentElement;
        if (wrap) wrap.style.display = 'none';
      }
    }
    // 6) 隐藏「全部刷新额度」按钮（credits 刷不新，点了没用）
    var btn = document.getElementById('btnBalanceAll');
    if (btn) btn.style.display = 'none';
    // 7) 账号卡的剩余/总额（credCell 输出的 td.cred）→ 隐藏整列
    var credTds = document.querySelectorAll('td.cred');
    for (var q = 0; q < credTds.length; q++) {
      credTds[q].style.display = 'none';
    }
    var credThs = document.querySelectorAll('th.cred, th[data-col="cred"]');
    for (var w2 = 0; w2 < credThs.length; w2++) {
      credThs[w2].style.display = 'none';
    }
  }

  // ---- 账号池页顶部插入「已花费用」卡（不用翻到用量页）----
  function injectCostCard() {
    var stats = document.querySelector('#view-accounts .stats');
    if (!stats) return;
    if (document.getElementById('pgwCostCard')) return;   // 已插入

    var card = document.createElement('div');
    card.className = 'stat';
    card.id = 'pgwCostCard';
    card.innerHTML = '<div class="v c-warn" id="pgwCostVal">…</div>' +
                     '<div class="k">已花费用（元）</div>';
    stats.appendChild(card);

    // 拉真实费用
    try {
      var key = localStorage.getItem('tw2a_key') || '';
      fetch('/panel/api/usage', { headers: { 'Authorization': 'Bearer ' + key } })
        .then(function (r) { return r.json(); })
        .then(function (d) {
          var v = (d.totals || {}).credits;
          var el = document.getElementById('pgwCostVal');
          if (el && v != null) {
            el.textContent = '\u00a5' + Number(v).toFixed(2);
            el.title = 'token × 官方单价（活动 5 折）';
          }
        })
        .catch(function () {});
    } catch (e) {}
  }

  document.addEventListener('DOMContentLoaded', function () {
    fixLabels();
    fixSum();
    purgeQuota();
    injectCostCard();
    setInterval(function () {
      purgeQuota();
      injectCostCard();
    }, 1500);
    setInterval(fixSum, 800);
    // sCredits 被上游异步重写：直接盯这个节点，任何变化立刻修正
    var sumEl = document.getElementById('sCredits');
    if (sumEl) {
      var sumObs = new MutationObserver(function () { fixSum(); });
      sumObs.observe(sumEl, { childList: true, characterData: true, subtree: true });
    }
    var mo = new MutationObserver(function () { fixLabels(); });
    mo.observe(document.body, { childList: true, subtree: true });
    setInterval(function () {
      try { fixModelRate(); } catch (e) {}
    }, 1200);
  });
})();
"""

AUTOLOGIN_PATCH = """
/* ---- trae-pool-gateway: 面板免登录 ---- */
(function () {
  try {
    var KEY = %s;
    if (!KEY) return;
    localStorage.setItem('tw2a_key', KEY);
  } catch (e) {}
})();
"""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    # ---------- 成本看板 ----------
    def _serve_cost(self):
        try:
            sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
            import cost_report
            rep = cost_report.build_report()
            path = urlparse(self.path).path.rstrip("/")
            if path.endswith("/api"):
                body = json.dumps(rep, ensure_ascii=False, default=str).encode("utf-8")
                ctype = "application/json; charset=utf-8"
            else:
                body = cost_report.render_html(rep).encode("utf-8")
                ctype = "text/html; charset=utf-8"
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        except Exception as exc:
            msg = f"成本看板生成失败：{exc}".encode("utf-8")
            self.send_response(500)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)

    # ---------- 面板 app.js 改写 ----------
    def _serve_panel_js(self):
        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=30)
            conn.request("GET", self.path)
            resp = conn.getresponse()
            body = resp.read()
            conn.close()
            if resp.status != 200:
                self.send_response(resp.status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            text = body.decode("utf-8", "ignore")
            key = panel_api_key()
            auto = (AUTOLOGIN_PATCH % json.dumps(key)) if key else ""
            patched = text + "\n" + auto + "\n" + PANEL_PATCH
            out = patched.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/javascript; charset=utf-8")
            self.send_header("Content-Length", str(len(out)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(out)
        except Exception as exc:
            sys.stderr.write(f"[panel-proxy] patch failed: {exc}\n")
            self._proxy("GET")

    # ---------- 数据层计费（token × 官方单价）----------
    # 官方价格表（元/百万 tokens）：输入 / 输出 / 缓存命中
    PRICE = {
        "Doubao-Seed-Evolving": (6, 30, 1.2),
        "Doubao-Seed-2.1-Pro-0915": (6, 30, 1.2),
        "Doubao-Seed-2.1-pro": (6, 30, 1.2),
        "Doubao-Seed-2.1-Turbo": (3, 15, 0.6),
        "Doubao-Seed-2.1-turbo": (3, 15, 0.6),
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
        "DeepSeek-V4-Pro": (9, 27, 0.3),
        "DeepSeek-V4-Flash": (2, 8, 0.04),
    }
    # 企业版限时活动：套餐内用量 5 折
    DISCOUNT = 0.5

    @classmethod
    def _price_of(cls, model):
        """按模型名查官方单价，找不到返回 None。"""
        n = str(model or "").strip()
        for p in ("cn:", "CN:", "intl:"):
            if n.startswith(p):
                n = n[len(p):]
        n = n.replace("-max", "").replace("__dev", "")
        if n in cls.PRICE:
            return cls.PRICE[n]
        low = n.lower()
        for k, v in cls.PRICE.items():
            if k.lower() == low:
                return v
        for k, v in sorted(cls.PRICE.items(), key=lambda x: -len(x[0])):
            if low.startswith(k.lower()):
                return v
        return None

    @classmethod
    def _cost_of(cls, model, prompt, completion, cache):
        """官方公式算钱（元）。缓存命中不会超过输入。"""
        p = cls._price_of(model)
        if not p:
            return None
        cache = min(cache or 0, prompt or 0)
        miss = (prompt or 0) - cache
        return (miss * p[0] + (completion or 0) * p[1] + cache * p[2]) / 1_000_000

    def _spent_by_token(self):
        """按 token × 官方单价算总花费（元，含 5 折）。"""
        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=20)
            conn.request("GET", "/panel/api/usage",
                         headers={"Authorization": "Bearer " + panel_api_key()})
            usage = json.loads(conn.getresponse().read())
            conn.close()
            total = 0.0
            for m in usage.get("by_model", []):
                c = self._cost_of(m.get("key", ""),
                                  m.get("prompt_tokens", 0),
                                  m.get("completion_tokens", 0),
                                  m.get("cache_hit_tokens", 0))
                if c:
                    total += c * self.DISCOUNT
            return {}, round(total, 2)
        except Exception as exc:
            sys.stderr.write("[panel-proxy] spent_by_token failed: %s\n" % exc)
            return {}, 0.0

    def _account_tokens(self):
        """各账号 token 占比（分摊总花费）。返回 {uid: share}。"""
        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=20)
            conn.request("GET", "/panel/api/usage",
                         headers={"Authorization": "Bearer " + panel_api_key()})
            usage = json.loads(conn.getresponse().read())
            conn.close()
            accs = usage.get("by_account", [])
            total = sum(float(a.get("prompt_tokens") or 0) + float(a.get("completion_tokens") or 0)
                        for a in accs)
            if not total:
                return {}
            return {str(a.get("key")): (float(a.get("prompt_tokens") or 0) +
                                        float(a.get("completion_tokens") or 0)) / total
                    for a in accs}
        except Exception as exc:
            sys.stderr.write("[panel-proxy] account_tokens failed: %s\n" % exc)
            return {}
    def _real_spending(self):
        """返回 (uid → 元, 总额元)。真实花费 = (credits_total - credits) × 0.08。"""
        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=20)
            conn.request("GET", "/panel/api/overview",
                         headers={"Authorization": "Bearer " + panel_api_key()})
            ov = json.loads(conn.getresponse().read())
            conn.close()
            real, total = {}, 0.0
            for a in ov.get("accounts", []):
                cur = float(a.get("credits") or 0)
                tot = float(a.get("credits_total") or 0)
                if tot > 0:
                    spent = round((tot - cur) * CREDIT_TO_YUAN, 2)
                    real[str(a.get("uid"))] = spent
                    total += spent
            return real, round(total, 2)
        except Exception as exc:
            sys.stderr.write(f"[panel-proxy] real_spending failed: {exc}\n")
            return {}, 0.0

    def _rewrite_panel_api(self, path, body_bytes):
        """把面板 API 里的金额字段换成按 token × 官方单价算出的真实费用。

        企业版计费方式：token × 模型单价（不是积分换算）。
        官方公式：费用 = (输入−缓存) × 输入单价 + 输出 × 输出单价 + 缓存 × 缓存单价
        单价见 PRICE，单位元/百万 tokens；活动期 5 折。
        """
        try:
            data = json.loads(body_bytes)
        except Exception:
            return body_bytes

        try:
            if path == "/panel/api/usage":
                # 计费：token × 官方单价（唯一能用官方 xlsx 验证的算法）
                # 公式：(输入−缓存)×输入单价 + 输出×输出单价 + 缓存×缓存单价
                models = data.get("by_model", [])
                total = 0.0
                for m in models:
                    c = self._cost_of(m.get("key", ""),
                                      m.get("prompt_tokens", 0),
                                      m.get("completion_tokens", 0),
                                      m.get("cache_hit_tokens", 0))
                    if c is None:
                        c = 0.0
                    m["credits"] = round(c * self.DISCOUNT, 4)
                    total += c * self.DISCOUNT
                data.setdefault("totals", {})["credits"] = round(total, 2)

                # 按账号分摊：用 token 占比（账号维度没有模型信息，只能按量分摊）
                accs = data.get("by_account", [])
                tsum = sum(float(a.get("prompt_tokens") or 0) + float(a.get("completion_tokens") or 0)
                           for a in accs)
                for a in accs:
                    share = ((float(a.get("prompt_tokens") or 0) + float(a.get("completion_tokens") or 0))
                             / tsum) if tsum else 0
                    a["credits"] = round(total * share, 4)

                # 按小时分摊
                series = data.get("series", [])
                ssum = sum(float(x.get("prompt_tokens") or 0) + float(x.get("completion_tokens") or 0)
                           for x in series)
                for x in series:
                    share = ((float(x.get("prompt_tokens") or 0) + float(x.get("completion_tokens") or 0))
                             / ssum) if ssum else 0
                    x["credits"] = round(total * share, 4)

            elif path == "/panel/api/overview":
                # 额度按 token 成本反推，不用失效的 credits 计数器
                # 理由：10 个号 refresh 全 401，credits 是旧值
                #      实测 3 小时消耗 1.97 亿 token 而 credits 一分未掉
                # 每号总额 = credits_total × 0.08（500 积分 = 40 元）
                # 每号已用 = 该号 token 成本（按 token 占比分摊总成本）
                spent_by_uid, total_spent = self._spent_by_token()

                accs = data.get("accounts", [])
                # 总额（元）
                total_quota = 0.0
                for a in accs:
                    tot = float(a.get("credits_total") or 0)
                    total_quota += tot * CREDIT_TO_YUAN

                # 按账号分摊已用（用 by_account 的 token 量占比）
                usage_tokens = self._account_tokens()

                for a in accs:
                    uid = str(a.get("uid", ""))
                    tot = float(a.get("credits_total") or 0) * CREDIT_TO_YUAN
                    # 该号 token 占比 × 总花费
                    share = usage_tokens.get(uid, 0.0)
                    used = round(total_spent * share, 2) if total_spent else 0.0
                    a["credits"] = round(max(0.0, tot - used), 2)      # 剩余（元）
                    a["credits_total"] = round(tot, 2)                  # 总额（元）
                    a["expire_credits"] = a["credits"]                  # 到期额（元）

            elif path == "/panel/api/packages":
                items = data if isinstance(data, list) else data.get("items") or data.get("packages") or []
                for it in items:
                    for k in ("remain", "size"):
                        if k in it and it[k] is not None:
                            it[k] = round(float(it[k]) * 0.08, 2)
                    for pk in it.get("packages") or []:
                        for k in ("remain", "size"):
                            if k in pk and pk[k] is not None:
                                pk[k] = round(float(pk[k]) * 0.08, 2)
            else:
                return body_bytes

            return json.dumps(data, ensure_ascii=False).encode("utf-8")
        except Exception as exc:
            sys.stderr.write(f"[panel-proxy] rewrite {path} failed: {exc}\n")
            return body_bytes

    def _proxy(self, method):
        # 非法 Content-Length（abc / 负数）不能直接 int()，否则异常逃出 handler，
        # 进程可能被杀（2026-12-04 审计时实测，7865 因此挂掉）。
        raw = self.headers.get("Content-Length")
        try:
            length = int(raw) if raw else 0
        except (TypeError, ValueError):
            length = -1
        if length < 0:
            msg = b'{"error":{"message":"invalid Content-Length"}}'
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(msg)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(msg)
            self.close_connection = True
            return
        if length > MAX_BODY:
            self.send_error(413)
            return
        body = self.rfile.read(length) if length else b""
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
        headers["Content-Length"] = str(len(body))
        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=600)
            conn.request(method, self.path, body=body, headers=headers)
            resp = conn.getresponse()
        except Exception as exc:
            payload = json.dumps({"error": {"message": f"gateway unreachable: {exc}"}}).encode()
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        # 面板 API：读出全部内容 → 积分换算成元 → 再发
        _p = urlparse(self.path).path
        if _p in ("/panel/api/usage", "/panel/api/overview", "/panel/api/packages") and resp.status == 200:
            raw = resp.read()
            raw = self._rewrite_panel_api(_p, raw)
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)
            conn.close()
            self.close_connection = True
            return

        self.send_response(resp.status)
        for k, v in resp.getheaders():
            if k.lower() in HOP_BY_HOP or k.lower() == "content-length":
                continue
            self.send_header(k, v)
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            while True:
                chunk = resp.read(CHUNK)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            conn.close()
            self.close_connection = True

    def do_GET(self):
        p = urlparse(self.path).path.rstrip("/")
        if p in ("/cost", "/cost/api"):
            self._serve_cost()
            return
        if p == "/panel/app.js":
            self._serve_panel_js()
            return
        self._proxy("GET")

    def do_POST(self):
        self._proxy("POST")

    def do_HEAD(self):
        self._proxy("HEAD")


class PanelServer(ThreadingHTTPServer):
    """同 tenant-shim：backlog 默认 5 太小，wslrelay 积压会占满队列。

    2026-12-04 实测 Windows 侧访问超时、WSL 内部 200，根因就是 backlog。
    """

    request_queue_size = 256
    daemon_threads = True
    allow_reuse_address = True


def main():
    srv = PanelServer((LISTEN_HOST, LISTEN_PORT), Handler)
    print(f"[panel-proxy] http://{LISTEN_HOST}:{LISTEN_PORT} -> gateway {UPSTREAM_HOST}:{UPSTREAM_PORT}", flush=True)
    print(f"[panel-proxy]   /panel/  面板（积分→元、免登录）", flush=True)
    print(f"[panel-proxy]   /cost    成本看板", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    threading.excepthook = lambda a: sys.stderr.write(f"[panel-proxy] thread error: {a.exc_value}\n")
    main()
