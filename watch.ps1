#Requires -Version 5.1
<#
.SYNOPSIS
    AutoDL 实例 GPU 空闲监视器。

.DESCRIPTION
    每隔 N 秒 SSH 登录租用的 AutoDL 实例，读取 nvidia-smi；
    只要任意一张卡"显存占用低 + 利用率低"，就弹 Windows 窗口并响铃。
    空闲状态会每 N 分钟重复提醒一次；连续多次连不上实例也会提醒。

.PARAMETER ConfigPath
    配置文件路径，默认是脚本同目录下的 config.json。

.EXAMPLE
    .\watch.ps1 -Test
    弹一个测试窗口，确认弹窗和提示音正常。

.EXAMPLE
    .\watch.ps1 -Once
    只检查一次，打印每张显卡的状态，不进入循环。

.EXAMPLE
    .\watch.ps1
    常驻监视（直接双击 start-watch.cmd 效果相同）。
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [switch]$Once,
    [switch]$Test
)

$ErrorActionPreference = 'Stop'

# 注意：不能把 $PSScriptRoot 写进 param 默认值——用 -File 启动时那里是空的。
$script:Root = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $script:Root 'config.json' }

$script:LogDir    = Join-Path $script:Root 'logs'
$script:StateDir  = Join-Path $script:Root 'state'
$script:ProbePath = Join-Path $script:Root 'probe.py'
$script:AlertPath = Join-Path $script:Root 'show-alert.ps1'

foreach ($d in @($script:LogDir, $script:StateDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ---------------------------------------------------------------- helpers ----

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'ALERT', 'DEBUG')][string]$Level = 'INFO',
        [switch]$FileOnly
    )
    $line = "[{0}] {1,-5} {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $file = Join-Path $script:LogDir ('watch-{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    try { Add-Content -LiteralPath $file -Value $line -Encoding UTF8 } catch { }
    if ($FileOnly) { return }
    switch ($Level) {
        'ALERT' { Write-Host $line -ForegroundColor Black -BackgroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'DEBUG' { Write-Host $line -ForegroundColor DarkGray }
        default { Write-Host $line -ForegroundColor Gray }
    }
}

function Get-CfgValue {
    param($Obj, [string]$Name, $Default)
    if ($null -ne $Obj -and $null -ne $Obj.PSObject.Properties[$Name]) {
        $v = $Obj.$Name
        if ($null -ne $v) { return $v }
    }
    return $Default
}

function Show-Alert {
    param(
        [string]$Title,
        [string]$Message,
        [string[]]$Details = @(),
        [string]$Status = 'info'
    )
    $payload = [ordered]@{
        title            = $Title
        message          = $Message
        details          = @($Details)
        status           = $Status
        time             = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        autoCloseSeconds = $script:AutoCloseSeconds
        sound            = $script:SoundEnabled
        muteMinutes      = $script:MuteMinutes
        stateDir         = $script:StateDir
    }
    $file = Join-Path $env:TEMP ('autodl-alert-{0}.json' -f [guid]::NewGuid().ToString('N'))
    ($payload | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $file -Encoding UTF8

    $argList = @(
        '-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass',
        '-File', ('"{0}"' -f $script:AlertPath), '-AlertFile', ('"{0}"' -f $file)
    )
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden | Out-Null
}

function Test-Muted {
    $f = Join-Path $script:StateDir 'mute.json'
    if (-not (Test-Path -LiteralPath $f)) { return $false }
    try {
        $m = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([long]$m.untilUnix -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { return $true }
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    } catch {
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }
    return $false
}

function Invoke-Probe {
    $probeArgs = @(
        $script:ProbePath,
        '--host', [string]$CfgHost,
        '--port', [string]$CfgPort,
        '--user', [string]$CfgUser,
        '--timeout', [string]$CfgTimeout
    )
    if ($CfgPassword) { $probeArgs += @('--password', [string]$CfgPassword) }
    if ($CfgKeyFile)  { $probeArgs += @('--key-file', [string]$CfgKeyFile) }

    $text = (& $script:PythonExe @probeArgs 2>&1 | Out-String).Trim()
    $jsonLine = ($text -split "`r?`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
    if (-not $jsonLine) {
        return [pscustomobject]@{ ok = $false; error = 'probe_crashed'; detail = $text }
    }
    try {
        return $jsonLine | ConvertFrom-Json
    } catch {
        return [pscustomobject]@{ ok = $false; error = 'bad_json'; detail = $jsonLine }
    }
}

function Format-GpuLines {
    param($Gpus, [int[]]$FreeIndexes)
    $lines = foreach ($g in $Gpus) {
        $tag = ''
        if ($FreeIndexes -contains [int]$g.index) { $tag = '   <== 空闲' }
        'GPU{0}  {1}   显存 {2} / {3} MiB   利用率 {4}%   {5}C{6}' -f `
            $g.index, $g.name, $g.used_mb, $g.total_mb, $g.util, $g.temp_c, $tag
    }
    return @($lines)
}

# ---------------------------------------------------------------- config ----

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-Host "找不到配置文件: $ConfigPath" -ForegroundColor Red
    exit 1
}

$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

$InstanceName  = [string](Get-CfgValue $cfg 'instanceName' 'AutoDL 实例')
$CfgHost       = [string](Get-CfgValue $cfg.ssh 'host' '')
$CfgPort       = [int](Get-CfgValue $cfg.ssh 'port' 22)
$CfgUser       = [string](Get-CfgValue $cfg.ssh 'user' 'root')
$CfgPassword   = [string](Get-CfgValue $cfg.ssh 'password' '')
$CfgKeyFile    = [string](Get-CfgValue $cfg.ssh 'keyFile' '')
$CfgInterval   = [int](Get-CfgValue $cfg.probe 'intervalSeconds' 60)
$CfgTimeout    = [int](Get-CfgValue $cfg.probe 'timeoutSeconds' 15)
$FreeMemMb     = [double](Get-CfgValue $cfg.probe 'freeIfMemoryUsedBelowMb' 1000)
$FreeUtilPct   = [double](Get-CfgValue $cfg.probe 'freeIfUtilBelowPercent' 20)
$MaxFailures   = [int](Get-CfgValue $cfg.probe 'maxConsecutiveFailures' 3)
$RepeatMinutes = [double](Get-CfgValue $cfg.alert 'repeatMinutes' 5)
$script:AutoCloseSeconds = [int](Get-CfgValue $cfg.alert 'popupAutoCloseSeconds' 120)
$script:SoundEnabled     = [bool](Get-CfgValue $cfg.alert 'soundEnabled' $true)
$script:MuteMinutes      = [int](Get-CfgValue $cfg.alert 'muteMinutes' 120)

if ($CfgInterval -lt 10) { $CfgInterval = 10 }

$script:PythonExe = [string](Get-CfgValue $cfg 'pythonPath' 'python')
$pyCmd = Get-Command $script:PythonExe -ErrorAction SilentlyContinue
if (-not $pyCmd) {
    Write-Host "找不到 Python（当前配置 pythonPath = $script:PythonExe），请先安装 Python 或修改 config.json" -ForegroundColor Red
    exit 1
}
$script:PythonExe = $pyCmd.Source

# ------------------------------------------------------------ test modes ----

if ($Test) {
    Write-Host '弹出一个测试提醒窗口…（若无窗口出现，说明弹窗被系统策略拦截）' -ForegroundColor Cyan
    Show-Alert -Title '测试提醒：GPU 空闲了' `
        -Message '这是测试窗口。真实检测时，这里会显示哪张卡空出来、显存和利用率是多少。' `
        -Details @(
            'GPU0  NVIDIA GeForce RTX 4090   显存 0 / 24564 MiB   利用率 0%   46C   <== 空闲',
            'GPU1  NVIDIA GeForce RTX 4090   显存 18342 / 24564 MiB   利用率 97%   78C'
        ) -Status 'test'
    Start-Sleep -Seconds 2
    exit 0
}

$onceMode = [bool]$Once

if ($onceMode) {
    Write-Log '单次检查开始…'
}

# ----------------------------------------------------------- placeholder ----

$placeholder = (-not $CfgHost) -or ($CfgHost -match 'xxxx|example|your-host|your_host')
if ($placeholder -and -not $Test) {
    Write-Host 'config.json 还没填好：ssh.host / ssh.port / ssh.password 需要填成 AutoDL 控制台里的登录指令。' -ForegroundColor Red
    Write-Host '在 AutoDL 控制台点实例的「登录指令」，形如：' -ForegroundColor Yellow
    Write-Host '    ssh -p 30555 root@connect.xxxxx.seetacloud.com' -ForegroundColor Yellow
    Write-Host '把主机名、端口、root 密码分别填到 config.json 的 ssh 段。' -ForegroundColor Yellow
    exit 1
}

# ------------------------------------------------------------- main loop ----

$lastAlertAt = $null
$lastFailAlertAt = $null
$consecutiveFailures = 0
$lastState = $null

Write-Log ("开始监视【{0}】：每 {1} 秒检查一次；任意一张卡 显存 <= {2} MiB 且 利用率 <= {3}% 即视为空闲" -f `
        $InstanceName, $CfgInterval, $FreeMemMb, $FreeUtilPct)

try {
    while ($true) {
        $sw = [Diagnostics.Stopwatch]::StartNew()

        $probe = Invoke-Probe

        if (-not $probe.ok) {
            $consecutiveFailures++
            $errText = '{0} {1}' -f $probe.error, $probe.detail
            Write-Log ("检查失败（连续 {0}/{1} 次）：{2}" -f $consecutiveFailures, $MaxFailures, $errText) 'WARN'

            if ($consecutiveFailures -ge $MaxFailures) {
                $needAlert = ($null -eq $lastFailAlertAt) -or (((Get-Date) - $lastFailAlertAt).TotalMinutes -ge 30)
                if ($needAlert -and -not (Test-Muted)) {
                    Show-Alert -Title '连不上 AutoDL 实例' `
                        -Message ("已经连续 {0} 次连不上【{1}】。可能是实例已关机、正在开机，或者 SSH 端口/密码变了。" -f $consecutiveFailures, $InstanceName) `
                        -Details @("错误类型：$($probe.error)", "详细信息：$($probe.detail)") -Status 'error'
                    $lastFailAlertAt = Get-Date
                    Write-Log '已弹出「连不上实例」提醒' 'ALERT'
                }
            }
        }
        else {
            $consecutiveFailures = 0
            $lastFailAlertAt = $null

            $gpus = @($probe.gpus)
            $freeList = @($gpus | Where-Object {
                    ([double]$_.used_mb -le $FreeMemMb) -and ([double]$_.util -le $FreeUtilPct)
                })
            $freeIdx = @($freeList | ForEach-Object { [int]$_.index })

            $summary = ($gpus | ForEach-Object { "GPU$($_.index)=$($_.used_mb)MiB/$($_.util)%" }) -join '  '
            Write-Log ("检查完成：{0}/{1} 张卡空闲 | {2}" -f $freeList.Count, $gpus.Count, $summary) 'INFO' -FileOnly:($freeList.Count -eq 0)
            if ($freeList.Count -gt 0) {
                Write-Host ("  -> 空闲 {0}/{1}：{2}" -f $freeList.Count, $gpus.Count, (($freeIdx | ForEach-Object { "GPU$_" }) -join ', ')) -ForegroundColor Green
            }

            $isFree = ($freeList.Count -gt 0)
            if ($isFree) {
                if (Test-Muted) {
                    Write-Log 'GPU 空闲，但处于静音期，跳过弹窗' 'DEBUG'
                }
                elseif (($null -eq $lastAlertAt) -or (((Get-Date) - $lastAlertAt).TotalMinutes -ge $RepeatMinutes)) {
                    $lines = Format-GpuLines -Gpus $gpus -FreeIndexes $freeIdx
                    $msg = "【{0}】现在有 {1}/{2} 张卡空闲（显存 <= {3} MiB、利用率 <= {4}%），可以上去跑任务了。" -f `
                        $InstanceName, $freeList.Count, $gpus.Count, $FreeMemMb, $FreeUtilPct
                    Show-Alert -Title ("GPU 空闲：{0}/{1} 张卡可用" -f $freeList.Count, $gpus.Count) `
                        -Message $msg -Details $lines -Status 'free'
                    $lastAlertAt = Get-Date
                    Write-Log ("已弹窗提醒：{0}/{1} 张卡空闲" -f $freeList.Count, $gpus.Count) 'ALERT'
                }
            }
            else {
                $lastAlertAt = $null
            }

            $newState = if ($isFree) { 'free' } else { 'busy' }
            if ($null -ne $lastState -and $newState -ne $lastState) {
                Write-Log ("状态变化：{0} -> {1}" -f $lastState, $newState) 'INFO'
            }
            $lastState = $newState
        }

        if ($onceMode) { break }

        $sleep = [Math]::Max(1, $CfgInterval - [int]$sw.Elapsed.TotalSeconds)
        Start-Sleep -Seconds $sleep
    }
}
finally {
    if (-not $onceMode) { Write-Log '监视已停止' }
}