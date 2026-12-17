# _portable-watch.ps1
# Runs hidden at logon. While the flash drive is plugged in, the games' real
# save folders are junctions into the flash drive and the PC save folders are
# parked untouched under %LOCALAPPDATA%\PortableGameSaves\<game>\stash. As soon
# as the drive is removed, this script detaches the junctions and moves every
# parked PC save folder back to its original path untouched.
#
# The installed copy lives in %LOCALAPPDATA%\PortableGameSaves and is started
# from HKCU\Software\Microsoft\Windows\CurrentVersion\Run (and the scheduled
# task PortableGameSavesWatcher).

param([int]$IntervalSeconds = 2)

$ErrorActionPreference = 'SilentlyContinue'

$store = Join-Path $env:LOCALAPPDATA 'PortableGameSaves'
$modulePath = Join-Path $store '_portable-link.ps1'
if (-not (Test-Path -LiteralPath $modulePath)) { exit 0 }

. $modulePath

$created = $false
$mutex = $null
try {
    $mutex = [System.Threading.Mutex]::new($false, 'Local\PortableGameSavesWatcher', [ref]$created)
}
catch { exit 0 }
if (-not $created) { exit 0 }

$logPath = Join-Path $store 'watcher.log'
try {
    $log = Get-Item -LiteralPath $logPath -ErrorAction SilentlyContinue
    if ($log -and $log.Length -gt 200KB) { Remove-Item -LiteralPath $logPath -Force }
}
catch { }

while ($true) {
    try { Update-LinkManifests $logPath } catch { }
    Start-Sleep -Seconds $IntervalSeconds
}
