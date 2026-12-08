#Requires -Version 5.1
<#
.SYNOPSIS
    AutoDL 抢卡监视器：盯住你那台实例所在机器有没有空闲 GPU，有就用弹窗叫你（并可自动开机）。

.DESCRIPTION
    每隔 N 秒调用 autodl.py，向 AutoDL 查询实例状态和所在机器的空闲卡数量。
    - 有卡可开机：立刻弹窗（可选：自动执行开机）
    - 没卡：安静地继续等，只在日志里记录
    依赖：python（config.json 里的 pythonPath 或默认路径）、show-alert.ps1。

.PARAMETER ConfigPath
    配置文件路径，默认脚本同目录 config.json。

.EXAMPLE
    .\watch-stock.ps1 -Test
    弹一个测试窗口。

.EXAMPLE
    .\watch-stock.ps1 -Once
    只查一次，打印当前状态，不进入循环。

.EXAMPLE
    .\watch-stock.ps1 -SimulateFree
    假装"有卡了"，用来验证弹窗，不会真的开机。
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [switch]$Once,
    [switch]$Test,
    [switch]$SimulateFree
)

$ErrorActionPreference = 'Stop'

# 统一按 UTF-8 读写子进程输出，避免中文变成乱码
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }

$script:Root = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $script:Root 'config.json' }

$script:LogDir       = Join-Path $script:Root 'logs'
$script:StateDir     = Join-Path $script:Root 'state'
$script:AlertPath    = Join-Path $script:Root 'show-alert.ps1'
$script:AutodlPath   = Join-Path $script:Root 'autodl.py'
$script:StateFile    = Join-Path $script:StateDir 'stock-state.json'

New-Item -ItemType Directory -Path $script:LogDir, $script:StateDir -Force | Out-Null

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO', [switch]$FileOnly)
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $file = Join-Path $script:LogDir ('watch-stock-{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    Add-Content -LiteralPath $file -Value $line -Encoding UTF8
    if (-not $script:Hidden -and -not $FileOnly) {
        switch ($Level) {
            'ERROR' { Write-Host $line -ForegroundColor Red }
            'WARN'  { Write-Host $line -ForegroundColor Yellow }
            'OK'    { Write-Host $line -ForegroundColor Green }
            default { Write-Host $line }
        }
    }
}

function Find-Python {
    $cands = @()
    if ($script:PythonPath) { $cands += $script:PythonPath }
    $cands += 'D:\Python\Python 3.12.3\python.exe'
    $cands += (Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c)) {
            try {
                $v = & $c --version 2>$null
                if ("$v" -match '^Python 3\.') { return $c }
            } catch { }
        }
    }
    return $null
}

function Invoke-Autodl {
    param([string]$Command)
    $env:PYTHONIOENCODING = 'utf-8'
    $out = & $script:PythonExe $script:AutodlPath $Command --config $ConfigPath 2>&1
    $text = ($out | Out-String).Trim()
    if (-not $text) { throw "autodl.py $Command 没有任何输出" }
    $line = ($text -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1)
    if (-not $line) { throw "autodl.py $Command 输出不是 JSON：$text" }
    return ($line | ConvertFrom-Json)
}

function Read-State {
    if (Test-Path -LiteralPath $script:StateFile) {
        try { return (Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }
    }
    return [pscustomobject]@{ lastAlertUnix = 0; lastFree = $false; lastReason = '' }
}

function Save-State($state) {
    $state | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:StateFile -Encoding UTF8
}

function Show-Alert {
    param([string]$Title, [string]$Message, [string[]]$Details = @(), [string]$Status = 'info', [switch]$NoSound)
    $payload = [ordered]@{
        title            = $Title
        message          = $Message
        details          = @($Details)
        status           = $Status
        time             = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        autoCloseSeconds = $script:AutoCloseSeconds
        sound            = ($script:SoundEnabled -and -not $NoSound)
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

function Format-FreeDetails($data, [string]$PowerOnLine) {
    $inst = $data.instance
    $lines = @()
    $lines += ('实例：{0} · {1} · {2} · {3} 元/小时' -f $inst.machineAlias, $inst.region, $inst.gpuName, $inst.pricePerHour)
    $lines += ('所在机器空闲卡：{0} / {1}' -f $inst.gpuIdle, $inst.gpuTotal)
    $lines += ('当前实例状态：{0}' -f $inst.status)
    if ($PowerOnLine) { $lines += $PowerOnLine }
    $others = @($data.otherMachines)
    if ($others.Count -gt 0) {
        $lines += ''
        $lines += ('其它机器也有同型号空闲卡（要新建实例才用得上）：')
        foreach ($o in ($others | Select-Object -First 3)) {
            $lines += ('  {0} · {1} · {2} 张空闲 · {3} 元/小时' -f $o.machineAlias, $o.region, $o.gpuIdle, $o.pricePerHour)
        }
    }
    return $lines
}

# ------------------------------------------------------------------ 启动
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-Host ('找不到配置文件：{0}' -f $ConfigPath) -ForegroundColor Red
    exit 1
}

try {
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Write-Host ('配置文件不是合法 JSON：{0}' -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}

$script:PythonPath       = [string]$cfg.pythonPath
$script:AutoCloseSeconds = if ($cfg.alert.popupAutoCloseSeconds) { [int]$cfg.alert.popupAutoCloseSeconds } else { 120 }
$script:SoundEnabled     = if ($null -ne $cfg.alert.soundEnabled) { [bool]$cfg.alert.soundEnabled } else { $true }
$script:MuteMinutes      = if ($cfg.alert.muteMinutes) { [int]$cfg.alert.muteMinutes } else { 120 }
$script:RepeatMinutes    = if ($cfg.alert.repeatMinutes) { [int]$cfg.alert.repeatMinutes } else { 5 }
$script:IntervalSeconds  = if ($cfg.stock.intervalSeconds) { [int]$cfg.stock.intervalSeconds } else { 15 }
$script:AutoPowerOn      = [bool]$cfg.stock.autoPowerOn
$script:Hidden           = [bool]$cfg.hidden
$script:PythonExe        = Find-Python

if (-not $script:PythonExe) {
    Write-Host '找不到可用的 python，请先在 config.json 里把 pythonPath 指到 python.exe。' -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $script:AlertPath)) {
    Write-Host ('找不到弹窗脚本：{0}' -f $script:AlertPath) -ForegroundColor Red
    exit 1
}

if ($Test) {
    Show-Alert -Title 'AutoDL 抢卡提醒（测试）' -Status 'test' `
        -Message '真实检测到空闲卡时，就会弹这个窗口，并且可以自动帮你开机。' `
        -Details @('实例：307机 · 西北B区 · vGPU-48GB · 2.88 元/小时', '所在机器空闲卡：1 / 10', '开机：已发送开机指令（测试）')
    Start-Sleep -Seconds 2
    Write-Host '弹出一个测试提醒窗口…（120 秒后自动关闭，不用管它）'
    exit 0
}

if ($SimulateFree) {
    $fake = [pscustomobject]@{
        instance = [pscustomobject]@{
            machineAlias = '307机'; region = '西北B区'; gpuName = 'vGPU-48GB'; pricePerHour = 2.88
            gpuIdle = 1; gpuTotal = 10; status = 'shutdown'
        }
        otherMachines = @()
    }
    Show-Alert -Title 'GPU 空出来了！（模拟）' -Status 'free' `
        -Message '检测到你实例所在的机器有空闲 GPU，可以开机了。' `
        -Details (Format-FreeDetails $fake '开机：这是模拟，没有真的开机')
    Start-Sleep -Seconds 2
    Write-Host '模拟弹窗已发出（不会真的开机）。'
    exit 0
}

Write-Log ('启动抢卡监视：实例 {0}，每 {1} 秒查一次，自动开机={2}' -f $cfg.stock.instanceUuid, $script:IntervalSeconds, $script:AutoPowerOn) 'OK'

# ------------------------------------------------------------------ 主循环
$state = Read-State
$loop = 0
while ($true) {
    $loop++
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    try {
        $data = Invoke-Autodl -Command 'check'
    } catch {
        Write-Log ('查询失败：{0}' -f $_.Exception.Message) 'ERROR'
        if ($Once) { break }
        Start-Sleep -Seconds $script:IntervalSeconds
        continue
    }

    if (-not $data.ok) {
        $msg = '查询失败：{0} {1}' -f $data.error, $data.detail
        if ($state.lastReason -ne $msg) {
            Write-Log $msg 'ERROR'
            if ($data.error -in @('no_token', 'AuthorizeFailed', 'http_401', 'http_403')) {
                Show-Alert -Title 'AutoDL token 失效了' -Status 'error' `
                    -Message '脚本没法再查询库存，需要重新复制一次 token 填进 config.json 的 stock.token。' `
                    -Details @(('错误：' + $msg), ('配置文件：' + $ConfigPath))
            }
            $state.lastReason = $msg
            Save-State $state
        }
        if ($Once) { break }
        Start-Sleep -Seconds $script:IntervalSeconds
        continue
    }

    $inst = $data.instance
    $summary = '{0} {1} 空闲 {2}/{3}' -f $inst.machineAlias, $inst.gpuName, $inst.gpuIdle, $inst.gpuTotal

    $beatState = '继续等'
    if ($data.canPowerOn) { $beatState = '有卡可开机' }
    if (-not $script:Hidden) {
        Write-Host ('[{0}] 第 {1} 次检查：{2} · {3}' -f (Get-Date -Format 'HH:mm:ss'), $loop, $summary, $beatState) -ForegroundColor DarkGray
        try { $Host.UI.RawUI.WindowTitle = 'AutoDL 抢卡监视 · 上次检查 {0} · {1}' -f (Get-Date -Format 'HH:mm:ss'), $summary } catch { }
    }

    if ($data.canPowerOn) {
        $cooled = ($now - [long]$state.lastAlertUnix) -ge ($script:RepeatMinutes * 60)
        $justBecameFree = -not $state.lastFree

        if ($justBecameFree -or $cooled) {
            Write-Log ('有卡了：' + $summary) 'OK'
            $powerLine = ''
            if ($script:AutoPowerOn) {
                try {
                    $res = Invoke-Autodl -Command 'poweron'
                    if ($res.ok) {
                        $powerLine = if ($res.already) { '开机：实例本来就在运行' } else { '开机：已发送开机指令，稍等 1~2 分钟' }
                        Write-Log ('自动开机成功：' + $res.message) 'OK'
                    } else {
                        $powerLine = ('开机：失败（{0}）' -f $res.error)
                        Write-Log ('自动开机失败：{0} {1}' -f $res.error, $res.detail) 'ERROR'
                    }
                } catch {
                    $powerLine = '开机：调用失败'
                    Write-Log ('自动开机异常：{0}' -f $_.Exception.Message) 'ERROR'
                }
            } else {
                $powerLine = '开机：需要你自己点（config 里 autoPowerOn=false）'
            }
            Show-Alert -Title 'GPU 空出来了！' -Status 'free' `
                -Message ('{0} 上有空闲卡，可以开机了。' -f $inst.machineAlias) `
                -Details (Format-FreeDetails $data $powerLine)
            $state.lastAlertUnix = $now
        }
        $state.lastFree = $true
        if ($state.lastReason -ne $summary) {
            $state.lastReason = $summary
            Save-State $state
        }
    } else {
        if ($state.lastFree -or ($loop % 20 -eq 0)) {
            Write-Log ('等待中：{0} —— {1}' -f $summary, $data.reason) 'INFO' -FileOnly
        }
        $state.lastFree = $false
        $state.lastReason = $summary
        Save-State $state
    }

    if ($Once) { break }
    $sleep = [Math]::Max(1, $script:IntervalSeconds - [int]$sw.Elapsed.TotalSeconds)
    Start-Sleep -Seconds $sleep
}

if ($Once) {
    Write-Log ('单次检查结束：{0}，canPowerOn={1}，{2}' -f $summary, $data.canPowerOn, $data.reason)
}