<#
.SYNOPSIS
  补号：从 550 号表倒序取未入池的账号，登录并写 auths/。

.DESCRIPTION
  ## 为什么有这个脚本

  2026-12-11 补号时发现：
    - 原 `scripts/batch-login.js` 点「登录」后页面不跳转（试了 6 种改法都不行）
    - `work/takeover/refill.js` 用 debug-login 验证过的流程，一次跑通 20/20
    - 但它是临时脚本，且在 work/ 下（不进仓库）

  用户要求：「咱们不是早就弃用Wsl了吗，那你继续重写吧。」

  所以这个脚本把 refill.js 的逻辑固化成正式的 Windows 原生工具：
    - 纯 PowerShell 入口，不依赖 WSL
    - 自动从 550 号表算未入池的号（不靠手工维护 CSV）
    - 登录 → 校验隐私模式 → 写 auths/ → 提示重启网关

.PARAMETER Count
  补多少个，默认 20。

.PARAMETER Sheet
  550 号表路径，默认 D:\12412\Documents\TRAE 账号领取表 - Sheet1.csv

.PARAMETER DryRun
  只列出会补哪些号，不实际登录。

.EXAMPLE
  .\scripts\win\refill.ps1 -Count 20
  .\scripts\win\refill.ps1 -Count 5 -DryRun
#>
[CmdletBinding()]
param(
  [int]$Count = 20,
  [string]$Sheet = "D:\12412\Documents\TRAE 账号领取表 - Sheet1.csv",
  [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not (Test-Path (Join-Path $Root "config\config.json"))) {
  $Root = "D:\12412\dsh工作区\projects\trae-pool-gateway"
}
Set-Location $Root

Write-Host "==> 项目根: $Root" -ForegroundColor Cyan

# ── 1. 找 node 和 playwright
$node = $null
foreach ($c in @(
  "D:\12412\dsh-home\dsh-runtimes\dsh-primary-runtime\dependencies\node\bin\node.exe",
  "D:\node.exe",
  (Get-Command node -ErrorAction SilentlyContinue).Source
)) {
  if ($c -and (Test-Path $c)) { $node = $c; break }
}
if (-not $node) { throw "找不到 node.exe" }
Write-Host "==> node: $node"

$nm = Join-Path $Root "work\node_modules"
if (-not (Test-Path (Join-Path $nm "playwright-core"))) {
  throw "缺少 playwright-core。先跑：cd $Root\work; npm install playwright-core"
}
$env:NODE_PATH = $nm

# ── 2. 读 550 号表，算未入池的
if (-not (Test-Path $Sheet)) { throw "找不到号表: $Sheet" }

Write-Host "==> 读号表: $Sheet"
$rows = Import-Csv -Path $Sheet -Encoding UTF8 | Where-Object {
  $_.'序号' -match '^\d+$' -and $_.'登录邮箱' -and $_.'初始密码'
}
Write-Host "    表内 $($rows.Count) 行"

# 已入池的邮箱
$used = @{}
Get-ChildItem (Join-Path $Root "auths\*.json") -ErrorAction SilentlyContinue | ForEach-Object {
  try {
    $j = Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    $e = $j.account.email
    if ($e) { $used[$e] = $true }
  } catch {}
}
Write-Host "    已入池 $($used.Count) 个"

# 未入池 + 按序号倒序
$avail = $rows | Where-Object { -not $used.ContainsKey($_.'登录邮箱') } |
  Sort-Object { [int]$_.'序号' } -Descending

Write-Host "    未入池 $($avail.Count) 个"
if ($avail.Count -eq 0) { Write-Host "没有可补的号" -ForegroundColor Yellow; return }

$pick = $avail | Select-Object -First $Count
Write-Host ""
Write-Host "==> 本次补 $($pick.Count) 个（倒序）:" -ForegroundColor Green
$pick | ForEach-Object {
  Write-Host ("    seq={0,-4} {1}  {2}" -f $_.'序号', $_.'登录邮箱', $_.'姓名')
}

if ($DryRun) {
  Write-Host ""
  Write-Host "（DryRun，不实际登录）" -ForegroundColor Yellow
  return
}

# ── 3. 写临时 CSV（refill.js 要的格式）
$csv = Join-Path $Root "work\takeover\refill-batch.csv"
New-Item -ItemType Directory -Force -Path (Split-Path $csv) | Out-Null
"email,password" | Set-Content -Path $csv -Encoding ASCII
$pick | ForEach-Object {
  "$($_.'登录邮箱'),$($_.'初始密码')" | Add-Content -Path $csv -Encoding ASCII
}
Write-Host "==> 待登录清单: $csv"

# ── 4. 调 refill.js 登录
$refillJs = Join-Path $Root "scripts\win\refill-login.js"
if (-not (Test-Path $refillJs)) { throw "找不到 $refillJs" }

Write-Host ""
Write-Host "==> 开始登录（每个约 15-20 秒）" -ForegroundColor Cyan
& $node $refillJs --csv $csv
$code = $LASTEXITCODE

Write-Host ""
if ($code -eq 0) {
  Write-Host "==> 全部成功" -ForegroundColor Green
} else {
  Write-Host "==> 有失败，检查上面的输出" -ForegroundColor Yellow
}

# ── 5. 提示重启
$now = (Get-ChildItem (Join-Path $Root "auths\*.json")).Count
Write-Host ""
Write-Host "==> auths 现有 $now 个" -ForegroundColor Cyan
Write-Host "    网关启动时加载 auths，新号要重启才生效：" -ForegroundColor Yellow
Write-Host "      .\scripts\win\stop.ps1; .\scripts\win\start.ps1"
