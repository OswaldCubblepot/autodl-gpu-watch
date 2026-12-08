#Requires -Version 5.1
<#
.SYNOPSIS
    显示一个置顶的 GPU 提醒窗口（由 watch.ps1 调用，不手动运行）。
.PARAMETER AlertFile
    watch.ps1 写出的临时 JSON 文件。
#>
param(
    [Parameter(Mandatory = $true)][string]$AlertFile,
    [switch]$NoSound,
    [int]$MaxSeconds = 0
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

try {
    $data = Get-Content -LiteralPath $AlertFile -Raw -Encoding UTF8 | ConvertFrom-Json
}
catch {
    exit 1
}
finally {
    Remove-Item -LiteralPath $AlertFile -Force -ErrorAction SilentlyContinue
}

$stateDir = [string]$data.stateDir
if (-not $stateDir -or -not (Test-Path -LiteralPath $stateDir)) {
    $stateDir = Join-Path $PSScriptRoot 'state'
    if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
}

$autoClose = if ($MaxSeconds -gt 0) { $MaxSeconds }
             elseif ($data.autoCloseSeconds) { [int]$data.autoCloseSeconds }
             else { 120 }
$muteMinutes = if ($data.muteMinutes) { [int]$data.muteMinutes } else { 120 }
$wantSound = (-not $NoSound) -and ($data.sound -ne $false)

$titleText = if ($data.title) { [string]$data.title } else { 'AutoDL GPU 提醒' }
$messageText = if ($data.message) { [string]$data.message } else { '' }
$detailsText = ''
if ($data.details) { $detailsText = (@($data.details) -join "`n") }
$timeText = if ($data.time) { '检查时间：' + [string]$data.time } else { '' }

# 状态配色：空闲=绿色，错误=红色，其它=深灰
$accent = switch ([string]$data.status) {
    'free'  { '#FF15803D' }
    'error' { '#FFB91C1C' }
    'test'  { '#FFB45309' }
    default { '#FF111827' }
}

function Escape-Xaml([string]$s) {
    if ($null -eq $s) { return '' }
    return [System.Security.SecurityElement]::Escape($s)
}

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="AutoDL GPU 提醒" Width="620" SizeToContent="Height"
        WindowStartupLocation="CenterScreen" Topmost="True" ResizeMode="NoResize"
        FontFamily="Microsoft YaHei UI" Background="#FFF6F7F9">
  <Border Padding="22" Background="White">
    <StackPanel>
      <Border Background="__ACCENT__" CornerRadius="6" Padding="14,10" Margin="0,0,0,14">
        <TextBlock Name="TxtTitle" FontSize="19" FontWeight="Bold" Foreground="White"
                   TextWrapping="Wrap" Text="__TITLE__"/>
      </Border>
      <TextBlock Name="TxtMessage" FontSize="14" Foreground="#FF374151"
                 TextWrapping="Wrap" LineHeight="22" Margin="0,0,0,12" Text="__MESSAGE__"/>
      <Border Background="#FFF3F4F6" CornerRadius="6" Padding="12" Margin="0,0,0,10">
        <TextBlock Name="TxtDetails" FontFamily="Consolas,Microsoft YaHei UI" FontSize="13"
                   Foreground="#FF1F2937" TextWrapping="Wrap" LineHeight="20" Text="__DETAILS__"/>
      </Border>
      <TextBlock Name="TxtTime" FontSize="12" Foreground="#FF6B7280" Text="__TIME__"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
        <Button Name="BtnOpen" Content="打开 AutoDL 控制台" Padding="14,7" Margin="0,0,8,0"
                Background="#FF2563EB" Foreground="White" BorderThickness="0" Cursor="Hand"/>
        <Button Name="BtnMute" Content="静音 __MUTE__ 分钟" Padding="14,7" Margin="0,0,8,0" Cursor="Hand"/>
        <Button Name="BtnOk" Content="知道了" Padding="14,7" IsDefault="True" IsCancel="True" Cursor="Hand"/>
      </StackPanel>
      <TextBlock Name="TxtCountdown" FontSize="11" Foreground="#FF9CA3AF"
                 HorizontalAlignment="Right" Margin="0,10,0,0" Text=""/>
    </StackPanel>
  </Border>
</Window>
'@

$xaml = $xaml.Replace('__ACCENT__', $accent)
$xaml = $xaml.Replace('__TITLE__', (Escape-Xaml $titleText))
$xaml = $xaml.Replace('__MESSAGE__', (Escape-Xaml $messageText))
$xaml = $xaml.Replace('__DETAILS__', (Escape-Xaml $detailsText))
$xaml = $xaml.Replace('__TIME__', (Escape-Xaml $timeText))
$xaml = $xaml.Replace('__MUTE__', [string]$muteMinutes)

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$window = [Windows.Markup.XamlReader]::Load($reader)

# 提示音：循环播几秒，窗口关掉就停
$script:player = $null
if ($wantSound) {
    $wav = $null
    foreach ($cand in @('Windows Notify System Generic.wav', 'Windows Ding.wav', 'Windows Notify Calendar.wav')) {
        $p = Join-Path $env:WINDIR ('Media\' + $cand)
        if (Test-Path -LiteralPath $p) { $wav = $p; break }
    }
    try {
        if ($wav) {
            $script:player = New-Object System.Media.SoundPlayer $wav
            $script:player.PlayLooping()
        }
        else {
            [System.Media.SystemSounds]::Exclamation.Play()
        }
    }
    catch { }
}

$window.FindName('BtnOpen').Add_Click({
    try { Start-Process 'https://www.autodl.com/console/instance/list' } catch { }
    $window.Close()
})

$window.FindName('BtnMute').Add_Click({
    try {
        $until = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + ([long]$muteMinutes * 60)
        @{ untilUnix = $until; mutedAt = (Get-Date -Format 's') } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stateDir 'mute.json') -Encoding UTF8
    }
    catch { }
    $window.Close()
})

$window.FindName('BtnOk').Add_Click({ $window.Close() })

$window.Add_Closed({
    if ($script:player) { try { $script:player.Stop() } catch { } }
})

$script:remain = $autoClose
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(1)
$timer.Add_Tick({
    $script:remain--
    $window.FindName('TxtCountdown').Text = ('本窗口 {0} 秒后自动关闭（只要还空闲，{1} 分钟后会再提醒）' -f $script:remain, 5)
    if ($script:remain -le 0) { $window.Close() }
})
if ($autoClose -gt 0) {
    $window.FindName('TxtCountdown').Text = ('本窗口 {0} 秒后自动关闭' -f $autoClose)
    $timer.Start()
}

$window.Activate() | Out-Null
$window.ShowDialog() | Out-Null