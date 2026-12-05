#!/usr/bin/env python3
"""实测哪些模型真的支持图像输入（不是只看 supports_image 字段）。

为什么必须实测：`supports_image` 是 TRAE 模型表标的字段，但标了不等于能用 ——
可能有通道限制、上下文限制、或实际后端不支持（AGENTS.md 第 19 条同理：
返回的 model 字段只是回显，不能证明真的用了那个模型）。

判据：发一张真图，问「图里有什么」。答对内容 = 真支持；回 4001/报错 = 不支持。

用法：
    python3 scripts/probe-vision.py              # 测全部标了 supports_image 的
    python3 scripts/probe-vision.py --model cn:minimax-m4
    python3 scripts/probe-vision.py --all        # 包含没标 supports_image 的
"""
import argparse
import base64
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASE = "http://127.0.0.1:%s" % os.environ.get("TW2API_PORT", "7864")

with open(os.path.join(ROOT, "config", "config.json"), encoding="utf-8") as fh:
    KEY = json.load(fh)["api_key"]

# 测试图：找系统里现成的图（Windows 壁纸），缩到能过命令行/请求体限制
CANDIDATES = [
    "/mnt/c/Windows/Web/Screen/img100.jpg",
    "/mnt/c/Windows/Web/Wallpaper/Theme1/img1.jpg",
    "/mnt/c/Windows/Web/Screen/img101.jpg",
]

PROMPT = "这张图里有什么？请用一句话描述画面内容。"


def load_image():
    for p in CANDIDATES:
        if os.path.exists(p):
            with open(p, "rb") as fh:
                data = fh.read()
            # 超过 200KB 就截断（截断的 JPEG 仍能解码出部分画面，够判断「看不看得见」）
            if len(data) > 200000:
                data = data[:200000]
            return base64.b64encode(data).decode(), os.path.basename(p), len(data)
    return None, None, 0


def models():
    req = urllib.request.Request(
        BASE + "/v1/models", headers={"Authorization": "Bearer " + KEY})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())["data"]


def ask(model, b64):
    body = {
        "model": model,
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": PROMPT},
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + b64}},
        ]}],
        "max_tokens": 120,
        "stream": False,
    }
    req = urllib.request.Request(
        BASE + "/v1/chat/completions", data=json.dumps(body).encode(),
        method="POST",
        headers={"Authorization": "Bearer " + KEY, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=180) as r:
            d = json.loads(r.read())
        return True, (d["choices"][0]["message"]["content"] or "").strip().replace("\n", " ")
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        try:
            msg = json.loads(raw).get("error", {}).get("message", raw[:80])
        except Exception:
            msg = raw[:80]
        return False, "HTTP %s %s" % (e.code, msg[:70])
    except Exception as e:
        return False, "ERR %s" % str(e)[:60]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", help="只测一个模型")
    ap.add_argument("--all", action="store_true", help="包含没标 supports_image 的")
    args = ap.parse_args()

    b64, name, size = load_image()
    if not b64:
        sys.exit("找不到测试图（试过 %s）" % ", ".join(CANDIDATES))
    print("测试图：%s（截到 %d 字节）" % (name, size))
    print("提问：%s" % PROMPT)
    print()

    ms = models()
    if args.model:
        ms = [m for m in ms if m["id"] == args.model]
    elif not args.all:
        ms = [m for m in ms if m.get("supports_image")]

    print("%-44s %-8s %-10s %s" % ("模型", "标称", "实测", "回答"))
    print("-" * 118)
    rows = []
    for m in ms:
        mid = m["id"]
        ok, text = ask(mid, b64)
        # 判断「真看见了」：回答里提到画面元素，不是道歉/报错
        saw = ok and not any(w in text for w in ("无法", "不能", "不支持", "看不到", "抱歉", "sorry"))
        rows.append((mid, bool(m.get("supports_image")), ok, saw, text))
        print("%-44s %-8s %-10s %s" % (
            mid, "是" if m.get("supports_image") else "否",
            "✓ 能答" if saw else ("✗ 拒收" if not ok else "? 存疑"), text[:60]))
        sys.stdout.flush()

    print("-" * 118)
    ok_n = sum(1 for r in rows if r[3])
    bad_n = sum(1 for r in rows if not r[2])
    print("共 %d 个：%d 真能看图，%d 拒收，%d 存疑" % (
        len(rows), ok_n, bad_n, len(rows) - ok_n - bad_n))

    lie = [r for r in rows if r[1] and not r[2]]
    if lie:
        print()
        print("⚠ 标称支持但实测拒收（%d 个）：" % len(lie))
        for r in lie:
            print("  %-44s %s" % (r[0], r[4][:60]))

    out = os.path.join(ROOT, "work", "takeover", "probe-vision.json")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump([dict(model=r[0], declared=r[1], answered=r[2], saw=r[3], text=r[4])
                   for r in rows], fh, ensure_ascii=False, indent=2)
    print("结果已存 %s" % out)


if __name__ == "__main__":
    main()
