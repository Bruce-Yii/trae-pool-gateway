#!/usr/bin/env python3
"""7865 → 7864 兼容中继。

背景：7865 原本是 scripts/tenant-shim.py（session_id 注入壳）。
2026-12-04 该功能编进 app/tw2api 后，壳被删除 —— 但所有既有客户端
（DSH、以及其它配过 Base URL 的地方）用的都是 http://localhost:7865/v1，
删掉后这些客户端全部连不上。

本脚本用**纯 TCP 中继**把 7865 接回来：
  - 字节级双向转发，不解析 HTTP
  - 所以 SSE 长连接、chunked、大请求体全部透明，不引入缓冲/超时问题
  - 不重新实现 session_id 注入（那已在 app/tw2api 内部完成）

用法：
  python3 scripts/port-alias.py                 # 默认 7865 → 7864
  python3 scripts/port-alias.py --listen 7865 --target 7864
"""
import argparse
import socket
import sys
import threading

BUF = 65536


def pump(src, dst, tag):
    """单向搬运，直到对端关闭。"""
    try:
        while True:
            data = src.recv(BUF)
            if not data:
                break
            dst.sendall(data)
    except (OSError, ValueError):
        pass
    finally:
        # 半关闭：让对方读到 EOF 再退出，避免 SSE 流被截断
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def handle(client, target_host, target_port):
    try:
        upstream = socket.create_connection((target_host, target_port), timeout=10)
    except OSError as e:
        sys.stderr.write(f"[alias] 连不上 {target_host}:{target_port}: {e}\n")
        client.close()
        return

    # 对流式响应要关 Nagle，避免小块延迟
    for s in (client, upstream):
        try:
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
    # 连接建立后取消超时：SSE 可能几十秒没有数据也不能断
    client.settimeout(None)
    upstream.settimeout(None)

    t1 = threading.Thread(target=pump, args=(client, upstream, "c→u"), daemon=True)
    t2 = threading.Thread(target=pump, args=(upstream, client, "u→c"), daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()
    try:
        client.close()
    except OSError:
        pass
    try:
        upstream.close()
    except OSError:
        pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen", type=int, default=7865, help="监听端口（默认 7865）")
    ap.add_argument("--target", type=int, default=7864, help="转发目标端口（默认 7864）")
    ap.add_argument("--host", default="127.0.0.1", help="监听地址（只允许回环）")
    args = ap.parse_args()

    if args.host not in ("127.0.0.1", "localhost", "::1"):
        sys.stderr.write("[alias] 只允许绑回环地址\n")
        return 2

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        srv.bind((args.host, args.listen))
    except OSError as e:
        sys.stderr.write(f"[alias] 绑不上 {args.host}:{args.listen}: {e}\n")
        return 1
    # backlog 显式给 256：AGENTS.md 第 13 条要求两个服务端都 >= 256。
    # 这里是裸 socket 转发，不是 HTTPServer，但 backlog 的语义一样 ——
    # DSH 的 SSE 长连接几条就能占满小队列（Python 默认只有 5），
    # 症状是「WSL 内 200、Windows 侧全超时」，且任意模型都一样。
    srv.listen(256)

    sys.stderr.write(f"[alias] {args.host}:{args.listen} → 127.0.0.1:{args.target}\n")
    sys.stderr.flush()

    while True:
        try:
            client, _ = srv.accept()
        except OSError:
            continue
        threading.Thread(target=handle, args=(client, "127.0.0.1", args.target),
                         daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())
