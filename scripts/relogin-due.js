#!/usr/bin/env node
/**
 * 滚动重登：只重登"该重登"的号，一次最多 N 个。
 *
 * 用法：
 *   node relogin-due.js --csv accounts.csv [--cycle 13] [--max 20] [--delay 20]
 *
 * 规则：
 *   - login-state.json 里没有记录的号 → 视为"从未登录"，优先安排
 *   - 上次登录距今 > cycle 天 → 该重登
 *   - 每次最多处理 --max 个，其余下次再跑
 * 建议：账号分 13 组，每天跑一组（--max 约等于总数/13），token 到期自然错峰。
 */
"use strict";
const fs = require("fs");
const path = require("path");
const { spawnSync } = require("child_process");

const args = process.argv.slice(2);
const argOf = (n) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : null; };
const csv = argOf("--csv");
const cycle = Number(argOf("--cycle") || 13);
const max = Number(argOf("--max") || 20);
const delay = argOf("--delay") || "20";
if (!csv) { console.error("用法: node relogin-due.js --csv accounts.csv [--cycle 13] [--max 20]"); process.exit(2); }

const stateFile = path.join(__dirname, "login-state.json");
const state = fs.existsSync(stateFile) ? JSON.parse(fs.readFileSync(stateFile, "utf8")) : {};
const rows = fs.readFileSync(csv, "utf8").split(/\r?\n/)
  .filter((l) => l.trim() && !l.trim().startsWith("#"))
  .map((l) => { const [e, p] = l.split(","); return { email: (e || "").trim(), password: (p || "").trim() }; })
  .filter((r) => r.email && r.password);

const now = Date.now();
const due = [];
for (const r of rows) {
  const st = state[r.email];
  if (!st) { due.push({ ...r, reason: "从没登录" }); continue; }
  const age = (now - (st.at || 0)) / 86400000;
  if (age >= cycle) due.push({ ...r, reason: `已 ${age.toFixed(1)} 天` });
}

console.log(`清单 ${rows.length} 个号 | 状态记录 ${Object.keys(state).length} 个 | 本轮该重登 ${due.length} 个 | 本次处理 ${Math.min(max, due.length)} 个`);
if (!due.length) { console.log("没有需要重登的号。"); process.exit(0); }

const batch = due.slice(0, max);
for (const b of batch) console.log(`  - ${b.email}（${b.reason}）`);

const tmp = path.join(__dirname, ".due.csv");
fs.writeFileSync(tmp, batch.map((b) => `${b.email},${b.password}`).join("\n"), { mode: 0o600 });
const r = spawnSync(process.execPath, [path.join(__dirname, "batch-login.js"), "--csv", tmp, "--delay", String(delay), "--retry", "2", "--headless"], { stdio: "inherit" });
fs.unlinkSync(tmp);
process.exit(r.status || 0);
