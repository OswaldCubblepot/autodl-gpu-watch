#Requires -Version 5.1
<#
.SYNOPSIS
    把监视脚本加进开机自启。
.DESCRIPTION
    默认用「启动」文件夹快捷方式：不需要管理员权限，登录后自动在后台跑。
    -Script 指定要自启的脚本：watch-stock.ps1（抢卡，默认）或 watch.ps1（SSH 监控 GPU 占用）。
    加 -Mode Task 改为注册计划任务（需要管理员权限，可配合失败自动重启）。
.EXAMPLE
    .\install-autostart.ps1
    开机自动跑抢卡监视。
.EXAMPLE
    .\install-autostart.ps1 -Script watch.ps1
    开机自动跑 SSH 版 GPU 占用监视。
.EXAMPLE
    .\install-autostart.ps1 -Remove
    取消自启。
#>
[CmdletBinding()]
param(
    [ValidateSet('Startup', 'Task')][string]$Mode = 'Startup',
    [ValidateSet('watch.ps1', 'watch-stock.ps1')][string]$Script = 'watch-stock.ps1',
    [switch]$Remove
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$vbs  = Join-Path $root 'run-watch-hidden.vbs'
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
$taskName = 'AutoDL-GPU-Watch'
$startup = [Environment]::GetFolderPath('Startup')
$lnkPath = Join-Path $startup 'AutoDL GPU Watch.lnk'

if (-not (Test-Path -LiteralPath (Join-Path $root $Script))) {
    throw "找不到要自启的脚本: $(Join-Path $root $Script)"
}

if ($Remove) {
    if (Test-Path -LiteralPath $lnkPath) {
        Remove-Item -LiteralPath $lnkPath -Force
        Write-Host "已删除开机自启快捷方式: $lnkPath" -ForegroundColor Green
    }
    try {
        schtasks.exe /Query /TN $taskName *> $null
        schtasks.exe /Delete /TN $taskName /F *> $null
        Write-Host "已删除计划任务: $taskName" -ForegroundColor Green
    }
    catch { }
    exit 0
}

if (-not (Test-Path -LiteralPath $vbs)) { throw "找不到启动脚本: $vbs" }

if ($Mode -eq 'Startup') {
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($lnkPath)
    $lnk.TargetPath = $wscript
    $lnk.Arguments = '"' + $vbs + '" "' + $Script + '"'
    $lnk.WorkingDirectory = $root
    $lnk.WindowStyle = 7
    $lnk.Description = "AutoDL GPU 监视器（后台运行，$Script）"
    $lnk.Save()
    Write-Host "已加入开机自启（启动文件夹）: $lnkPath" -ForegroundColor Green
    Write-Host "自启脚本: $Script" -ForegroundColor Gray
    Write-Host '下次登录 Windows 时会自动在后台开始监视。' -ForegroundColor Gray
    exit 0
}

# -Mode Task
try {
    $action = New-ScheduledTaskAction -Execute $wscript -Argument ('"' + $vbs + '" "' + $Script + '"') -WorkingDirectory $root
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -StartWhenAvailable `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
        -Description "AutoDL GPU 监视器（$Script）" -Force | Out-Null
    Write-Host "已注册计划任务: $taskName（登录后自动运行 $Script）" -ForegroundColor Green
}
catch {
    Write-Host "注册计划任务失败：$($_.Exception.Message)" -ForegroundColor Red
    Write-Host '计划任务通常需要管理员权限。可以改用默认方式（不需要管理员）：' -ForegroundColor Yellow
    Write-Host '    .\install-autostart.ps1' -ForegroundColor Yellow
    exit 1
}