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

# **用 WMI 创建进程，不要用 Start-Process / cmd start /b**。
#
# 2026-12-08 事故：用户重启 DSH，网关和看门狗一起没了，服务中断 5 分钟。
#
# 根因：用 DSH 的 shell 工具启动的进程会继承 DSH 的 **Windows Job Object**。
# Job Object 可以设「关闭时杀掉所有成员」，DSH 重启 = 关闭那个 Job = 网关照杀，
# **哪怕它早就不是 DSH 的子进程**（父进程已退出也没用，Job 成员身份是继承来的）。
#
# WMI 的 Win32_Process.Create 由 WmiPrvSE.exe 创建进程，**不继承调用者的 Job**，
# 所以 DSH 重启带不走它。这是不需要管理员权限的脱离方式（计划任务需要提权，实测
# `schtasks /Create` 报 Access is denied）。
#
# 日志重定向仍由 cmd 做：WMI 创建的是 cmd.exe，`>>` 在 cmd 里生效。
#
# **必须套一层 `conhost.exe --headless`，否则每次启动都弹一个命令行窗口。**
#
# 2026-12-10 用户报「一直弹命令行」。实测根因：WMI 的 Win32_Process.Create 创建的
# 是**新控制台进程**，Windows 会给它分配一个 PseudoConsoleWindow；本机默认终端是
# Windows Terminal（HKCU\Console\%%Startup 的 DelegationConsole 指向 WT），于是这个
# 隐藏的控制台被 WT 接管成**可见窗口**，而且因为 cmd.exe 是 tw2api 的父进程、会一直
# 活着，窗口就常驻不关。
#
# 复现与验证（2026-12-10，同一台机器）：
#   - `cmd.exe /c "..."`（原写法）        → 新增 1 个 PseudoConsoleWindow + 1 个 WT 窗口
#   - `conhost.exe --headless cmd.exe /c "..."` → 新增 0 个窗口，`>>` 重定向照常写入
#
# 所以只加 `conhost.exe --headless` 前缀：Job 脱离仍由 WMI 负责，日志重定向仍由 cmd
# 负责，只是把「新控制台」换成「无头控制台」。--headless 需要 Windows 10 1809+，
# 本机是 22631，满足。
$logDirForCmd = $LogDir -replace '\\', '\'
$cmdLine = 'conhost.exe --headless cmd.exe /c ""' + $Exe + '" -config "' + $ConfigPath + '" >> "' + $OutLog + '" 2>&1"'

$created = $false
$newPid = 0
try {
  $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine       = $cmdLine
    CurrentDirectory  = $WorkDir
  } -ErrorAction Stop
  if ($res.ReturnValue -eq 0) {
    $newPid = [int]$res.ProcessId
    $created = $true
    Say "已通过 WMI 创建（cmd PID $newPid，不受 DSH 重启影响）"
  } else {
    Say "WMI 创建失败（ReturnValue=$($res.ReturnValue)），退回 Process.Start"
  }
} catch {
  Say "WMI 创建异常（$($_.Exception.Message.Substring(0,[Math]::Min(60,$_.Exception.Message.Length)))），退回 Process.Start"
}

if (-not $created) {
  # 同样走 conhost --headless：`cmd /c start /b` 也会分配新控制台（见上面的说明）。
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = "conhost.exe"
  $psi.Arguments = '--headless cmd.exe /c ""' + $Exe + '" -config "' + $ConfigPath + '" >> "' + $OutLog + '" 2>&1'
  $psi.WorkingDirectory = $WorkDir
  $psi.WindowStyle = "Hidden"
  $psi.CreateNoWindow = $true
  $psi.UseShellExecute = $false
  [System.Diagnostics.Process]::Start($psi) | Out-Null
}

# 等 healthz 就绪（不要只 sleep 固定秒数：加载 60 个账号要 2-3 秒，机器慢时更久）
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
