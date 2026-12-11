/**
 * 补号工具：用 debug-login.js 验证过的那套流程，批量登录并写 auths/。
 *
 * ## 为什么另写一个
 *
 * `scripts/batch-login.js` 在 2026-12-11 补号时一直失败：
 * 点「登录」后页面停在 /login 不跳转，「继续使用此账号」等不到。
 * 我试了 6 种改法（UA、viewport、executablePath、勾选改可选、
 * 加 waitForLoadState、加稳定等待）都没解决。
 *
 * 而 `work/takeover/debug-login.js` **同一账号一次就通**。
 * 与其继续在 batch-login 上猜，不如用已验证的流程重写。
 *
 * ## 与 batch-login 的关键差异
 *
 * 1. 浏览器用 `executablePath` 直指 Chrome，不用 channel
 * 2. 页面加载后固定等 3 秒再填表单（React 受控组件需要）
 * 3. 点登录后固定等 6 秒（SPA 路由跳转）
 * 4. 授权页用 `:visible` 过滤 + 60s 超时
 * 5. 回调监听用 http server，与 batch-login 同一套
 *
 * ## 用法
 *
 *   NODE_PATH=work/node_modules node work/takeover/refill.js --csv x.csv
 *   NODE_PATH=work/node_modules node work/takeover/refill.js --email a@b --password p
 */
"use strict";
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const http = require("http");

const { chromium } = require("playwright-core");

const CONSOLE_HOST = "https://console.enterprise.trae.cn";
const CLIENT_ID = "ono9krqynydwx5";
const PLUGIN_VERSION = "2.3.62837";
const APP_VERSION = "3.3.83";
const AUTH_DIR = path.resolve(__dirname, "../../auths");
const CB_PORT = 18200;

const args = process.argv.slice(2);
const argOf = (n) => {
  const i = args.indexOf(n);
  return i >= 0 ? args[i + 1] : null;
};
const hasFlag = (n) => args.includes(n);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const b64url = (b) =>
  b.toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

function pkce() {
  const verifier = b64url(crypto.randomBytes(32));
  const challenge = b64url(crypto.createHash("sha256").update(verifier).digest());
  return { verifier, challenge };
}
function newDevice() {
  return {
    machineId: crypto.randomBytes(32).toString("hex"),
    deviceId: String(
      (BigInt("0x" + crypto.randomBytes(8).toString("hex")) % 900000000000000n) +
        100000000000000n
    ),
  };
}
// loginUrl 参数必须与 scripts/batch-login.js 完全一致。
//
// 2026-12-11 踩坑：第一版我只写了 14 个参数，漏了 auth_callback_url /
// machine_id / device_id / x_* 那一组，结果登录成功但**回调永远收不到**
// （TRAE 不知道往哪发）。补全后一次通过。
function loginUrl(dev, challenge, trace) {
  const q = new URLSearchParams({
    login_version: "1",
    auth_from: "trae",
    login_channel: "native_ide",
    plugin_version: PLUGIN_VERSION,
    auth_type: "local",
    client_id: CLIENT_ID,
    redirect: "0",
    login_trace_id: trace,
    auth_callback_url: `http://127.0.0.1:${CB_PORT}/authorize`,
    machine_id: dev.machineId,
    device_id: dev.deviceId,
    loginScope: "tob",
    x_device_id: dev.deviceId,
    x_machine_id: dev.machineId,
    x_device_type: "windows",
    x_os_version: "Windows 11",
    x_app_version: APP_VERSION,
    x_app_type: "ide",
    code_challenge: challenge,
    code_challenge_method: "S256",
  });
  return `${CONSOLE_HOST}/authorization?${q}`;
}

// ── 回调监听（一次登录一个）──────────────────────────────────────────
let waiters = new Map();
function startCallbackServer() {
  const srv = http.createServer((req, res) => {
    try {
      const u = new URL(req.url, `http://127.0.0.1:${CB_PORT}`);
      // TRAE 回调里参数名是 loginTraceID（驼峰），不是 login_trace_id
      const trace =
        u.searchParams.get("loginTraceID") ||
        u.searchParams.get("login_trace_id") ||
        "";
      const w = waiters.get(trace);
      if (w) {
        waiters.delete(trace);
        w.resolve(u);
      }
      res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
      res.end("<html><body>ok</body></html>");
    } catch {
      res.writeHead(400);
      res.end();
    }
  });
  srv.listen(CB_PORT, "127.0.0.1");
  return srv;
}

function waitCallback(trace, timeoutMs = 120000) {
  return new Promise((resolve, reject) => {
    waiters.set(trace, { resolve, reject });
    setTimeout(() => {
      if (waiters.has(trace)) {
        waiters.delete(trace);
        reject(new Error("回调超时 " + timeoutMs + "ms"));
      }
    }, timeoutMs);
  });
}

// ── 单号登录 ─────────────────────────────────────────────────────────
async function loginOne(browser, email, password) {
  const dev = newDevice();
  const { challenge } = pkce();
  const trace = crypto.randomUUID();
  const url = loginUrl(dev, challenge, trace);

  const ctx = await browser.newContext({
    userAgent:
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    viewport: { width: 1280, height: 720 },
  });
  const page = await ctx.newPage();
  const got = waitCallback(trace);

  try {
    await page.goto(url, { waitUntil: "domcontentloaded", timeout: 60000 });
    await page.waitForSelector('input[name="email"]', { timeout: 30000 });
    await page.waitForTimeout(3000); // React 稳定

    await page.fill('input[name="email"]', email);
    await page.waitForTimeout(300);
    await page.fill('input[type="password"]', password);
    await page.waitForTimeout(400);

    const cb = page.locator("div.toc-checkbox-wrapper").first();
    if (await cb.count().catch(() => 0)) {
      await cb.click().catch(() => {});
      await page.waitForTimeout(300);
    }

    await page.locator("div.toc-btn-base", { hasText: /^登录$/ }).first().click();
    await page.waitForTimeout(6000); // SPA 跳转

    if (process.env.REFILL_DEBUG) {
      console.log("    [debug] URL:", page.url().slice(0, 100));
    }

    const consent = page
      .locator("div.toc-btn-base:visible", { hasText: /继续使用此账号/ })
      .first();
    await consent.waitFor({ state: "visible", timeout: 60000 });
    await page.waitForTimeout(1200);
    await consent.click({ force: true });

    const u = await got;
    const uj = JSON.parse(u.searchParams.get("userJwt"));
    let info = {};
    try {
      info = JSON.parse(u.searchParams.get("userInfo") || "{}");
    } catch {}

    const payload = JSON.parse(
      Buffer.from(uj.Token.split(".")[1] + "==", "base64").toString("utf8")
    );
    const d = (() => {
      try {
        return JSON.parse(Buffer.from(String(payload.data), "base64").toString("utf8"));
      } catch {
        return {};
      }
    })();

    const privacyOn = info.PrivacyMode === true || info.PrivacyMode === "true";
    if (!privacyOn && !hasFlag("--allow-privacy-off")) {
      throw new Error(
        "隐私模式未开启（PrivacyMode=" +
          JSON.stringify(info.PrivacyMode) +
          "）—— 按项目要求拒绝入池"
      );
    }

    const uid = String(
      d.user_id || d.id || (info.UserInfo && info.UserInfo.UserID) || ""
    );
    if (!uid) throw new Error("拿不到 uid");

    const out = {
      account: {
        uid,
        enterpriseId: String(
          (info.RoleInfo && info.RoleInfo.TenantID) ||
            (info.TenantInfoBase && info.TenantInfoBase.TenantID) ||
            d.tenant_id ||
            ""
        ),
        nickname: (info.UserInfo && info.UserInfo.Name) || "",
        email,
        privacyMode: privacyOn,
      },
      auth: {
        accessToken: uj.Token,
        refreshToken: uj.RefreshToken,
        expiresAt: uj.TokenExpireAt,
        apiHost: "https://console.enterprise.trae.cn",
        machineId: dev.machineId,
        deviceId: dev.deviceId,
      },
    };

    fs.mkdirSync(AUTH_DIR, { recursive: true });
    const f = path.join(AUTH_DIR, `trae-${uid}.json`);
    fs.writeFileSync(f, JSON.stringify(out, null, 2));
    return { uid, nickname: out.account.nickname, file: f, privacyOn };
  } finally {
    await ctx.close().catch(() => {});
  }
}

// ── main ─────────────────────────────────────────────────────────────
(async () => {
  let jobs = [];
  const csv = argOf("--csv");
  const email = argOf("--email");
  const password = argOf("--password");

  if (csv) {
    const lines = fs.readFileSync(csv, "utf8").split(/\r?\n/).filter(Boolean);
    const start = /email/i.test(lines[0]) ? 1 : 0;
    for (let i = start; i < lines.length; i++) {
      const [e, p] = lines[i].split(",");
      if (e && p) jobs.push({ email: e.trim(), password: p.trim() });
    }
  } else if (email && password) {
    jobs = [{ email, password }];
  } else {
    console.error("需要 --csv 或 --email/--password");
    process.exit(2);
  }

  console.log(`待登录 ${jobs.length} 个`);

  const srv = startCallbackServer();
  const CHROME =
    process.env.CHROME_PATH ||
    "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe";
  const browser = await chromium.launch({ headless: true, executablePath: CHROME });

  const ok = [];
  const fail = [];
  try {
    for (let i = 0; i < jobs.length; i++) {
      const { email, password } = jobs[i];
      console.log(`\n[${i + 1}/${jobs.length}] ${email}`);
      try {
        const r = await loginOne(browser, email, password);
        console.log(
          `  ✓ uid=${r.uid} ${r.nickname || "(无昵称)"} 隐私=${r.privacyOn}`
        );
        ok.push(r);
      } catch (e) {
        console.log(`  ✗ ${e.message}`);
        fail.push({ email, err: e.message });
      }
      if (i < jobs.length - 1) await sleep(3000);
    }
  } finally {
    await browser.close().catch(() => {});
    srv.close();
  }

  console.log(`\n===== 结果 =====`);
  console.log(`成功 ${ok.length} / 失败 ${fail.length}`);
  ok.forEach((r) => console.log(`  ✓ ${r.uid} ${r.nickname} ${r.email || ""}`));
  fail.forEach((r) => console.log(`  ✗ ${r.email}: ${r.err}`));
  process.exit(fail.length ? 1 : 0);
})().catch((e) => {
  console.error("FATAL", e.message);
  process.exit(1);
});
