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
  var RATE = %s;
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
  // 额度构成页：面额/剩余/已用 三列是原始积分，要换算
  function fixPackageCells() {
    var view = document.getElementById('view-packages');
    if (!view || view.hidden) return;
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
          if (!txt || txt.indexOf('\u00a5') >= 0 || !/^\d+$/.test(txt)) continue;
          td.textContent = '\u00a5' + yuan(txt);
        }
      }
    }
  }

  document.addEventListener('DOMContentLoaded', function () {
    fixLabels(document.body);
    // 面板是动态渲染的，切视图后要再扫一次
    var mo = new MutationObserver(function () {
      fixLabels(document.body);
      fixPackageCells();
    });
    mo.observe(document.body, { childList: true, subtree: true });
    fixPackageCells();
  });
})();
""" % CREDIT_TO_YUAN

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
