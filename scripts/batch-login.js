#!/usr/bin/env node
/**
 * 企业版批量登录 → 直接落 auths（已验证：2026-12-02，账号 440287232 经网关 200）
 *
 * 流量依据全部来自客户端 main.js 逆向 + 实跑：
 *   1. 打开 {consoleHost}/authorization?...&loginScope=tob&code_challenge=...
 *   2. 页面跳 /login：填 input[name=email] / input[type=password]，勾 div.toc-checkbox-wrapper
 *   3. 点 div.toc-btn-base「登录」→ 授权页点「继续使用此账号」
 *   4. 回调 127.0.0.1:<port>/authorize?...&userJwt={"Token","RefreshToken","TokenExpireAt"}
 *      —— 直接拿 token，不需要 ExchangeToken
 *   5. 写 auths/trae-<uid>.json（uid 取 JWT.data.user_id，企业 ID 取 userInfo.RoleInfo.TenantID）
 *
 * 用法：
 *   node batch-login.js --csv accounts.csv [--delay 20] [--retry 2] [--headless]
 *   node batch-login.js --email a@b.com --password 'x'
 */
"use strict";
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const http = require("http");
const { chromium } = (() => {
  // 依赖缺失时给可执行的下一步，而不是 "Cannot find module 'playwright-core'"。
  // 网关本体是 Go 二进制，不装 Node 也能跑；只有这个脚本需要 playwright-core。
  try {
    return require("playwright-core");
  } catch (e) {
    if (e && e.code === "MODULE_NOT_FOUND") {
      console.error("缺少依赖 playwright-core。在本仓库根目录执行：");
      console.error("    npm install            # 或 npm i playwright-core");
      console.error("如果连 Node 都没有，就用面板手动加号（http://127.0.0.1:7864/panel/）。");
      process.exit(3);
    }
    throw e;
  }
})();

const CONSOLE_HOST = "https://console.enterprise.trae.cn";
const CLIENT_ID = "ono9krqynydwx5";
const PLUGIN_VERSION = "2.3.62837";
const APP_VERSION = "3.3.83";
const AUTH_DIR = path.resolve(__dirname, "../auths");
const CB_PORT = 18200;

const args = process.argv.slice(2);
const argOf = (n) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : null; };
const hasFlag = (n) => args.includes(n);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const b64url = (b) => b.toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

function pkce() {
  const verifier = b64url(crypto.randomBytes(32));
  return { verifier, challenge: b64url(crypto.createHash("sha256").update(verifier).digest()) };
}
function newDevice() {
  return {
    machineId: crypto.randomBytes(32).toString("hex"),
    deviceId: String(BigInt("0x" + crypto.randomBytes(8).toString("hex")) % 900000000000000n + 100000000000000n),
  };
}
function loginUrl(dev, challenge, trace) {
  const q = new URLSearchParams({
    login_version: "1", auth_from: "trae", login_channel: "native_ide",
    plugin_version: PLUGIN_VERSION, auth_type: "local", client_id: CLIENT_ID,
    redirect: "0", login_trace_id: trace,
    auth_callback_url: `http://127.0.0.1:${CB_PORT}/authorize`,
    machine_id: dev.machineId, device_id: dev.deviceId, loginScope: "tob",
    x_device_id: dev.deviceId, x_machine_id: dev.machineId, x_device_type: "windows",
    x_os_version: "Windows 11", x_app_version: APP_VERSION, x_app_type: "ide",
    code_challenge: challenge, code_challenge_method: "S256",
  });
  return `${CONSOLE_HOST}/authorization?${q}`;
}

// 全局回调服务：按 loginTraceID 分发
const waiters = new Map();
const cbServer = http.createServer((req, res) => {
  if (req.url.startsWith("/authorize")) {
    const u = new URL(req.url, "http://127.0.0.1");
    const trace = u.searchParams.get("loginTraceID");
    const w = waiters.get(trace);
    if (w) { waiters.delete(trace); w(u); }
  }
  res.end("ok");
});

async function loginOne(email, password, headless) {
  const dev = newDevice();
  const { challenge } = pkce();
  const trace = crypto.randomBytes(16).toString("hex");
  const got = new Promise((resolve, reject) => {
    waiters.set(trace, resolve);
    setTimeout(() => { if (waiters.delete(trace)) reject(new Error("回调超时 90s")); }, 90000);
  });

  // 浏览器来源：默认用系统装的 Chrome（channel:"chrome"）。
  // WSL 里通常没有 /opt/google/chrome/chrome，但 playwright 自带 chromium ——
  // 用 BATCH_LOGIN_CHROMIUM=1 切到自带那份（2026-12-05 实测：headless 模式下可用）。
  // 不改默认值：Windows 侧有真 Chrome 时它更接近用户实际登录环境。
  const browser = await chromium.launch(
    process.env.BATCH_LOGIN_CHROMIUM === "1"
      ? { headless: true } // 不给 channel = 用 playwright 缓存里的 chromium
      : { channel: "chrome", headless }
  );
  try {
    const ctx = await browser.newContext(); // 每号独立上下文，避免 cookie 串号
    const page = await ctx.newPage();
    await page.goto(loginUrl(dev, challenge, trace), { waitUntil: "domcontentloaded", timeout: 60000 });
    await page.waitForSelector('input[name="email"]', { timeout: 30000 });
    await page.fill('input[name="email"]', email);
    await page.waitForTimeout(300);
    await page.fill('input[type="password"]', password);
    await page.waitForTimeout(400);
    await page.locator("div.toc-checkbox-wrapper").first().click();
    await page.waitForTimeout(300);
    await page.locator("div.toc-btn-base", { hasText: /^登录$/ }).first().click();

    const consent = page.locator("div.toc-btn-base", { hasText: /继续使用此账号/ }).first();
    await consent.waitFor({ state: "visible", timeout: 45000 });
    await page.waitForTimeout(1200);
    await consent.click({ force: true });

    if (process.env.DUMP_STORAGE) { const ls = await page.evaluate(() => Object.fromEntries(Object.entries(localStorage).map(([k,v]) => [k, v.length]))); console.log("localStorage:", JSON.stringify(ls)); const idb = await page.evaluate(async () => (indexedDB.databases ? (await indexedDB.databases()).map(d=>d.name) : ["(no api)"])); console.log("indexedDB:", JSON.stringify(idb)); }
    const u = await got;
    const uj = JSON.parse(u.searchParams.get("userJwt"));
    let info = {};
    try { info = JSON.parse(u.searchParams.get("userInfo") || "{}"); } catch {}
    const payload = JSON.parse(Buffer.from(uj.Token.split(".")[1] + "==", "base64").toString("utf8"));
    const d = (() => { try { return JSON.parse(Buffer.from(String(payload.data), "base64").toString("utf8")); } catch { return {}; } })();

const privacyOn = info.PrivacyMode === true || info.PrivacyMode === "true";
    if (!privacyOn && !hasFlag("--allow-privacy-off")) {
      throw new Error("隐私模式未开启（PrivacyMode=" + JSON.stringify(info.PrivacyMode) + "）——按项目要求拒绝入池；确需关闭请加 --allow-privacy-off");
    }
    const uid = String(d.user_id || d.id || (info.UserInfo && info.UserInfo.UserID) || "");
    if (!uid) throw new Error("拿不到 uid");
    const out = {
      account: {
        uid,
        enterpriseId: String((info.RoleInfo && info.RoleInfo.TenantID) || (info.TenantInfoBase && info.TenantInfoBase.TenantID) || d.tenant_id || ""),
        nickname: (info.UserInfo && info.UserInfo.Name) || "",
        email,
        privacyMode: privacyOn,
      },
      auth: {
        accessToken: uj.Token, refreshToken: uj.RefreshToken,
        expiresAt: Math.floor(uj.TokenExpireAt / 1000),
        domain: "trae.cn", apiHost: "https://api.trae.cn",
        machineId: dev.machineId, deviceId: dev.deviceId,
      },
    };
    return out;
  } finally {
    await browser.close().catch(() => {});
  }
}

(async () => {
  const csv = argOf("--csv");
  const delay = Number(argOf("--delay") || 15) * 1000;
  const retry = Number(argOf("--retry") || 2);
  const headless = hasFlag("--headless");
  let jobs;
  if (csv) {
    jobs = fs.readFileSync(csv, "utf8").split(/\r?\n/)
      .filter((l) => l.trim() && !l.trim().startsWith("#"))
      .map((l) => { const [e, p] = l.split(","); return { email: (e || "").trim(), password: (p || "").trim() }; });
  } else {
    jobs = [{ email: argOf("--email"), password: argOf("--password") }];
  }
  if (!jobs[0] || !jobs[0].email || !jobs[0].password) { console.error("需要 --csv 或 --email/--password"); process.exit(2); }

  fs.mkdirSync(AUTH_DIR, { recursive: true });
  await new Promise((r) => cbServer.listen(CB_PORT, "127.0.0.1", r));

  let ok = 0, fail = 0;
  const failedList = [];
  for (let i = 0; i < jobs.length; i++) {
    const job = jobs[i];
    let done = false;
    for (let a = 1; a <= retry && !done; a++) {
      try {
        const out = await loginOne(job.email, job.password, headless);
        fs.writeFileSync(path.join(AUTH_DIR, `trae-${out.account.uid}.json`), JSON.stringify(out, null, 2), { mode: 0o600 });
        try { const sf = path.join(__dirname, "login-state.json"); const st = fs.existsSync(sf) ? JSON.parse(fs.readFileSync(sf,"utf8")) : {}; st[job.email] = { uid: out.account.uid, at: Date.now(), expiresAt: out.auth.expiresAt }; fs.writeFileSync(sf, JSON.stringify(st,null,2)); } catch {}
        console.log(`[${i + 1}/${jobs.length}] ✅ ${job.email}  uid=${out.account.uid}  到期=${new Date(out.auth.expiresAt * 1000).toISOString().slice(0, 10)}`);
        ok++; done = true;
      } catch (e) {
        console.log(`[${i + 1}/${jobs.length}] ⚠️ ${job.email} 第 ${a} 次失败：${e.message}`);
        if (a < retry) await sleep(20000);
      }
    }
    if (!done) { fail++; failedList.push(job.email); }
    if (i < jobs.length - 1) await sleep(delay);
  }

  if (failedList.length) fs.writeFileSync(path.join(__dirname, "failed.txt"), failedList.join("\n"));
  console.log(`\n完成：成功 ${ok} / 失败 ${fail}${fail ? "（失败清单：work/failed.txt）" : ""}`);
  cbServer.close();
  process.exit(fail ? 1 : 0);
})();
