# watchdog.ps1 —— Windows 原生版看门狗（替代 scripts/watchdog.sh）。
#
# ## 为什么必须有
#
# Windows 开机自启只跑一次。如果 tw2api.exe 之后崩溃、被 OOM 杀掉、或被误杀，
# 没有任何东西会重启它 —— 表现就是用户说的「怎么又挂了」。
#
# ## 和 WSL 版 watchdog.sh 的关键差异
#
# WSL 版曾经因为在检查一个已关闭的 7865 端口而**反复重启整个服务**（2026-12-05
# 19:39~19:43 重启 6 次）。这里只检查一个东西：**本进程的 healthz**。
# 没有中继、没有第二端口、没有「顺便看一眼别的服务」——看门狗只该管一件事。
#
# ## 用法
#
#   .\scripts\win\watchdog.ps1              # 前台守护（由计划任务拉起）
#   .\scripts\win\watchdog.ps1 -Once        # 只检查一次（给计划任务/手动用）
#
# 判定：连续 3 次 healthz 失败才重启，避免上游抖动误判。
param(
  [switch]$Once,
  [int]$IntervalSeconds = 30,
  [int]$FailThreshold = 3
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Set-Location $Root

$Exe = Join-Path $Root "app\tw2api.exe"
$ConfigPath = Join-Path $Root "config\config.json"
$LogFile = Join-Path $Root "data\watchdog-win.log"

function Log($msg) {
  $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $msg"
  Add-Content -Path $LogFile -Value $line -Encoding UTF8
  Write-Host $line
}

$listen = (Get-Content $ConfigPath -Raw | ConvertFrom-Json).listen
$HealthUrl = "http://$listen/healthz"

function Test-Healthy {
  try {
    $r = Invoke-WebRequest $HealthUrl -TimeoutSec 5 -UseBasicParsing
    return ($r.StatusCode -eq 200)
  } catch { return $false }
}

function Test-Alive {
  return [bool](Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -eq $Exe })
}

function Invoke-Check {
  if (Test-Healthy) { return $true }
  if (Test-Alive) { Log "healthz 不通，但进程还在（可能正在启动或卡住）" }
  else { Log "进程不在" }
  return $false
}

if ($Once) {
  if (Invoke-Check) { exit 0 } else { exit 1 }
}

Log "看门狗启动（间隔 ${IntervalSeconds}s，连续 $FailThreshold 次失败才重启）"
$fails = 0

while ($true) {
  if (Invoke-Check) {
    if ($fails -gt 0) { Log "已恢复（之前连续失败 $fails 次）"; $fails = 0 }
  } else {
    $fails++
    Log "连续失败 $fails/$FailThreshold"
    if ($fails -ge $FailThreshold) {
      Log "超过阈值，重启网关"
      # 只重启网关本身，不碰数据、不碰别的进程。
      #
      # **必须走 cmd 重定向，不能直接 `& start.ps1`**。
      #
      # 2026-12-08 事故：看门狗日志停在 2026-12-06 11:44「超过阈值，重启网关」，
      # 之后再无记录 —— 它卡死在那次 start.ps1 调用里，整整两天没监控。
      # 结果 2026-12-08 10:04 网关被杀（用户重启 DSH 时带走）时无人拉起，
      # 服务中断近 5 分钟才被用户发现。
      #
      # 根因：start.ps1 里启动网关用 `cmd /c start /b`，但**如果调用方的 stdout
      # 是管道/重定向文件，子进程会继承那个句柄**，start.ps1 的「等 healthz」
      # 循环之后仍然等不到 EOF，调用方（看门狗）就一直挂着。
      #
      # 修法同 switch.ps1：把 start.ps1 的输出重定向到文件，断开继承。
      $startLog = Join-Path $Root "data\watchdog-restart.log"
      cmd /c "powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\start.ps1`" > `"$startLog`" 2>&1"
      Log "重启完成（退出码 $LASTEXITCODE，日志 data\watchdog-restart.log）"
      $fails = 0
    }
  }
  Start-Sleep -Seconds $IntervalSeconds
}
