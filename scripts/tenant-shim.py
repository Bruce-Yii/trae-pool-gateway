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
# 逐跳头不能透传（拆分 panel-proxy 时漏了这个常量，导致 /panel 转发 NameError）
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
              "te", "trailers", "transfer-encoding", "upgrade", "host"}

# 消费池小写名 → 企业池大写名
# 为什么需要：企业网关用错名录时仍会转发，但不分配前缀缓存，
# 实测同样 token 量成本差 8 倍（deepseek-v4.1-flash 33.95 元 vs DeepSeek-V4.1-Flash-1017 4.2 元）。
# 这里做一次兜底映射，客户端配错名也不会烧钱。
MODEL_ALIAS = {
    "cn:deepseek-v4.1-flash": "cn:DeepSeek-V4.1-Flash",
    "cn:deepseek-v4.1-flash-1017": "cn:DeepSeek-V4.1-Flash-1017",
    "cn:deepseek-v4-pro": "cn:DeepSeek-V4-Pro-Official",
    "cn:doubao-seed-2.1-pro": "cn:Doubao-Seed-2.1-pro",
    "cn:doubao-seed-2.1-turbo": "cn:Doubao-Seed-2.1-turbo",
    "cn:kimi-k3.1-pro": "cn:kimi-k3.1-pro",
    "cn:glm-5.3": "cn:glm-5.3",
    "cn:glm-5.3-flash": "cn:glm-5.3-flash",
    "cn:minimax-m3.1-flash": "cn:minimax-m3.1-flash",
    "cn:step-5-preview": "cn:step-5-preview",
}


def normalize_model(obj):
    """把请求体里的消费池模型名换成企业池名。返回 (obj, 是否改动)。"""
    if not isinstance(obj, dict):
        return obj, False
    changed = False
    for k in ("model", "config_name"):
        v = obj.get(k)
        if isinstance(v, str) and v in MODEL_ALIAS:
            obj[k] = MODEL_ALIAS[v]
            changed = True
    return obj, changed
# 面板代理（独立进程，改面板不影响本进程）
PANEL_HOST = "127.0.0.1"
PANEL_PORT = int(os.environ.get("TW2API_PANEL_PORT", "7866"))

# 积分 → 元 换算（企业版：每席位 500 积分 = 40 元）
CREDIT_TO_YUAN = 0.08



# 注入到面板 app.js 末尾的补丁：把额度列与合计卡从积分改成元。
# 用「包一层原函数」的方式，不改上游代码本身；上游函数改名则补丁自动失效（回退显示积分）。


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 安静模式：只在启动时打印
        pass

    def _body_length(self):
        """解析 Content-Length。非法值返回 None（调用方应回 400）。

        2026-12-04：审计探针发 `Content-Length: abc` 和负数时，
        这里直接 int() 抛 ValueError，异常逃出 do_GET，
        整个进程被杀掉（7865 挂掉，模型请求 000）。必须保护。
        """
        raw = self.headers.get("Content-Length")
        if not raw:
            return 0
        try:
            n = int(raw)
        except (TypeError, ValueError):
            return None
        if n < 0:
            return None
        return n

    def _bad_length(self):
        msg = b'{"error":{"message":"invalid Content-Length"}}'
        self.send_response(400)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(msg)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(msg)
        self.close_connection = True

    def _relay(self, method):
        length = self._body_length()
        if length is None:
            self._bad_length()
            return
        if length > MAX_BODY:
            self.send_error(413)
            return
        body = self.rfile.read(length) if length else b""

        ctype = self.headers.get("Content-Type", "")
        if body and "json" in ctype.lower():
            try:
                obj = json.loads(body)
                if isinstance(obj, dict):
                    touched = False
                    obj, changed = normalize_model(obj)
                    if changed:
                        touched = True
                        sys.stderr.write(
                            f"[tenant-shim] model alias -> {obj.get('model')}\n")
                    if not obj.get("session_id"):
                        obj["session_id"] = str(uuid.uuid4())
                        touched = True
                    if touched:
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

    def do_HEAD(self):
        p = urlparse(self.path).path
        if p.startswith("/panel") or p.startswith("/cost"):
            self._forward_to_panel()
            return
        self._relay("HEAD")

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _forward_to_panel(self):
        """面板相关请求转发给独立的面板代理进程（7866）。

        为什么不能直接 _relay：7864 是上游原版面板，没有我们的补丁
        （积分→元、免登录、模型单价）。必须绕到 7866 才有这些。
        """
        length = self._body_length()
        if length is None:
            self._bad_length()
            return
        # MAX_BODY 检查必须在这里也做一次：_relay 有，这里原来漏了。
        # 2026-12-04 攻击测试发 Content-Length: 999999999999999999999，
        # rfile.read() 抛 OverflowError: cannot fit 'int' into an index-sized integer。
        if length > MAX_BODY:
            self.send_error(413)
            return
        body = self.rfile.read(length) if length else b""
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
        headers["Content-Length"] = str(len(body))
        try:
            conn = http.client.HTTPConnection(PANEL_HOST, PANEL_PORT, timeout=120)
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() in HOP_BY_HOP or k.lower() == "content-length":
                    continue
                self.send_header(k, v)
            self.send_header("Connection", "close")
            self.end_headers()
            while True:
                chunk = resp.read(CHUNK)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
            conn.close()
        except Exception as exc:
            sys.stderr.write(f"[tenant-shim] panel forward failed: {exc}\n")
            msg = f"panel proxy unreachable: {exc}".encode()
            self.send_response(502)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)
        finally:
            self.close_connection = True

    def do_GET(self):
        p = urlparse(self.path).path
        # 面板与成本看板 → 转发到 7866（那里有补丁）
        if p.startswith("/panel") or p.startswith("/cost"):
            self._forward_to_panel()
            return
        self._relay("GET")


class ShimServer(ThreadingHTTPServer):
    """listen backlog 默认只有 5，Windows→WSL 的 wslrelay 会积压大量
    CLOSE_WAIT / FIN_WAIT 连接，把队列占满后新连接直接超时。

    2026-12-04 实测：Windows 侧 curl localhost:7865 全部超时，
    WSL 内部 curl 127.0.0.1:7865 = 200，netstat 看到 20+ 条卡死连接，
    而 ss 显示 `LISTEN 0  5` —— backlog 5 是根因。

    daemon_threads 让主线程退出时不被子线程拖住；
    allow_reuse_address 让重启立刻复用端口，不进 TIME_WAIT。
    """

    request_queue_size = 256
    daemon_threads = True
    allow_reuse_address = True


def main():
    srv = ShimServer((LISTEN_HOST, LISTEN_PORT), Handler)
    print(f"[tenant-shim] http://{LISTEN_HOST}:{LISTEN_PORT}  ->  gateway {UPSTREAM_HOST}:{UPSTREAM_PORT}", flush=True)
    print(f"[tenant-shim]   /v1/*   API（自动补 session_id）", flush=True)
    print(f"[tenant-shim]   /cost   成本看板", flush=True)
    print(f"[tenant-shim]   /panel/ 上游面板（积分已改显示为元）", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    threading.excepthook = lambda a: sys.stderr.write(f"[tenant-shim] thread error: {a.exc_value}\n")
    main()
