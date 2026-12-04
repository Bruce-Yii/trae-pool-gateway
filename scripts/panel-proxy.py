#!/usr/bin/env python3
"""面板代理：127.0.0.1:7866（**正在退役，见 docs/panel-proxy-retire.md**）

现状：源码级补丁（`scripts/build-patched.sh`）已经能直接改上游 `app.js` /
`panel.go`，本文件的大部分职责因此不再必要。保留它只为两件事：
  1. `/cost` 独立看板（源码补丁没做这个，且它读的是网关 API，不进面板）
  2. 面板免登录（把 api_key 注入 localStorage；上游面板没有这个能力）

计费口径：本文件**不再自带任何价格表或公式**。所有金额换算一律
`import cost_report`，因为计费必须有唯一实现（见 scripts/cost_report.py 顶部）。

历史教训（不要再犯）：
  · 这里曾经有第三份价格表 + 一个凭空编造的「积分→元」换算系数。
    那个系数没有任何依据（用户从未提供过），且 credits 是坏计数器，
    用它算出的金额与官方 xlsx 差 2-3 倍。**已全部删除，不要以任何形式恢复。**
  · 这里曾经用「token 占比 × 总额」分摊账号费用，错 2-3 倍
    （缓存单价是未命中的 1/50）。**已改为读后端按桶累加的 credits_yuan。**
"""
import http.client
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT = int(os.environ.get("TW2API_PORT", "7864"))
LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = int(os.environ.get("TW2API_PANEL_PORT", "7866"))
MAX_BODY = 64 * 1024 * 1024
CHUNK = 64 * 1024
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
              "te", "trailers", "transfer-encoding", "upgrade", "host"}


_API_KEY_CACHE = {"key": None, "mtime": None}


def panel_api_key():
    """读本机 config/config.json 的 api_key，用于面板免登录。

    加 mtime 缓存：原来每次请求都读盘（一次 overview 改写读 2 次）。
    mtime 变了才重读，install/面板改配置后自然生效。

    读不到时**不再静默返回空** —— 返回空会让调用方继续改写，
    面板显示成「¥40/¥40 一分没花」，用户看不出异常。
    改为抛异常，由调用方回 503 并说明「读不到 config」。
    """
    cfg_path = os.path.abspath(
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "config", "config.json"))
    try:
        st = os.stat(cfg_path)
    except OSError as e:
        raise RuntimeError(f"读不到 {cfg_path}（{e.strerror}）—— 先跑 scripts/install.sh") from e

    if _API_KEY_CACHE["key"] is not None and _API_KEY_CACHE["mtime"] == st.st_mtime:
        return _API_KEY_CACHE["key"]

    try:
        with open(cfg_path, encoding="utf-8") as fh:
            key = json.load(fh).get("api_key", "") or ""
    except Exception as e:
        raise RuntimeError(f"解析 {cfg_path} 失败（{e}）—— 文件可能损坏，重跑 scripts/install.sh") from e

    if not key:
        raise RuntimeError(f"{cfg_path} 里 api_key 为空 —— 等于无鉴权，先跑 scripts/install.sh")

    _API_KEY_CACHE["key"] = key
    _API_KEY_CACHE["mtime"] = st.st_mtime
    return key


# 只保留免登录这一件事。所有「积分→元」「改文案」「隐藏列」的注入都删了——
# 那些已经由源码补丁在 app.js 里做完，代理再改一次就是双重改写
# （历史上正是这样把金额算了两遍，显示成 ¥31.56/¥32.00）。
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

    # ---------- 成本看板（计费唯一实现在 cost_report）----------
    def _serve_cost(self):
        try:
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
            msg = ("成本看板生成失败：%s" % exc).encode("utf-8")
            self.send_response(500)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)

    # ---------- 面板 app.js：只注入免登录 ----------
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
            # 读不到 key 就明确报错，不降级成「没有免登录补丁」——
            # 那样用户看到的是「面板要手输 Key」，而不是「config 坏了」。
            try:
                key = panel_api_key()
            except RuntimeError as exc:
                sys.stderr.write("[panel-proxy] %s\n" % exc)
                msg = ("/* trae-pool-gateway: 读不到 api_key —— %s */\n"
                       "console.error('面板代理读不到 config/config.json，金额与免登录都不可用');\n" % exc)
                out = msg.encode("utf-8")
                self.send_response(503)
                self.send_header("Content-Type", "application/javascript; charset=utf-8")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)
                return
            auto = (AUTOLOGIN_PATCH % json.dumps(key)) if key else ""
            # 补丁必须注入在**文件最前面**，不能追加到末尾。
            #
            # 上游 app.js 第 2146 行是 `document.addEventListener('DOMContentLoaded', boot)`，
            # boot() 里会调 storedKey() 读 localStorage。原来把补丁追加在文件末尾
            # （第 2149 行之后），执行顺序是「先注册 boot，再写 localStorage」——
            # DOMContentLoaded 可能在补丁执行前就触发，于是读到的还是空 key，
            # 面板照样弹「输入 API Key」。
            #
            # 前置注入后，localStorage 在 app.js 任何代码执行前就已写好。
            # 'use strict' 必须保持在第一行（它在字符串里），所以插在它之后。
            if text.startswith("'use strict';"):
                out_text = "'use strict';\n" + auto + "\n" + text[len("'use strict';"):]
            else:
                out_text = auto + "\n" + text
            out = out_text.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/javascript; charset=utf-8")
            self.send_header("Content-Length", str(len(out)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(out)
        except Exception as exc:
            sys.stderr.write("[panel-proxy] patch failed: %s\n" % exc)
            self._proxy("GET")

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
            payload = json.dumps({"error": {"message": "gateway unreachable: %s" % exc}}).encode()
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        # 面板 API 一律**原样透传**：金额已由源码补丁在后端算好（credits_yuan），
        # 这一层再改一次就是双重换算。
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
    print("[panel-proxy] http://%s:%d -> gateway %s:%d" % (
        LISTEN_HOST, LISTEN_PORT, UPSTREAM_HOST, UPSTREAM_PORT), flush=True)
    print("[panel-proxy]   /panel/  面板（仅免登录；金额由源码补丁在后端算）", flush=True)
    print("[panel-proxy]   /cost    成本看板（计费唯一实现 = cost_report.py）", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    threading.excepthook = lambda a: sys.stderr.write("[panel-proxy] thread error: %s\n" % a.exc_value)
    main()
