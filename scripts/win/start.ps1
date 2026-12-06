# start.ps1 —— 用 Windows 原生版启动网关（不依赖 WSL）。
#
# ## 为什么有这个脚本
#
# 2026-12-06 根因分析：网关原本是 Linux ELF，只能跑在 WSL 里；客户端在 Windows，
# 跨边界就必须依赖 wslrelay 的端口转发，而 wslrelay 在网关/中继重启后会把转发卡死
# （无配置入口，只能 wsl --shutdown）。2026-12-05 一天断了四次。
#
# 源码是纯 Go，交叉编译的 Windows 版已验证可用。跑在 Windows 上就没有 WSL、
# 没有 wslrelay、没有端口转发、没有 7865 中继。
#
# ## 和 WSL 版共享数据
#
# `config/config.json` 里全是相对路径（`./auths`、`./data/state.json`），
# 所以两个版本只要**工作目录相同**就共用同一份账号和台账。
# **但它们不能同时跑** —— 会抢同一份 state.json。切换必须走 switch.ps1。
#
# ## 用法
#
#   .\scripts\win\start.ps1                     # 正式端口（config.json 里的 7864）
#   .\scripts\win\start.ps1 -TestMode           # 测试模式：7867 + 独立数据目录
#   .\scripts\win\start.ps1 -Port 7867          # 指定端口（改的是内存里的配置副本）
#
# 退出码：0 启动成功 / 1 启动失败
param(
  [int]$Port = 0,
  [switch]$TestMode,
  [int]$WaitSeconds = 15
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Set-Location $Root

function Say($msg) { Write-Host "==> $msg" }

# 写 JSON 配置**不能带 BOM**。
#
# 实测（2026-12-06）：PowerShell 5.1 的 `Set-Content -Encoding UTF8` 会写入 BOM（U+FEFF），
# 而 Go 的 encoding/json 直接报
#   `invalid character '\ufeff' looking for beginning of value`
# 网关起不来。PowerShell 7+ 的 UTF8 不带 BOM，但本项目不能假设用户装了 7。
#
# 所以统一走 .NET 的 WriteAllText + UTF8Encoding($false)。
function Write-JsonNoBom($obj, $path) {
  $json = $obj | ConvertTo-Json -Depth 20
  $enc = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($path, $json, $enc)
}

# 二进制：正式用 app\tw2api.exe，测试模式用 app\tw2api.exe（同一个产物，只是配置不同）
$Exe = Join-Path $Root "app\tw2api.exe"
if (-not (Test-Path $Exe)) {
  Write-Error "找不到 $Exe —— 先跑 bash scripts/build-patched.sh --windows"
  exit 1
}

# 已在跑就不重复起（幂等）
$existing = Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -eq $Exe }
if ($existing) {
  Say "已在运行（PID $($existing[0].Id)），不重复启动"
  exit 0
}

if ($TestMode) {
  # 测试模式：独立目录 + 独立端口，绝不碰线上数据
  $TestDir = Join-Path $Root "work\takeover\wintest"
  New-Item -ItemType Directory -Force -Path "$TestDir\auths", "$TestDir\data" | Out-Null
  $testPort = if ($Port -gt 0) { $Port } else { 7867 }

  # 从主配置派生测试配置（只改端口和路径，其余逐项保留）
  $cfg = Get-Content (Join-Path $Root "config\config.json") -Raw | ConvertFrom-Json
  $cfg.listen = "127.0.0.1:$testPort"
  $cfg.auth_dir = ($TestDir -replace '\\', '/') + "/auths"
  $cfg.state_file = ($TestDir -replace '\\', '/') + "/data/state.json"
  Write-JsonNoBom $cfg (Join-Path $TestDir "config.json")

  # 测试账号：从正式池挑额度最足的 1 个（避免用到已耗尽的号导致误判）
  if (-not (Get-ChildItem "$TestDir\auths\*.json" -ErrorAction SilentlyContinue)) {
    $best = Get-ChildItem (Join-Path $Root "auths\*.json") |
      ForEach-Object {
        $j = Get-Content $_ -Raw | ConvertFrom-Json
        [pscustomobject]@{ File = $_; Credits = [double]($j.account.credits) }
      } | Sort-Object Credits -Descending | Select-Object -First 1
    if ($best) { Copy-Item $best.File "$TestDir\auths\" }
  }

  $ConfigPath = Join-Path $TestDir "config.json"
  $WorkDir = $TestDir
  Say "测试模式：端口 $testPort，目录 $TestDir（不碰线上）"
} else {
  $ConfigPath = Join-Path $Root "config\config.json"
  $WorkDir = $Root
  if ($Port -gt 0) {
    # 正式配置但临时改端口：写一份副本，不动原文件
    $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    $cfg.listen = "127.0.0.1:$Port"
    $ConfigPath = Join-Path $env:TEMP "tw2api-config-$Port.json"
    Write-JsonNoBom $cfg $ConfigPath
    Say "临时配置：端口 $Port（原 config.json 未改）"
  } else {
    Say "正式模式：用 config/config.json"
  }
}

$LogDir = Join-Path $WorkDir "data"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

# 日志**沿用 WSL 版的文件名 data\tw2api.log**，不要另起一个名字。
#
# 原因：`scripts/reconcile.py` / `credits-status.sh` / 面板的日志视图都读这个文件。
# 2026-12-06 首次部署时用了 `tw2api-win.out.log`，结果新日志和 7MB 历史日志分裂，
# 按旧名字读的脚本从此看不到新请求 —— 这种「换平台换了个文件名」的坑，
# 排查时会浪费一整轮才发现。
$OutLog = Join-Path $LogDir "tw2api.log"
$ErrLog = Join-Path $LogDir "tw2api-win.err.log"   # 只留极端情况（进程级崩溃）

# 日志轮转（照 start-all.sh 的规则：> 50MB 轮转，保留 5 份）。
# WSL 版靠 start-all.sh 做这件事；Windows 版没有那个脚本了，逻辑搬到这里。
$MaxLogBytes = 50MB
$KeepLogs = 5
if ((Test-Path $OutLog) -and (Get-Item $OutLog).Length -gt $MaxLogBytes) {
  for ($i = $KeepLogs - 1; $i -ge 1; $i--) {
    $old = "$OutLog.$i"
    if (Test-Path $old) { Move-Item $old "$OutLog.$($i + 1)" -Force }
  }
  Move-Item $OutLog "$OutLog.1" -Force
  Say "日志已轮转（旧文件 > 50MB）"
}

Say "启动 $Exe"

# **不能用 Start-Process -RedirectStandardOutput**。
#
# 实测（2026-12-06）：`Start-Process -RedirectStandardOutput` 在 `powershell -File`
# 调用下会让**调用方一直等到子进程退出** —— switch.ps1 调到这一步就卡死，
# 表现成「切换脚本挂起」，而网关其实已经正常启动了。
#
# 改用 cmd 的 `start /b`：cmd 立刻返回，子进程完全脱离（重定向由 cmd 做）。
# 父进程是谁不重要，靠 healthz 判断成败。
$cmdLine = '/c start /b "" "' + $Exe + '" -config "' + $ConfigPath + '" >> "' + $OutLog + '" 2>&1'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "cmd.exe"
$psi.Arguments = $cmdLine
$psi.WorkingDirectory = $WorkDir
$psi.WindowStyle = "Hidden"
$psi.CreateNoWindow = $true
$psi.UseShellExecute = $false
[System.Diagnostics.Process]::Start($psi) | Out-Null

# 等 healthz 就绪（不要只 sleep 固定秒数：加载 40 个账号要 2-3 秒，机器慢时更久）
$listen = (Get-Content $ConfigPath -Raw | ConvertFrom-Json).listen
Say "等待 healthz（$listen，最多 ${WaitSeconds}s）"
$ok = $false
$proc = $null
for ($i = 0; $i -lt $WaitSeconds; $i++) {
  Start-Sleep -Milliseconds 700
  try {
    $r = Invoke-WebRequest "http://$listen/healthz" -TimeoutSec 3 -UseBasicParsing
    if ($r.StatusCode -eq 200) { $ok = $true; break }
  } catch { }
  # 进程不存在了就别再等（配置错、端口占用等会立刻退出）
  if (-not $proc) {
    $proc = Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
      Where-Object { $_.Path -eq $Exe } | Select-Object -First 1
  }
}

if ($ok) {
  $p = Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -eq $Exe } | Select-Object -First 1
  Say "就绪：http://$listen/healthz  (PID $($p.Id))"
  Say "面板：http://$listen/panel/"
  exit 0
}

Write-Host "启动失败。日志尾部：" -ForegroundColor Red
if (Test-Path $ErrLog) { Get-Content $ErrLog -Tail 20 }
if (Test-Path $OutLog) { Get-Content $OutLog -Tail 20 }
Get-Process -Name "tw2api" -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -eq $Exe } | Stop-Process -Force -ErrorAction SilentlyContinue
exit 1
