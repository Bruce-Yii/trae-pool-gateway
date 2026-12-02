#!/usr/bin/env python3
"""企业网关 session_id 注入壳：127.0.0.1:7865 -> 127.0.0.1:7864

为什么需要：企业租户网关 console.enterprise.trae.cn 强制要求每个 llm_utils_chat
请求带 session_id，缺失直接回 200+event:error code=4001；而 traework2api-panel
不发送这个字段，OpenAI 客户端也不会发。

实测（2026-12-03）：
  - session_id 内容不重要（随机 UUID 即可），缓存按 prompt 前缀命中
  - 经本壳后：首次 cache_read=0，第二次 28032/28044 = 99.9%，扣费 0.78 -> 0.08

只做一件事：给 JSON 请求体补 session_id，其余原样流式转发。纯标准库，无依赖。
"""
import http.client
import json
import os
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT = int(os.environ.get("TW2API_PORT", "7864"))
LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = int(os.environ.get("TW2API_SHIM_PORT", "7865"))
MAX_BODY = 64 * 1024 * 1024
PASS_HEADERS = {"authorization", "x-api-key", "content-type", "accept", "user-agent",
                "anthropic-version", "anthropic-beta", "openai-beta"}
CHUNK = 64 * 1024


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

    def do_GET(self):
        self._relay("GET")


def main():
    srv = ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler)
    print(f"[tenant-shim] {LISTEN_HOST}:{LISTEN_PORT} -> {UPSTREAM_HOST}:{UPSTREAM_PORT} (inject session_id)", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    threading.excepthook = lambda a: sys.stderr.write(f"[tenant-shim] thread error: {a.exc_value}\n")
    main()
