# stop.ps1 —— 停掉 Windows 原生版网关。
#
# **只杀「本安装目录」的进程**，不按进程名杀。
#
# 2026-12-04 真实事故：`pkill -x tw2api` 把生产实例杀了，而沙箱自己没 data/ 起不来，
# 生产直接 502。按 exe 绝对路径匹配才是安全的身份标识。
#
# 用法：
#   .\scripts\win\stop.ps1           # 停正式实例
#   .\scripts\win\stop.ps1 -TestMode # 停测试实例
param([switch]$TestMode)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

$Exe = Join-Path $Root "app\tw2api.exe"
$procs = Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -eq $Exe }

if ($TestMode) {
  # 测试实例也是同一个 exe，靠命令行里的 wintest 区分
  $procs = $procs | Where-Object {
    (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine -like "*wintest*"
  }
}

if (-not $procs) {
  Write-Host "==> 没有在运行的实例（$Exe）"
  exit 0
}

foreach ($p in $procs) {
  Write-Host "==> 停止 PID $($p.Id)"
  $p | Stop-Process -Force
}
Start-Sleep -Seconds 2
Write-Host "==> 已停止"
