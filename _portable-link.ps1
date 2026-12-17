# _portable-link.ps1
# Keeps a game's real save folder linked to the flash drive while a game runs.
#
# Move-aside / move-back model:
#   Before launch, the save folder the game really uses (for example
#   C:\Users\<you>\AppData\LocalLow\Team Cherry\Hollow Knight) is moved
#   untouched to
#     %LOCALAPPDATA%\PortableGameSaves\<game>\stash\...
#   and the real path is turned into a directory junction that points at the
#   game's SaveData folder on the flash drive. The game then reads and writes
#   its saves straight on the flash drive. Nothing is copied or merged and no
#   conflict prompt is shown.
#
#   After the game exits (or when the flash drive disappears and the watcher
#   notices), the junction is removed and the parked PC save folder is moved
#   back to its original path untouched. The flash drive keeps the progress
#   from the session. If the PC had no save folder before, no PC folder is
#   left behind.
#
# This file only defines functions. It is dot-sourced by _portable-sync.ps1
# and by the installed copy of _portable-watch.ps1.

function Get-LinkStoreRoot {
    return (Join-Path $env:LOCALAPPDATA 'PortableGameSaves')
}

function Get-LinkManifestRoot {
    return (Join-Path (Get-LinkStoreRoot) 'manifests')
}

# Creates the local store on whatever PC the drive is plugged into.
function Initialize-LinkStore {
    $store = Get-LinkStoreRoot
    foreach ($dir in @($store, (Join-Path $store 'manifests'), (Join-Path $store '_backup'))) {
        if (-not (Test-Path -LiteralPath $dir)) {
            [void](New-Item -ItemType Directory -Path $dir -Force)
        }
    }
    $readme = Join-Path $store 'README.txt'
    if (-not (Test-Path -LiteralPath $readme)) {
        Set-Content -LiteralPath $readme -Encoding ASCII -Value @(
            'PortableGameSaves - created automatically by the flash drive games.',
            '',
            'stash\      the PC copy of a save folder while the flash drive is in use.',
            'manifests\  which save folder is linked to the drive right now.',
            '_backup\    one-off backups taken when a save folder was first linked.',
            'watcher.log what the background watcher has done.',
            '',
            'Do not delete this folder.'
        )
    }
    return $store
}

function ConvertTo-LinkSafeName([string]$Name) {
    $safe = $Name -replace '[\\/:*?"<>|]', '_'
    $safe = $safe.Trim().TrimEnd('.')
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'Game' }
    return $safe
}

# Returns $null when the path is not a link, an empty string when it is a link
# whose target cannot be read, or the target path. Works for dangling
# junctions whose target has already disappeared.
function Get-LinkReparseTarget([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $item = $null
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    }
    catch {
        $item = $null
    }
    if ($null -eq $item) {
        try {
            $attr = [System.IO.File]::GetAttributes($Path)
            if (-not ($attr -band [System.IO.FileAttributes]::ReparsePoint)) { return $null }
        }
        catch {
            return $null
        }
        return ''
    }
    if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $null }
    try {
        $target = @($item.Target) | Select-Object -First 1
        if ($target) { return [string]$target }
    }
    catch { }
    return ''
}

function Test-LinkJunction([string]$Path) {
    return ($null -ne (Get-LinkReparseTarget $Path))
}

# rmdir removes the junction only. It never deletes the target's contents.
function Remove-LinkJunction([string]$Path) {
    if (-not (Test-LinkJunction $Path)) { return $false }
    & cmd /c rmdir "$Path" 2>&1 | Out-Null
    if (Test-LinkJunction $Path) {
        try { [System.IO.Directory]::Delete($Path, $false) } catch { }
    }
    return -not (Test-LinkJunction $Path)
}

# Follows junctions until a real folder is reached.
function Get-LinkRealPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $p = [System.IO.Path]::GetFullPath($Path)
    for ($i = 0; $i -lt 20; $i++) {
        $target = Get-LinkReparseTarget $p
        if ($null -eq $target -or $target -eq '') { break }
        $p = [System.IO.Path]::GetFullPath($target)
    }
    return $p.TrimEnd('\')
}

function Trim-EndSeparator([string]$Path) {
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    return $Path.TrimEnd('\', '/')
}

function Get-LinkUniquePath([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $Path }
    for ($i = 2; $i -lt 1000; $i++) {
        $candidate = '{0}-{1}' -f $Path, $i
        if (-not (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    return ('{0}-{1}' -f $Path, ([guid]::NewGuid().ToString('N').Substring(0, 8)))
}

# Moves a folder to a new path on the same drive. An older parked copy is kept
# as "<stash>.previous" so nothing is thrown away.
function Move-LinkFolder([string]$Source, [string]$Destination) {
    if (-not (Test-Path -LiteralPath $Source -ErrorAction SilentlyContinue)) { return }
    $parent = Split-Path -Parent $Destination
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }
    if (Test-Path -LiteralPath $Destination) {
        $previous = $Destination + '.previous'
        if (Test-Path -LiteralPath $previous) {
            Remove-Item -LiteralPath $previous -Recurse -Force
        }
        Move-Item -LiteralPath $Destination -Destination $previous
    }
    Move-Item -LiteralPath $Source -Destination $Destination -Force
}

function New-LinkJunction([string]$LinkPath, [string]$TargetPath) {
    $parent = Split-Path -Parent $LinkPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }
    if (-not (Test-Path -LiteralPath $TargetPath -PathType Container)) {
        throw "The flash drive save folder is missing: $TargetPath"
    }
    if (Test-Path -LiteralPath $LinkPath) {
        throw "A folder already exists where the junction should go: $LinkPath"
    }
    [void](New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath -ErrorAction Stop)
}

function Get-LinkStashPath([string]$GameName, [object]$Entry) {
    $root = Join-Path (Join-Path (Get-LinkStoreRoot) (ConvertTo-LinkSafeName $GameName)) 'stash'
    return (Join-Path (Join-Path $root $Entry.KindFolder) $Entry.RelativePath)
}

function Get-LinkManifestPath([string]$GameName) {
    return (Join-Path (Get-LinkManifestRoot) ((ConvertTo-LinkSafeName $GameName) + '.txt'))
}

function Write-LinkManifestFile([string]$Path, [object[]]$Records) {
    if (-not $Records -or $Records.Count -eq 0) {
        if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
        return
    }
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }
    $lines = @('# PortableGameSaves link manifest. Do not edit while a game is running.')
    foreach ($r in $Records) {
        $lines += ('{0}|{1}|{2}|{3}|{4}' -f $r.Game, $r.Label, $r.Real, $r.Flash, $r.Stash)
    }
    $temp = $Path + '.tmp'
    Set-Content -LiteralPath $temp -Value $lines -Encoding ASCII
    Move-Item -LiteralPath $temp -Destination $Path -Force
}

function Write-LinkManifest([string]$GameName, [object[]]$Records) {
    if (-not $Records -or $Records.Count -eq 0) { return }
    Write-LinkManifestFile (Get-LinkManifestPath $GameName) $Records
}

function Read-LinkManifest([string]$Path) {
    $records = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $Path)) { return ,$records }
    foreach ($line in (Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) { continue }
        $parts = $line -split '\|', 5
        if ($parts.Count -lt 5) { continue }
        $records.Add([pscustomobject]@{
            Game  = $parts[0]
            Label = $parts[1]
            Real  = $parts[2]
            Flash = $parts[3]
            Stash = $parts[4]
        })
    }
    return ,$records
}

function Test-LinkFlashPresent([string]$FlashPath) {
    if ([string]::IsNullOrWhiteSpace($FlashPath)) { return $false }
    $root = [System.IO.Path]::GetPathRoot($FlashPath)
    if ([string]::IsNullOrWhiteSpace($root)) { return $false }
    if (-not (Test-Path -LiteralPath $root)) { return $false }
    return (Test-Path -LiteralPath $FlashPath)
}

function Write-LinkLog([string]$LogPath, [string]$Message) {
    if ([string]::IsNullOrWhiteSpace($LogPath)) { return }
    try {
        Add-Content -LiteralPath $LogPath -Value ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
    }
    catch { }
}

function Write-LinkInfo([string]$Text) {
    Write-Host "  $Text" -ForegroundColor Green
}

function Write-LinkWarn([string]$Text) {
    Write-Host "  $Text" -ForegroundColor Yellow
}

function New-LinkRecord([string]$GameName, [object]$Entry, [string]$Real, [string]$Flash, [string]$Stash) {
    return [pscustomobject]@{
        Game  = $GameName
        Label = $Entry.Label
        Real  = $Real
        Flash = $Flash
        Stash = $Stash
    }
}

# Turns the real save folder into a junction into the flash drive and parks the
# existing PC save folder untouched in the local stash. If the real folder is
# already a junction to the flash folder it is left as it is. Nothing is copied
# or merged. Returns the manifest records that were created.
#
# If any entry fails, everything this call changed is rolled back (junctions
# removed, parked PC folders moved back) and the error is re-thrown, so the
# caller can refuse to launch the game in a half-linked state.
function Enable-FlashLink([string]$GameName, [object[]]$Entries) {
    [void](Initialize-LinkStore)
    $records = New-Object System.Collections.Generic.List[object]
    $preexisting = New-Object System.Collections.Generic.List[object]
    $actions = New-Object System.Collections.Generic.List[object]
    $manifestPath = Get-LinkManifestPath $GameName

    try {
        foreach ($entry in $Entries) {
            if (-not $entry -or [string]::IsNullOrWhiteSpace($entry.LocalPath)) { continue }
            $real = Trim-EndSeparator $entry.LocalPath
            $flash = Trim-EndSeparator $entry.PortablePath
            $stash = Get-LinkStashPath $GameName $entry

            $target = Get-LinkReparseTarget $real
            if ($null -ne $target -and $target -ne '' -and
                ((Get-LinkRealPath $target) -ieq (Get-LinkRealPath $flash))) {
                $record = New-LinkRecord $GameName $entry $real $flash $stash
                $records.Add($record)
                $preexisting.Add($record)
                continue
            }

            $action = [pscustomobject]@{
                Real              = $real
                Flash             = $flash
                Stash             = $stash
                OldJunctionTarget = $null
                HadStash          = $false
                Parked            = $false
            }
            # Register before changing anything so a failure part way through
            # this entry is rolled back too.
            $actions.Add($action)

            if ($null -ne $target) {
                $action.OldJunctionTarget = $target
                if (-not (Remove-LinkJunction $real)) {
                    throw "Could not detach the existing junction at $real."
                }
            }
            elseif (Test-Path -LiteralPath $real) {
                if (-not (Test-Path -LiteralPath $real -PathType Container)) {
                    throw "A file is in the way of the save folder: $real"
                }
            }

            if (-not (Test-Path -LiteralPath $flash -PathType Container)) {
                [void](New-Item -ItemType Directory -Path $flash -Force -ErrorAction Stop)
            }

            if (Test-Path -LiteralPath $real) {
                $action.HadStash = (Test-Path -LiteralPath $stash)
                Move-LinkFolder $real $stash
                if (-not (Test-Path -LiteralPath $stash -PathType Container)) {
                    throw "Could not move the PC save folder aside: $real"
                }
                $action.Parked = $true
            }

            New-LinkJunction $real $flash

            $record = New-LinkRecord $GameName $entry $real $flash $stash
            $records.Add($record)
            Write-LinkInfo ("{0}: PC save moved aside; using the flash drive save folder." -f $entry.Label)
        }

        Write-LinkManifest $GameName $records.ToArray()
        return ,@($records.ToArray())
    }
    catch {
        $failure = $_
        for ($i = $actions.Count - 1; $i -ge 0; $i--) {
            $a = $actions[$i]
            try {
                if (Test-LinkJunction $a.Real) {
                    [void](Remove-LinkJunction $a.Real)
                }
                if ($a.Parked -and (Test-Path -LiteralPath $a.Stash) -and
                    -not (Test-Path -LiteralPath $a.Real)) {
                    $parent = Split-Path -Parent $a.Real
                    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                        [void](New-Item -ItemType Directory -Path $parent -Force)
                    }
                    Move-Item -LiteralPath $a.Stash -Destination $a.Real -Force
                }
                $previous = $a.Stash + '.previous'
                if ($a.HadStash -and (Test-Path -LiteralPath $previous) -and
                    -not (Test-Path -LiteralPath $a.Stash)) {
                    Move-Item -LiteralPath $previous -Destination $a.Stash -Force
                }
                if ($a.OldJunctionTarget) {
                    if (-not (Test-Path -LiteralPath $a.Real)) {
                        try {
                            [void](New-Item -ItemType Junction -Path $a.Real -Target $a.OldJunctionTarget -ErrorAction Stop)
                        }
                        catch { }
                    }
                }
            }
            catch { }
        }

        # Keep the manifest in step with what is actually linked now.
        try {
            Write-LinkManifestFile $manifestPath $preexisting.ToArray()
        }
        catch { }

        throw $failure
    }
}

# Puts one parked PC save back and removes the junction. Works even when the
# stash does not exist (the junction is still detached) and even when the
# flash drive is already gone. If a real folder already exists at the restore
# path, both copies are kept: the existing folder stays and the parked copy is
# moved to a timestamped sibling.
function Restore-LinkRecord([object]$Record) {
    if (-not $Record) { return $true }
    $real = Trim-EndSeparator $Record.Real
    $stash = $Record.Stash

    if (Test-LinkJunction $real) {
        [void](Remove-LinkJunction $real)
        if (Test-LinkJunction $real) {
            throw "Could not detach the junction at $real."
        }
    }

    $stashExists = $false
    if (-not [string]::IsNullOrWhiteSpace($stash)) {
        $stashExists = (Test-Path -LiteralPath $stash -PathType Container -ErrorAction SilentlyContinue)
    }
    if (-not $stashExists) {
        return $true
    }

    $parent = Split-Path -Parent $real
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }

    if (Test-Path -LiteralPath $real) {
        # Something already recreated the folder: never destroy either copy.
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $keep = Get-LinkUniquePath ($stash + '.saved-' + $stamp)
        $keepParent = Split-Path -Parent $keep
        if ($keepParent -and -not (Test-Path -LiteralPath $keepParent)) {
            [void](New-Item -ItemType Directory -Path $keepParent -Force)
        }
        Move-Item -LiteralPath $stash -Destination $keep -Force
        Write-LinkWarn ("The PC save folder already existed at {0}; the parked copy was kept at {1}." -f $real, $keep)
        return $true
    }

    Move-LinkFolder $stash $real
    if (-not (Test-Path -LiteralPath $real -PathType Container -ErrorAction SilentlyContinue)) {
        throw "Could not move the parked save folder back to $real."
    }
    return $true
}

function Restore-LinkGame([string]$GameName) {
    $path = Get-LinkManifestPath $GameName
    $records = Read-LinkManifest $path
    $restored = 0
    $pending = New-Object System.Collections.Generic.List[object]
    foreach ($record in $records) {
        try {
            if (Restore-LinkRecord $record) { $restored++ }
        }
        catch {
            $pending.Add($record)
        }
    }
    if ($pending.Count -eq 0) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    else {
        Write-LinkManifestFile $path $pending.ToArray()
    }
    return $restored
}

function Get-LinkRecords([string]$GameName, [object[]]$Entries) {
    $records = Read-LinkManifest (Get-LinkManifestPath $GameName)
    if ($records.Count -gt 0) { return ,$records }

    $built = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $Entries) {
        if (-not $entry -or [string]::IsNullOrWhiteSpace($entry.LocalPath)) { continue }
        $built.Add((New-LinkRecord $GameName $entry (Trim-EndSeparator $entry.LocalPath) `
            (Trim-EndSeparator $entry.PortablePath) (Get-LinkStashPath $GameName $entry)))
    }
    return ,$built
}

# Called after a game closes: removes the junction and moves the parked PC save
# folder back untouched. The flash drive SaveData folder keeps the new progress
# from the session; nothing is copied back to the PC. Works even if the flash
# drive is already gone. Returns $true when every record was restored.
function Disable-FlashLink([string]$GameName, [object[]]$Entries) {
    $manifestPath = Get-LinkManifestPath $GameName
    $records = Get-LinkRecords $GameName $Entries
    if ($records.Count -eq 0) {
        if (Test-Path -LiteralPath $manifestPath) { Remove-Item -LiteralPath $manifestPath -Force }
        return $true
    }

    $pending = New-Object System.Collections.Generic.List[object]
    $done = 0

    foreach ($record in $records) {
        try {
            if (Restore-LinkRecord $record) {
                $done++
                Write-LinkInfo ("{0}: PC save folder moved back untouched." -f $record.Label)
            }
            else {
                $pending.Add($record)
            }
        }
        catch {
            Write-LinkWarn ("{0}: could not move the PC save folder back yet: {1}" -f $record.Label, $_.Exception.Message)
            $pending.Add($record)
        }
    }

    if ($pending.Count -eq 0) {
        if (Test-Path -LiteralPath $manifestPath) { Remove-Item -LiteralPath $manifestPath -Force }
    }
    else {
        Write-LinkManifestFile $manifestPath $pending.ToArray()
    }
    return ($pending.Count -eq 0)
}

# Called by the watcher: restore every entry whose flash drive folder is gone.
function Update-LinkManifests([string]$LogPath) {
    $root = Get-LinkManifestRoot
    if (-not (Test-Path -LiteralPath $root)) { return }

    $files = @(Get-ChildItem -LiteralPath $root -Filter '*.txt' -File -Force -ErrorAction SilentlyContinue)
    foreach ($file in $files) {
        $records = Read-LinkManifest $file.FullName
        if ($records.Count -eq 0) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
            continue
        }

        $pending = New-Object System.Collections.Generic.List[object]
        foreach ($record in $records) {
            if (Test-LinkFlashPresent $record.Flash) {
                $pending.Add($record)
                continue
            }
            try {
                if (Restore-LinkRecord $record) {
                    Write-LinkLog $LogPath ("{0}: flash drive removed - moved the PC save back to {1}" -f $record.Game, $record.Real)
                }
            }
            catch {
                Write-LinkLog $LogPath ("{0}: could not move the PC save back: {1}" -f $record.Game, $_.Exception.Message)
                $pending.Add($record)
            }
        }

        if ($pending.Count -eq 0) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
        }
        else {
            Write-LinkManifestFile $file.FullName $pending.ToArray()
        }
    }
}

# Copies the scripts to %LOCALAPPDATA% and makes the watcher start with Windows.
function Install-PortableWatcher([string]$ModulePath, [string]$WatcherPath) {
    $store = Initialize-LinkStore

    $pairs = @(
        [pscustomobject]@{ Source = $ModulePath;  Name = '_portable-link.ps1' },
        [pscustomobject]@{ Source = $WatcherPath; Name = '_portable-watch.ps1' }
    )
    foreach ($pair in $pairs) {
        if (-not (Test-Path -LiteralPath $pair.Source)) { continue }
        $destination = Join-Path $store $pair.Name
        $copy = $true
        if (Test-Path -LiteralPath $destination) {
            $sourceHash = (Get-FileHash -LiteralPath $pair.Source -Algorithm SHA256).Hash
            $destHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash
            $copy = ($sourceHash -ne $destHash)
        }
        if ($copy) {
            Copy-Item -LiteralPath $pair.Source -Destination $destination -Force
        }
    }

    $watch = Join-Path $store '_portable-watch.ps1'
    $command = 'powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $watch
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (-not (Test-Path $key)) { [void](New-Item -Path $key -Force) }
    $current = (Get-ItemProperty -Path $key -Name 'PortableGameSaves' -ErrorAction SilentlyContinue).PortableGameSaves
    if ($current -ne $command) {
        Set-ItemProperty -Path $key -Name 'PortableGameSaves' -Value $command
    }

    # A scheduled task survives logon/reboot and restarts itself if it stops.
    $taskName = 'PortableGameSavesWatcher'
    $taskStarted = $false
    try {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $watch)
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
            -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
            -Description 'Moves the parked PC game saves back when the flash drive is removed.' -Force | Out-Null
        Start-ScheduledTask -TaskName $taskName
        $taskStarted = $true
    }
    catch {
        Write-LinkWarn ("Could not register the save watcher task: {0}" -f $_.Exception.Message)
    }

    # Give the task a moment to come up, then use a normal process as fallback.
    if ($taskStarted -and -not (Test-PortableWatcherRunning)) {
        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Milliseconds 500
            if (Test-PortableWatcherRunning) { break }
        }
    }
    if (-not (Test-PortableWatcherRunning)) {
        Start-PortableWatcher $watch
    }
}

function Start-PortableWatcher([string]$WatcherPath) {
    $created = $false
    $mutex = $null
    try {
        $mutex = [System.Threading.Mutex]::new($false, 'Local\PortableGameSavesWatcher', [ref]$created)
        if ($created) {
            $arguments = '-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $WatcherPath
            Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden
        }
    }
    catch { }
    finally {
        if ($mutex) { $mutex.Dispose() }
    }
}

function Test-PortableWatcherRunning {
    $created = $false
    $mutex = $null
    try {
        $mutex = [System.Threading.Mutex]::new($false, 'Local\PortableGameSavesWatcher', [ref]$created)
        return (-not $created)
    }
    catch { return $false }
    finally {
        if ($mutex) { $mutex.Dispose() }
    }
}
