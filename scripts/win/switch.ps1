# switch.ps1 —— 从 WSL 版切到 Windows 原生版（可回滚）。
#
# ## 切换做什么
#
#   1. 前置检查：Windows 版二进制存在且是 PE、WSL 版在跑、端口空闲
#   2. 备份：state.json / config.json / 当前 WSL 二进制
#   3. 停 WSL 版（网关 + 快照 + 看门狗 + 7865 中继，如果还在）
#   4. 起 Windows 版
#   5. 验收：healthz + 真实模型调用（从 Windows 侧，AGENTS.md 第 13 条）
#   6. 失败自动回滚
#
# ## 为什么必须停 WSL 版
#
# 两个版本共享同一份 `auths/` 和 `data/state.json`（config.json 里是相对路径）。
# 同时跑会互相覆盖 state.json，账号状态会错乱。
#
# ## 回滚
#
#   .\scripts\win\rollback.ps1
#
# 用法：
#   .\scripts\win\switch.ps1              # 正式切换
#   .\scripts\win\switch.ps1 -DryRun      # 只做检查，不动任何东西
param(
  [switch]$DryRun,
  [int]$VerifyTimeoutSeconds = 60
)

$ErrorActionPreference = "Stop"

# ── WSL 检测（2026-12-11）─────────────────────────────────────────────
# 这个脚本是「从 WSL 版迁移」用的，需要本机装过 WSL。
# 全新部署（朋友拿到仓库直接跑）用不到它 —— 用 scripts\win\start.ps1。
$wslCmd = Get-Command wsl -ErrorAction SilentlyContinue
if (-not $wslCmd) {
  Write-Host "==> 本机没有 WSL，这个脚本用不上。" -ForegroundColor Yellow
  Write-Host ""
  Write-Host "    这个脚本的作用是「从 WSL 版迁移到 Windows 原生版」。"
  Write-Host "    全新部署不需要迁移，直接用："
  Write-Host ""
  Write-Host "        .\scripts\win\start.ps1"
  Write-Host ""
  exit 0
}
# ────────────────────────────────────────────────────────────────────
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Set-Location $Root

function Say($m) { Write-Host "==> $m" }
function Fail($m) { Write-Host "==> 失败：$m" -ForegroundColor Red; exit 1 }

# ── 1. 前置检查 ────────────────────────────────────────────────────
Say "前置检查"

$Exe = Join-Path $Root "app\tw2api.exe"
if (-not (Test-Path $Exe)) {
  Fail "找不到 app\tw2api.exe —— 先跑：bash scripts/build-patched.sh --windows"
}
$head = [System.IO.File]::ReadAllBytes($Exe)[0..1]
if ($head[0] -ne 0x4D -or $head[1] -ne 0x5A) { Fail "app\tw2api.exe 不是 Windows PE（缺 MZ 魔数）" }
Say "  Windows 二进制 ✓（$([Math]::Round((Get-Item $Exe).Length/1MB,1)) MB）"

$cfg = Get-Content (Join-Path $Root "config\config.json") -Raw | ConvertFrom-Json
$listen = $cfg.listen
Say "  监听地址：$listen"

# 已有 Windows 实例在跑就不重复切
$winProc = Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -eq $Exe }
if ($winProc) { Say "  Windows 版已在运行（PID $($winProc[0].Id)），无需切换"; exit 0 }

# 端口占用检查：WSL 版此时应该还占着，切换前会先停它。
# 这里只确认「不是被别的程序占着」——WSL 版是稍后要停的。
$occupiedByWsl = $false
try {
  $r = Invoke-WebRequest "http://$listen/healthz" -TimeoutSec 5 -UseBasicParsing
  if ($r.StatusCode -eq 200) { $occupiedByWsl = $true; Say "  WSL 版在线（切换时会停掉）" }
} catch { Say "  WSL 版未在线" }

if ($DryRun) {
  Say "DryRun：检查通过，不做任何改动"
  exit 0
}

# ── 2. 备份 ────────────────────────────────────────────────────────
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
Say "备份（后缀 $stamp）"
Copy-Item (Join-Path $Root "data\state.json") (Join-Path $Root "data\state.json.bak-$stamp") -ErrorAction SilentlyContinue
Copy-Item (Join-Path $Root "config\config.json") (Join-Path $Root "config\config.json.bak-$stamp") -ErrorAction SilentlyContinue
if (Test-Path (Join-Path $Root "app\tw2api")) {
  Copy-Item (Join-Path $Root "app\tw2api") (Join-Path $Root "app\tw2api.linux-$stamp")
}
Say "  完成"

# ── 3. 停 WSL 版 ───────────────────────────────────────────────────
Say "停 WSL 版（网关 + 快照 + 看门狗 + 7865 中继）"
wsl -e bash -lc "cd '$PROJECT_ROOT' && bash scripts/start-all.sh --stop" 2>&1 | Out-Null
# watchdog.sh 是独立进程，start-all 不管它
wsl -e bash -lc "pkill -f 'scripts/watchdog.sh' 2>/dev/null; pkill -f 'port-alias.py' 2>/dev/null; true" 2>&1 | Out-Null
Start-Sleep -Seconds 3

# 确认端口真的空了
$stillUp = $false
try { Invoke-WebRequest "http://$listen/healthz" -TimeoutSec 3 -UseBasicParsing | Out-Null; $stillUp = $true } catch { }
if ($stillUp) { Fail "WSL 版没停下来，端口仍被占用。请手动检查：wsl -e bash -lc 'ss -ltnp | grep ${listen}'" }
Say "  端口已释放"

# ── 4. 起 Windows 版 ───────────────────────────────────────────────
Say "启动 Windows 版"
# 调用方必须**不捕获 start.ps1 的 stdout**。
#
# 实测（2026-12-06）：如果调用方的 stdout 是管道（CI、某些终端、AI agent 的工具），
# `& start.ps1` 会让 switch.ps1 一直等到网关进程退出 —— 因为 start.ps1 启动的
# 网关继承了那条管道的写端。「就绪」已经打出来了，但脚本看起来卡死。
# 重定向到日志文件后 1.2 秒就返回。
$startLog = Join-Path $Root "data\switch-start.log"
cmd /c "powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\start.ps1`" > `"$startLog`" 2>&1"
if ($LASTEXITCODE -ne 0) {
  Say "Windows 版启动失败（日志：$startLog），执行回滚"
  Get-Content $startLog -Tail 15 -ErrorAction SilentlyContinue
  & (Join-Path $PSScriptRoot "rollback.ps1")
  exit 1
}
Get-Content $startLog -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }

# ── 5. 验收（必须从 Windows 侧打真实请求，AGENTS.md 第 13 条）────
Say "验收：healthz + 真实模型调用"
$apiKey = $cfg.api_key
$models = @("cn:minimax-m4", "cn:DeepSeek-V4.1-Flash-1017")
$okAll = $true
foreach ($m in $models) {
  $body = @{ model = $m; messages = @(@{ role = "user"; content = "ping" }); max_tokens = 8; stream = $false } | ConvertTo-Json -Depth 5
  $ok = $false
  for ($i = 0; $i -lt 3; $i++) {
    try {
      $r = Invoke-WebRequest "http://$listen/v1/chat/completions" -Method Post `
        -Headers @{ Authorization = "Bearer $apiKey" } -ContentType "application/json" `
        -Body $body -TimeoutSec $VerifyTimeoutSeconds -UseBasicParsing
      if ($r.StatusCode -eq 200) { $ok = $true; break }
    } catch { Start-Sleep -Seconds 2 }
  }
  if ($ok) { Say "  $m → 200 ✓" } else { Say "  $m → 失败" -ForegroundColor Red; $okAll = $false }
}

if (-not $okAll) {
  Say "验收未通过，回滚到 WSL 版"
  & (Join-Path $PSScriptRoot "rollback.ps1")
  exit 1
}

Say "切换完成。Windows 原生版正在服务 $listen"
Say "  面板：http://$listen/panel/"
Say "  日志：data\tw2api-win.err.log"
Say "  回滚：.\scripts\win\rollback.ps1"
Say ""
Say "建议接着做（可选）：把看门狗注册成计划任务"
Say "  schtasks /Create /TN 'tw2api-watchdog' /SC ONSTART /RL HIGHEST /TR \"powershell -WindowStyle Hidden -File '$PSScriptRoot\watchdog.ps1'\" /F"
