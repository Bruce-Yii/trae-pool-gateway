# rollback.ps1 —— 从 Windows 原生版回滚到 WSL 版。
#
# switch.ps1 验收失败时会自动调这个；也可以手动执行。
#
# ## 做什么
#
#   1. 停 Windows 版
#   2. 恢复最近一次切换时备份的 state.json（如果有）
#   3. 起 WSL 版（start-all.sh）
#   4. 验收：从 Windows 侧打真实请求
#
# ## 为什么不自动恢复 state.json
#
# 备份是「切换前」的快照。如果切换后 Windows 版已经跑了一会儿，它有**更新的**账号状态
# （额度消耗、冷却）。盲目恢复旧快照会丢掉这段时间的数据。
#
# 所以默认**不恢复** state.json，只在报告里告诉用户备份在哪，
# 需要时手动决定（`-RestoreState` 显式要求才恢复）。
param(
  [switch]$RestoreState,
  [int]$VerifyTimeoutSeconds = 60
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Set-Location $Root

function Say($m) { Write-Host "==> $m" }

$cfg = Get-Content (Join-Path $Root "config\config.json") -Raw | ConvertFrom-Json
$listen = $cfg.listen

# ── 1. 停 Windows 版 ───────────────────────────────────────────────
Say "停 Windows 版"
# 同样重定向输出：调用方 stdout 是管道时，直接 & 调用会让脚本卡住（见 switch.ps1 的注释）
cmd /c "powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\stop.ps1`" > `"$Root\data\rollback-stop.log`" 2>&1"
Get-Content "$Root\data\rollback-stop.log" -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
Start-Sleep -Seconds 2

# 确认端口空了再起 WSL 版，否则 WSL 版会 bind 失败
$stillUp = $false
try { Invoke-WebRequest "http://$listen/healthz" -TimeoutSec 3 -UseBasicParsing | Out-Null; $stillUp = $true } catch { }
if ($stillUp) { Say "端口仍被占用，等待 5 秒"; Start-Sleep -Seconds 5 }

# ── 2. 可选恢复 state.json ─────────────────────────────────────────
$latestBak = Get-ChildItem (Join-Path $Root "data\state.json.bak-*") -ErrorAction SilentlyContinue |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1

if ($RestoreState -and $latestBak) {
  Say "恢复 state.json（来自 $($latestBak.Name)）"
  Copy-Item $latestBak.FullName (Join-Path $Root "data\state.json") -Force
} elseif ($latestBak) {
  Say "state.json 备份保留在：$($latestBak.FullName)"
  Say "  （默认不恢复：Windows 版这段时间可能已产生更新的状态。需要时加 -RestoreState）"
}

# ── 3. 起 WSL 版 ───────────────────────────────────────────────────
Say "启动 WSL 版"
wsl -e bash -lc "cd '/mnt/d/12412/dsh工作区/projects/trae-pool-gateway' && bash scripts/start-all.sh" 2>&1 | ForEach-Object { Say "  $_" }

# ── 4. 验收 ────────────────────────────────────────────────────────
Say "验收：从 Windows 侧打真实请求（AGENTS.md 第 13 条）"
$ok = $false
for ($i = 0; $i -lt 5; $i++) {
  Start-Sleep -Seconds 3
  try {
    $body = @{ model = "cn:minimax-m4"; messages = @(@{ role = "user"; content = "ping" }); max_tokens = 8; stream = $false } | ConvertTo-Json -Depth 5
    $r = Invoke-WebRequest "http://$listen/v1/chat/completions" -Method Post `
      -Headers @{ Authorization = "Bearer $($cfg.api_key)" } -ContentType "application/json" `
      -Body $body -TimeoutSec $VerifyTimeoutSeconds -UseBasicParsing
    if ($r.StatusCode -eq 200) { $ok = $true; break }
  } catch { }
}

if ($ok) {
  Say "回滚完成，WSL 版正在服务 $listen"
  exit 0
}

Say "回滚后仍不通 —— 需要人工介入" -ForegroundColor Red
Say "  wsl -e bash -lc 'cd /mnt/d/12412/dsh工作区/projects/trae-pool-gateway && bash scripts/start-all.sh --status'"
exit 1
