#!/usr/bin/env python3
"""企业网关 session_id 注入壳：127.0.0.1:7865 -> 127.0.0.1:7864

为什么需要：企业租户网关 console.enterprise.trae.cn 强制要求每个 llm_utils_chat
请求带 session_id，缺失直接回 200+event:error code=4001；而 traework2api-panel
不发送这个字段，OpenAI 客户端也不会发。

实测（2026-12-03）：
  - session_id 内容不重要（随机 UUID 即可），缓存按 prompt 前缀命中
  - 经本壳后：首次 cache_read=0，第二次 28032/28044 = 99.9%，扣费 0.78 -> 0.08

另外挂一个只读的成本看板：GET /cost（页面）与 GET /cost/api（JSON）。
数据来自网关的 /panel/api/usage，按官方价格表换算成金额。
不进入 /v1 路径，不影响客户端。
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
LISTEN_PORT = int(os.environ.get("TW2API_SHIM_PORT", "7865"))
MAX_BODY = 64 * 1024 * 1024
PASS_HEADERS = {"authorization", "x-api-key", "content-type", "accept", "user-agent",
                "anthropic-version", "anthropic-beta", "openai-beta"}
CHUNK = 64 * 1024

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

# 注入到面板 app.js 末尾的补丁：把额度列与合计卡从积分改成元。
# 用「包一层原函数」的方式，不改上游代码本身；上游函数改名则补丁自动失效（回退显示积分）。
PANEL_PATCH = """
/* ---- trae-pool-gateway: 积分 → 元 ---- */
(function () {
  var RATE = __RATE__;
  function yuan(v) {
    var n = Number(v || 0) * RATE;
    return n >= 100 ? n.toFixed(0) : (n >= 1 ? n.toFixed(2) : n.toFixed(3));
  }
  // 额度列：把「472/500」渲染成「¥37.76/¥40.00」
  if (typeof credCell === 'function') {
    var _credCell = credCell;
    credCell = function (a) {
      a = a || {};
      if (a.realm === 'intl' || a.credit_unit === 'usd') return _credCell(a);
      var cur = Number(a.credits || 0);
      var tot = Number(a.credits_total || 0);
      return '<div class="n">\u00a5' + yuan(cur) +
        (tot > 0 ? '<span class="tot">/\u00a5' + yuan(tot) + '</span>' : '') + '</div>';
    };
  }
  // 合计卡：把「4720/5000」渲染成「¥377.6/¥400」
  document.addEventListener('DOMContentLoaded', function () {
    var el = document.getElementById('sCredits');
    if (!el) return;
    var obs = new MutationObserver(function () {
      var txt = el.textContent || '';
      if (txt.indexOf('\u00a5') === 0 || txt === '-' || !txt) return;
      var parts = txt.split('/');
      el.textContent = '\u00a5' + yuan(parts[0]) +
        (parts[1] ? '/\u00a5' + yuan(parts[1]) : '');
    });
    obs.observe(el, { childList: true, characterData: true, subtree: true });
  });

  // 文案：数据已换成元，标签也要跟着改（否则「积分合计 ¥394/¥400」自相矛盾）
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
    ['积分≈', '额度≈'],
    ['估算积分', '估算费用(元)'],
    ['剩余积分', '剩余额度'],
    ['每月登录积分', '每月登录额度'],
    ['积分', '额度']
  ];
  function fixLabels(root) {
    var w = document.createTreeWalker(root || document.body, NodeFilter.SHOW_TEXT);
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

  // 官方价格表（元/百万 tokens）：输入 / 输出 / 缓存命中
  // 来源 docs/12-billing.md，企业网关不返回 credit_rate，用这个补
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

  // 模型页「倍率」列：企业网关不返回 credit_rate（全 None），改用官方单价
  function fixModelRate() {
    var view = document.getElementById('view-models');
    if (!view) return;
    var tb = view.querySelector('table');
    if (!tb) return;
    var headRow = tb.querySelector('tr');
    if (!headRow) return;
    var ths = headRow.querySelectorAll('th');
    var rateCol = -1;
    for (var i = 0; i < ths.length; i++) {
      var thTxt = ths[i].textContent.trim();
      if (thTxt.indexOf('倍率') >= 0 || thTxt.indexOf('单价') >= 0) { rateCol = i; break; }
    }
    if (rateCol < 0) return;
    // 表头只在还是「倍率」时改一次（写 DOM 会触发 observer，必须幂等）
    if (ths[rateCol].textContent.trim().indexOf('倍率') >= 0) {
      ths[rateCol].textContent = '单价 元/百万';
      ths[rateCol].title = '输入 / 输出 / 缓存命中，单位元每百万 tokens（官方价目表）';
    }
    var rows = tb.querySelectorAll('tbody tr');
    for (var r = 0; r < rows.length; r++) {
      var tds = rows[r].children;
      if (!tds[rateCol]) continue;
      // 模型 id 的取法：优先找单元格里的子元素（code / .id / [data-id]），
      // 否则用启发式——cn: 后面遇到「大写字母开头的重复段」就截断
      // （单元格文本形如 "cn:Doubao-Seed-EvolvingDoubao-Seed-Evolving推理"，
      //   贪婪正则会吃成不存在的名字）
      var found = null;
      for (var c = 0; c < tds.length && !found; c++) {
        var cell = tds[c];
        var sub = cell.querySelector('code, .id, .mid, [data-id]');
        if (sub) {
          var sv = (sub.getAttribute && sub.getAttribute('data-id')) || sub.textContent || '';
          var sm = sv.match(/cn:[A-Za-z0-9._\-]+/);
          if (sm) { found = sm[0]; break; }
        }
        var cellTxt = cell.textContent || '';
        var idx = cellTxt.indexOf('cn:');
        if (idx < 0) continue;
        var rest = cellTxt.slice(idx + 3);
        // 逐字符累积，遇到「已出现过的片段重新开始」就停
        var acc = '';
        for (var k = 0; k < rest.length; k++) {
          var ch = rest[k];
          if (!/[A-Za-z0-9._\-]/.test(ch)) break;
          acc += ch;
          // 如果累积串的后半段等于前半段（重复），说明进入展示名了
          var half = Math.floor(acc.length / 2);
          if (acc.length >= 4 && acc.length % 2 === 0 &&
              acc.slice(0, half) === acc.slice(half)) {
            acc = acc.slice(0, half);
            break;
          }
        }
        if (acc) { found = 'cn:' + acc; }
      }
      if (!found) continue;
      var p = priceOf(found);
      if (!p) continue;
      var cur = (tds[rateCol].textContent || '').trim();
      // 只在是占位符时写，避免每次轮询都改 DOM 触发 observer 形成死循环
      if (cur !== '—' && cur !== '') continue;
      tds[rateCol].textContent = p[0] + ' / ' + p[1] + ' / ' + p[2];
      tds[rateCol].title = '输入 / 输出 / 缓存命中（元/百万 tokens）';
    }
  }

  // 额度构成页：面额/剩余/已用 三列是原始积分，要换算
  function fixPackageCells() {
    var view = document.getElementById('view-packages');
    if (!view) return;
    var tables = view.querySelectorAll('table');
    for (var ti = 0; ti < tables.length; ti++) {
      var tb = tables[ti];
      // 找表头里「面额」「剩余」「已用」的列序
      var headRow = tb.querySelector('tr');
      if (!headRow) continue;
      var ths = headRow.querySelectorAll('th');
      var cols = [];
      for (var i = 0; i < ths.length; i++) {
        var h = ths[i].textContent.trim();
        if (h === '面额' || h === '剩余' || h === '已用') cols.push(i);
      }
      if (!cols.length) continue;
      var rows = tb.querySelectorAll('tr');
      for (var r = 1; r < rows.length; r++) {
        var tds = rows[r].children;
        for (var c = 0; c < cols.length; c++) {
          var td = tds[cols[c]];
          if (!td) continue;
          var txt = (td.textContent || '').trim();
          if (!txt || txt.indexOf('\u00a5') >= 0 || !/^\\d+$/.test(txt)) continue;
          td.textContent = '\u00a5' + yuan(txt);
        }
      }
    }
  }

  document.addEventListener('DOMContentLoaded', function () {
    fixLabels(document.body);
    // 面板是动态渲染的，切视图后要再扫一次
    var mo = new MutationObserver(function () {
      // 只做文本替换：它自身幂等（替换后才不会再有匹配），不会引发循环
      fixLabels(document.body);
    });
    mo.observe(document.body, { childList: true, subtree: true });
    fixPackageCells();
    fixModelRate();
    // 兜底：切视图时表格是重新渲染的，MutationObserver 不一定在渲染后触发
    setInterval(function () {
      try { fixModelRate(); } catch (e) {}
      try { fixPackageCells(); } catch (e) {}
    }, 800);
  });
})();
""".replace("__RATE__", str(CREDIT_TO_YUAN))

# 免登录补丁：把 key 写进 localStorage，面板就不会弹密钥门。
# 只在 Key 非空时注入；写入失败（浏览器禁存储）时静默回退到手动输入。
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

    def log_message(self, fmt, *args):  # 安静模式：只在启动时打印
        pass

    def _relay(self, method):
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            self.send_error(413)
            return
        body = self.rfile.read(length) if length else b""

        ctype = self.headers.get("Content-Type", "")
        if body and "json" in ctype.lower():
            try:
                obj = json.loads(body)
                if isinstance(obj, dict) and not obj.get("session_id"):
                    obj["session_id"] = str(uuid.uuid4())
                    body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            except Exception as exc:  # 非 JSON 原样转发
                sys.stderr.write(f"[tenant-shim] body parse skipped: {exc}\n")

        headers = {}
        for k, v in self.headers.items():
            if k.lower() in PASS_HEADERS:
                headers[k] = v
        headers["Content-Type"] = ctype or "application/json"
        headers["Content-Length"] = str(len(body))
        headers.pop("Transfer-Encoding", None)

        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=600)
            conn.request(method, self.path, body=body, headers=headers)
            resp = conn.getresponse()
        except Exception as exc:
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(json.dumps({"error": {"message": f"shim upstream error: {exc}"}}).encode())
            return

        self.send_response(resp.status)
        self.send_header("Content-Type", resp.getheader("Content-Type", "application/json"))
        for extra in ("Cache-Control",):
            val = resp.getheader(extra)
            if val:
                self.send_header(extra, val)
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

    def do_POST(self):
        self._relay("POST")

    # ---------- 成本看板（只读）----------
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

    # ---------- 面板 app.js 改写（积分 → 元）----------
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
            sys.stderr.write(f"[tenant-shim] panel patch failed: {exc}\n")
            self._relay("GET")

    def do_GET(self):
        p = urlparse(self.path).path.rstrip("/")
        if p in ("/cost", "/cost/api"):
            self._serve_cost()
            return
        # 只改写面板的 app.js，其余原样转发
        if p == "/panel/app.js":
            self._serve_panel_js()
            return
        self._relay("GET")


def main():
    srv = ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler)
    print(f"[tenant-shim] http://{LISTEN_HOST}:{LISTEN_PORT}  ->  gateway {UPSTREAM_HOST}:{UPSTREAM_PORT}", flush=True)
    print(f"[tenant-shim]   /v1/*   API（自动补 session_id）", flush=True)
    print(f"[tenant-shim]   /cost   成本看板", flush=True)
    print(f"[tenant-shim]   /panel/ 上游面板（积分已改显示为元）", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    threading.excepthook = lambda a: sys.stderr.write(f"[tenant-shim] thread error: {a.exc_value}\n")
    main()
