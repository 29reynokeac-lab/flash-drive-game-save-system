# _portable-sync.ps1
# Shared portable game save launcher. It lives in a _portable folder next to
# one or more game folders and adapts to whichever game is chosen there.
#
# Called by the launchers in this folder:
#   _portable-sync.bat [game dir] [game name] [game.exe] [save kind] [save path]
# With no arguments it lists the sibling game folders and asks which game to
# use, then detects that game's name and executable automatically. Optional
# per-game overrides can live in <game folder>\_portable-settings.txt:
#   GameName=...
#   GameExe=...
#   SaveKind=LOCALLOW
#   SavePath=Publisher\Game
#
# Save model (move-aside / move-back):
#   Before launch the PC save folder is moved untouched to
#     %LOCALAPPDATA%\PortableGameSaves\<game>\stash\...
#   and the real PC path is turned into a junction to the game's SaveData
#   folder on the flash drive. The game reads and writes the flash save
#   directly; nothing is copied, merged or overwritten and no conflict prompt
#   is shown. After the game exits the junction is removed and the parked PC
#   save is moved back untouched. The flash SaveData folder keeps the new
#   progress from the session. If the flash drive is removed while a game is
#   running, _portable-watch.ps1 moves the parked PC save back.
#
# Modes (set by the launchers):
#   PORTABLE_ADDMODE=1     add another save folder to _saves.txt
#   PORTABLE_MANAGEMODE=1  manage profiles, backups and save folders
#   PORTABLE_PROFILEMODE=1 load, make and delete save profiles only
#   (none of these)        link saves to the flash drive and launch the game

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$GameDir = '',
    [Parameter(Position = 1)][string]$GameName = '',
    [Parameter(Position = 2)][string]$GameExe = '',
    [Parameter(Position = 3)][string]$SaveKind = '',
    [Parameter(Position = 4)][string]$SavePath = ''
)

$script:ToolkitDir = $PSScriptRoot
$script:LibraryRoot = if (-not [string]::IsNullOrWhiteSpace($env:PORTABLE_LIBRARY_ROOT)) {
    $env:PORTABLE_LIBRARY_ROOT
}
else {
    Split-Path -Parent $script:ToolkitDir
}
$ErrorActionPreference = 'Stop'
$script:IsInteractive = -not [Console]::IsInputRedirected
$script:Mode = if ($env:PORTABLE_PROFILEMODE -eq '1') { 'Profiles' }
               elseif ($env:PORTABLE_ADDMODE -eq '1') { 'Add' }
               elseif ($env:PORTABLE_MANAGEMODE -eq '1') { 'Manage' }
               else { 'Play' }

try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# Save folders can be linked straight to the flash drive; see _portable-link.ps1.
$script:LinkModule = Join-Path $PSScriptRoot '_portable-link.ps1'
if (Test-Path -LiteralPath $script:LinkModule) { . $script:LinkModule }

# ---------------------------------------------------------------------------
# Small output helpers
# ---------------------------------------------------------------------------

function Write-Header([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host ("  $Text") -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan
}

function Write-Info([string]$Text) {
    Write-Host "  $Text"
}

function Write-Ok([string]$Text) {
    Write-Host "  $Text" -ForegroundColor Green
}

function Write-Warn([string]$Text) {
    Write-Host "  $Text" -ForegroundColor Yellow
}

function Write-Err([string]$Text) {
    Write-Host "  $Text" -ForegroundColor Red
}

function Write-Muted([string]$Text) {
    Write-Host "  $Text" -ForegroundColor Gray
}

function Clear-ScreenIfInteractive {
    if ($script:IsInteractive) {
        try { Clear-Host } catch { }
    }
}

function Pause-IfInteractive {
    if ($script:IsInteractive) {
        Write-Host ''
        [void](Read-Host 'Press Enter to continue')
    }
}

function Read-YesNo([string]$Prompt) {
    while ($true) {
        $answer = Read-Host $Prompt
        if ([string]::IsNullOrWhiteSpace($answer)) { return $false }
        switch ($answer.Trim().ToLowerInvariant()) {
            'y' { return $true }
            'yes' { return $true }
            'n' { return $false }
            'no' { return $false }
            default { Write-Warn "Please answer y or n." }
        }
    }
}

function Format-Size([long]$Bytes) {
    if ($Bytes -lt 1024) { return ('{0} B' -f $Bytes) }
    if ($Bytes -lt 1048576) {
        return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:0.0} KB', ($Bytes / 1024.0)))
    }
    if ($Bytes -lt 1073741824) {
        return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:0.0} MB', ($Bytes / 1048576.0)))
    }
    return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:0.00} GB', ($Bytes / 1073741824.0)))
}

# ---------------------------------------------------------------------------
# Path helpers
# ---------------------------------------------------------------------------

function Get-NormalizedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $p = [Environment]::ExpandEnvironmentVariables($Path.Trim().Trim('"'))
    if ($p.StartsWith('~')) {
        $p = $env:USERPROFILE + $p.Substring(1)
    }
    return [System.IO.Path]::GetFullPath($p)
}

function Trim-EndSeparator([string]$Path) {
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    return $Path.TrimEnd('\', '/')
}

# Store custom save folders in a form that follows the user to another PC when
# possible, for example %USERPROFILE%\My Games\SomeGame instead of
# C:\Users\Name\My Games\SomeGame. Paths outside these roots stay absolute.
function ConvertTo-PortablePathToken([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $full = Trim-EndSeparator (Get-NormalizedPath $Path)
    $roots = @(
        [pscustomobject]@{ Token = '%LOCALAPPDATA%'; Path = $env:LOCALAPPDATA },
        [pscustomobject]@{ Token = '%APPDATA%';      Path = $env:APPDATA },
        [pscustomobject]@{ Token = '%USERPROFILE%';  Path = $env:USERPROFILE },
        [pscustomobject]@{ Token = '%PUBLIC%';       Path = $env:PUBLIC },
        [pscustomobject]@{ Token = '%ProgramData%';  Path = $env:ProgramData }
    )
    $roots = @($roots |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_.Path) } |
        Sort-Object { $_.Path.Length } -Descending)

    foreach ($root in $roots) {
        $rootFull = Trim-EndSeparator (Get-NormalizedPath $root.Path)
        if ($full.Equals($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $root.Token
        }
        if ($full.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $root.Token + $full.Substring($rootFull.Length)
        }
    }
    return $full
}

function Get-SaveRoot([string]$Kind) {
    switch ($Kind.ToUpperInvariant()) {
        'LOCALLOW'   { return (Join-Path $env:USERPROFILE 'AppData\LocalLow') }
        'LOCAL'      { return $env:LOCALAPPDATA }
        'ROAMING'    { return $env:APPDATA }
        'APPDATA'    { return $env:APPDATA }
        'DOCUMENTS'  { return [Environment]::GetFolderPath('MyDocuments') }
        'SAVEDGAMES' { return (Join-Path $env:USERPROFILE 'Saved Games') }
        default      { return $null }
    }
}

function Get-KindFolder([string]$Kind) {
    switch ($Kind.ToUpperInvariant()) {
        'LOCALLOW'   { return 'LocalLow' }
        'LOCAL'      { return 'Local' }
        'ROAMING'    { return 'Roaming' }
        'APPDATA'    { return 'Roaming' }
        'DOCUMENTS'  { return 'Documents' }
        'SAVEDGAMES' { return 'SavedGames' }
        'CUSTOM'     { return 'Custom' }
        default      { return $Kind }
    }
}

function Convert-ToSafeName([string]$Name) {
    $safe = $Name -replace '[\\/:*?"<>|]', '_'
    $safe = $safe.Trim().TrimEnd('.')
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'Save' }
    return $safe
}

# If the launcher only gives a publisher name, use the usual
# LocalLow\<publisher>\<game> layout. A path that already contains a
# directory separator is treated as complete.
function Expand-SavePath([string]$Path) {
    $p = $Path.Trim().Trim('"') -replace '/', '\'
    while ($p.StartsWith('.\')) { $p = $p.Substring(2) }
    $p = $p.TrimStart('\')
    if ($p -notmatch '\\' -and $p -ne $GameName) {
        $p = Join-Path $p $GameName
    }
    return $p
}

function New-SaveEntry([string]$Kind, [string]$ConfigPath, [string]$Label) {
    if ([string]::IsNullOrWhiteSpace($Label)) { $Label = 'Main save' }
    $Kind = $Kind.Trim().ToUpperInvariant()
    $ConfigPath = $ConfigPath.Trim().Trim('"')

    if ($Kind -eq 'CUSTOM') {
        $local = Get-NormalizedPath $ConfigPath
        $relative = Convert-ToSafeName (Split-Path -Leaf $local)
        $portable = Join-Path (Join-Path $DataDir 'Custom') $relative
        if ($ConfigPath -notmatch '%[^%]+%' -and -not $ConfigPath.StartsWith('~')) {
            $ConfigPath = ConvertTo-PortablePathToken $local
        }
    }
    else {
        if (-not (Get-SaveRoot $Kind)) {
            throw "Unknown save location type '$Kind' in $SavesFile."
        }

        # A rooted path is accepted as a convenience, but it is stored as a
        # normal relative path if it is below the expected root.
        if ([System.IO.Path]::IsPathRooted($ConfigPath)) {
            $absolute = Get-NormalizedPath $ConfigPath
            $root = Get-NormalizedPath (Get-SaveRoot $Kind)
            if ($absolute.ToLowerInvariant() -eq $root.ToLowerInvariant()) {
                throw "The save folder cannot be the root folder itself."
            }
            if (-not $absolute.ToLowerInvariant().StartsWith($root.ToLowerInvariant() + '\')) {
                throw "The selected folder is not inside $root."
            }
            $relative = $absolute.Substring($root.Length).TrimStart('\')
        }
        else {
            $relative = Expand-SavePath $ConfigPath
        }

        $local = Join-Path (Get-SaveRoot $Kind) $relative
        $portable = Join-Path (Join-Path $DataDir (Get-KindFolder $Kind)) $relative
    }

    return [pscustomobject]@{
        Kind         = $Kind
        KindFolder   = (Get-KindFolder $Kind)
        ConfigPath   = if ($Kind -eq 'CUSTOM') { $ConfigPath } else { $relative }
        RelativePath = $relative
        Label        = $Label
        LocalPath    = Trim-EndSeparator $local
        PortablePath = Trim-EndSeparator $portable
    }
}

# ---------------------------------------------------------------------------
# _saves.txt handling
# ---------------------------------------------------------------------------

function Write-EntryFile([string]$Path, [object[]]$Entries) {
    $lines = @()
    foreach ($e in $Entries) {
        $lines += ('{0}|{1}|{2}' -f $e.Kind, $e.ConfigPath, $e.Label)
    }
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }
    Set-Content -LiteralPath $Path -Value $lines -Encoding ASCII
}

function Write-SavesFile([object[]]$Entries) {
    Write-EntryFile -Path $SavesFile -Entries $Entries
}

function Read-EntryLines([string]$Path) {
    $result = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $Path)) { return ,$result }

    foreach ($line in (Get-Content -LiteralPath $Path -ErrorAction Stop)) {
        $line = $line.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $parts = $line -split '\|', 3
        if ($parts.Count -lt 2) { continue }
        $kind = $parts[0].Trim()
        $configPath = $parts[1].Trim()
        $label = if ($parts.Count -ge 3) { $parts[2].Trim() } else { 'Main save' }
        try {
            $result.Add((New-SaveEntry $kind $configPath $label))
        }
        catch {
            Write-Warn ("Ignoring bad save entry in {0}: {1}" -f (Split-Path -Leaf $Path), $_.Exception.Message)
        }
    }
    return ,$result
}

# Older files stored custom save folders as absolute paths. If one is below a
# known user root, rewrite it using an environment token so it follows the
# user profile to another PC. Entries that already use %VAR% or ~ are left alone.
function Test-EntryFileNeedsMigration([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    foreach ($line in (Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
        $line = $line.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $parts = $line -split '\|', 3
        if ($parts.Count -lt 2) { continue }
        if ($parts[0].Trim().ToUpperInvariant() -ne 'CUSTOM') { continue }
        $configPath = $parts[1].Trim()
        if ($configPath -match '%[^%]+%' -or $configPath.StartsWith('~')) { continue }
        try {
            if ((ConvertTo-PortablePathToken $configPath) -ne $configPath) { return $true }
        }
        catch { }
    }
    return $false
}

function Read-SaveEntries {
    $needsMigration = Test-EntryFileNeedsMigration $SavesFile
    $entries = Read-EntryLines $SavesFile

    if ($entries.Count -eq 0) {
        $entries.Add((New-SaveEntry $SaveKind $SavePath 'Main save'))
        Write-SavesFile $entries
        $needsMigration = $false
    }

    $unique = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($e in $entries) {
        $key = $e.LocalPath.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $unique.Add($e)
        }
    }
    if ($needsMigration) { Write-SavesFile $unique }
    return ,$unique
}

# ---------------------------------------------------------------------------
# Folder inspection / copying
# ---------------------------------------------------------------------------

function Test-ExcludedSaveFile([System.IO.FileInfo]$File) {
    if ($File.Name -ieq 'desktop.ini') { return $true }
    if ($File.Name -match '\.log$') { return $true }
    if ($File.Name -ieq 'consoleLog.txt') { return $true }
    if ($File.Name -ieq 'output_log.txt') { return $true }
    return $false
}

function Test-HasAnyFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    $item = Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
            Select-Object -First 1
    return [bool]$item
}

function Get-SaveSnapshot([string]$Path) {
    $snapshot = [pscustomobject]@{
        Exists  = $false
        HasData = $false
        Files   = @()
        Count   = 0
        Size    = [long]0
        Newest  = [datetime]::MinValue
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $snapshot }
    $snapshot.Exists = $true

    $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
               Where-Object { -not (Test-ExcludedSaveFile $_) })
    if ($files.Count -eq 0) { return $snapshot }

    $basePath = (Get-Item -LiteralPath $Path -Force).FullName
    $baseLength = (Trim-EndSeparator $basePath).Length + 1
    $list = New-Object System.Collections.Generic.List[object]
    $totalSize = [long]0
    foreach ($file in $files) {
        $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        $relative = $file.FullName.Substring($baseLength)
        $totalSize += $file.Length
        $list.Add([pscustomobject]@{
            Relative  = $relative
            Length    = $file.Length
            LastWrite = $file.LastWriteTimeUtc
            Hash      = $hash
        })
    }

    $snapshot.Files = $list.ToArray()
    $snapshot.Count = $list.Count
    $snapshot.Size = $totalSize
    $snapshot.HasData = $true
    $snapshot.Newest = ($snapshot.Files | Measure-Object -Property LastWrite -Maximum).Maximum
    return $snapshot
}

function Compare-SaveSnapshots([object]$PcSnapshot, [object]$FlashSnapshot) {
    if (-not $PcSnapshot.HasData -and -not $FlashSnapshot.HasData) { return 'Empty' }
    if (-not $PcSnapshot.HasData) { return 'FlashOnly' }
    if (-not $FlashSnapshot.HasData) { return 'PcOnly' }

    $pc = @{}
    foreach ($f in $PcSnapshot.Files) { $pc[$f.Relative.ToLowerInvariant()] = $f }
    $flash = @{}
    foreach ($f in $FlashSnapshot.Files) { $flash[$f.Relative.ToLowerInvariant()] = $f }

    $keys = @($pc.Keys) + @($flash.Keys) | Select-Object -Unique
    $pcAhead = $false
    $flashAhead = $false
    $different = $false

    foreach ($key in $keys) {
        $inPc = $pc.ContainsKey($key)
        $inFlash = $flash.ContainsKey($key)

        if ($inPc -and -not $inFlash) {
            $pcAhead = $true
            $different = $true
            continue
        }
        if ($inFlash -and -not $inPc) {
            $flashAhead = $true
            $different = $true
            continue
        }

        if ($pc[$key].Hash -ne $flash[$key].Hash -or $pc[$key].Length -ne $flash[$key].Length) {
            $different = $true
            $pcTime = $pc[$key].LastWrite
            $flashTime = $flash[$key].LastWrite

            if ($flashTime -gt $pcTime.AddSeconds(2)) {
                $flashAhead = $true
            }
            elseif ($pcTime -gt $flashTime.AddSeconds(2)) {
                $pcAhead = $true
            }
            else {
                # Same timestamp, different content: do not guess.
                $pcAhead = $true
                $flashAhead = $true
            }
        }
    }

    if (-not $different) { return 'Same' }
    if ($pcAhead -and $flashAhead) { return 'Conflict' }
    if ($flashAhead) { return 'FlashNewer' }
    if ($pcAhead) { return 'PcNewer' }
    return 'Conflict'
}

function Copy-SaveFolder([string]$Source, [string]$Destination) {
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { return }
    if (-not (Test-HasAnyFile $Source)) { return }

    # When the PC save is linked to the flash drive these are the same folder.
    if ((Get-Command Get-LinkRealPath -ErrorAction SilentlyContinue) -and
        ((Get-LinkRealPath $Source) -ieq (Get-LinkRealPath $Destination))) { return }

    $sourcePath = Trim-EndSeparator $Source
    $destPath = Trim-EndSeparator $Destination
    $parent = Split-Path -Parent $destPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }

    & robocopy $sourcePath $destPath /MIR /COPY:DAT /DCOPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "Could not copy '$sourcePath' to '$destPath' (robocopy exit code $LASTEXITCODE)."
    }
}

function Copy-Tree([string]$Source, [string]$Destination) {
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { return }
    if (-not (Test-HasAnyFile $Source)) { return }

    # When the PC save is linked to the flash drive these are the same folder.
    if ((Get-Command Get-LinkRealPath -ErrorAction SilentlyContinue) -and
        ((Get-LinkRealPath $Source) -ieq (Get-LinkRealPath $Destination))) { return }

    $sourcePath = Trim-EndSeparator $Source
    $destPath = Trim-EndSeparator $Destination
    $parent = Split-Path -Parent $destPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }

    & robocopy $sourcePath $destPath /E /COPY:DAT /DCOPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "Could not copy '$sourcePath' to '$destPath' (robocopy exit code $LASTEXITCODE)."
    }
}

# ---------------------------------------------------------------------------
# Archives and profiles
# ---------------------------------------------------------------------------

function New-ArchiveDirectory {
    if (-not (Test-Path -LiteralPath $ArchiveRoot)) {
        [void](New-Item -ItemType Directory -Path $ArchiveRoot -Force)
    }

    $stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
    $path = Join-Path $ArchiveRoot $stamp
    if (Test-Path -LiteralPath $path) {
        $path = Join-Path $ArchiveRoot ($stamp + '_' + (Get-Random -Minimum 1000 -Maximum 9999))
    }
    $n = 1
    while (Test-Path -LiteralPath $path) {
        $path = Join-Path $ArchiveRoot ($stamp + '(' + $n + ')')
        $n++
    }
    return $path
}

function Archive-Entry([string]$Side, [string]$Source, [object]$Entry, [string]$ArchiveDirectory) {
    if (-not (Test-HasAnyFile $Source)) { return $false }
    $destination = Join-Path (Join-Path $ArchiveDirectory $Side) $Entry.RelativePath
    Copy-Tree $Source $destination
    return $true
}

function New-ProfileDirectory {
    if (-not (Test-Path -LiteralPath $ProfilesRoot)) {
        [void](New-Item -ItemType Directory -Path $ProfilesRoot -Force)
    }

    $stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
    $path = Join-Path $ProfilesRoot $stamp
    if (Test-Path -LiteralPath $path) {
        $path = Join-Path $ProfilesRoot ($stamp + '_' + (Get-Random -Minimum 1000 -Maximum 9999))
        $stamp = Split-Path -Leaf $path
    }
    $n = 1
    while (Test-Path -LiteralPath $path) {
        $path = Join-Path $ProfilesRoot ($stamp + '(' + $n + ')')
        $n++
    }
    [void](New-Item -ItemType Directory -Path $path -Force)
    return $path
}

function Get-Profiles {
    $profiles = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $ProfilesRoot)) { return ,$profiles }

    foreach ($dir in (Get-ChildItem -LiteralPath $ProfilesRoot -Directory -Force -ErrorAction SilentlyContinue)) {
        $name = $dir.Name
        $created = $dir.Name
        $profileFile = Join-Path $dir.FullName 'profile.txt'
        if (Test-Path -LiteralPath $profileFile) {
            foreach ($line in (Get-Content -LiteralPath $profileFile -ErrorAction SilentlyContinue)) {
                if ($line -match '^\s*Name\s*=\s*(.+?)\s*$') { $name = $Matches[1] }
                elseif ($line -match '^\s*Created\s*=\s*(.+?)\s*$') { $created = $Matches[1] }
            }
        }
        $profiles.Add([pscustomobject]@{
            Path       = $dir.FullName
            FolderName = $dir.Name
            Name       = $name
            Created    = $created
        })
    }

    return ,@($profiles | Sort-Object Created -Descending)
}

function Get-ProfileEntries([object]$Profile) {
    $entriesFile = Join-Path $Profile.Path 'entries.txt'
    if (Test-Path -LiteralPath $entriesFile) {
        $needsMigration = Test-EntryFileNeedsMigration $entriesFile
        $entries = Read-EntryLines $entriesFile
        if ($entries.Count -gt 0) {
            if ($needsMigration) { Write-EntryFile -Path $entriesFile -Entries $entries }
            return ,$entries
        }
    }
    return ,(Read-SaveEntries)
}

function Write-ProfileInfo([string]$ProfilePath, [string]$Name, [string]$Created, [object[]]$Entries) {
    $lines = @(
        "Name=$Name",
        "Created=$Created",
        "Game=$GameName"
    )
    Set-Content -LiteralPath (Join-Path $ProfilePath 'profile.txt') -Value $lines -Encoding ASCII
    Write-EntryFile -Path (Join-Path $ProfilePath 'entries.txt') -Entries $Entries
}

# ---------------------------------------------------------------------------
# Status output
# ---------------------------------------------------------------------------

function Format-Date([datetime]$Date) {
    if ($Date -eq [datetime]::MinValue) { return 'no saves' }
    return $Date.ToLocalTime().ToString('yyyy-MM-dd HH:mm')
}

function Format-SnapshotSummary([object]$Snapshot) {
    if (-not $Snapshot.HasData) { return 'no save files' }
    return ('{0} files, {1}, newest {2}' -f $Snapshot.Count, (Format-Size $Snapshot.Size), (Format-Date $Snapshot.Newest))
}

function Show-EntryStatus([object]$Entry, [int]$Number) {
    $target = $null
    if (Get-Command Get-LinkReparseTarget -ErrorAction SilentlyContinue) {
        $target = Get-LinkReparseTarget $Entry.LocalPath
    }
    $isLink = ($null -ne $target)
    $linkedToFlash = $false
    if ($isLink -and $target -ne '' -and (Get-Command Get-LinkRealPath -ErrorAction SilentlyContinue)) {
        $linkedToFlash = ((Get-LinkRealPath $target) -ieq (Get-LinkRealPath $Entry.PortablePath))
    }

    $pc = Get-SaveSnapshot $Entry.LocalPath
    $flash = Get-SaveSnapshot $Entry.PortablePath
    $status = Compare-SaveSnapshots $pc $flash

    $state = ''
    $stateColor = 'Gray'
    if ($linkedToFlash) {
        $state = 'linked to flash'
        $stateColor = 'Yellow'
    }
    elseif ($isLink) {
        $state = 'linked elsewhere'
        $stateColor = 'Yellow'
    }
    else {
        switch ($status) {
            'Empty'      { $state = 'no saves';        $stateColor = 'Gray' }
            'Same'       { $state = 'in sync';         $stateColor = 'Green' }
            'PcOnly'     { $state = 'PC only';         $stateColor = 'Yellow' }
            'FlashOnly'  { $state = 'flash only';      $stateColor = 'Yellow' }
            'PcNewer'    { $state = 'PC newer';        $stateColor = 'Yellow' }
            'FlashNewer' { $state = 'flash newer';     $stateColor = 'Yellow' }
            'Conflict'   { $state = 'different';       $stateColor = 'Red' }
            default      { $state = $status;           $stateColor = 'Gray' }
        }
    }

    Write-Host ''
    Write-Host ("  [{0}] {1}  ({2}|{3})" -f $Number, $Entry.Label, $Entry.Kind, $Entry.ConfigPath)
    Write-Host ("      State : {0}" -f $state) -ForegroundColor $stateColor
    if ($isLink) {
        $shownTarget = $target
        if ([string]::IsNullOrWhiteSpace($shownTarget)) { $shownTarget = '(target not readable)' }
        Write-Host ("      Link  : -> {0}" -f $shownTarget) -ForegroundColor Yellow
    }
    Write-Host ("      PC    : {0}" -f $Entry.LocalPath) -ForegroundColor Gray
    Write-Host ("              {0}" -f (Format-SnapshotSummary $pc))
    Write-Host ("      Flash : {0}" -f $Entry.PortablePath) -ForegroundColor Gray
    Write-Host ("              {0}" -f (Format-SnapshotSummary $flash))
    return $isLink
}

# ---------------------------------------------------------------------------
# Launch
# ---------------------------------------------------------------------------

function Start-Game {
    if (-not (Test-Path -LiteralPath $GameExePath -PathType Leaf)) {
        throw "Game executable not found: $GameExePath"
    }

    $processName = [System.IO.Path]::GetFileNameWithoutExtension($GameExe)
    $running = @(Get-Process -Name $processName -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        Write-Warn "$GameName is already running. Close it before launching."
        return $false
    }

    Write-Host ''
    Write-Host ("Launching {0}..." -f $GameName) -ForegroundColor Cyan
    Write-Host 'Leave this window open while you play.'
    Write-Host 'Saves are written directly to the flash drive. Your PC save is restored when you quit.'
    Write-Host ''

    $process = Start-Process -FilePath $GameExePath -WorkingDirectory $GameDir -PassThru -Wait
    if ($null -ne $process -and $process.ExitCode -ne 0) {
        Write-Warn ("The game exited with code {0}." -f $process.ExitCode)
    }
    return $true
}

# The README's two GameDVR commands. Applied before a game starts so the
# launcher does not depend on them having been run by hand on this PC.
function Set-GameDvrDisabled {
    $items = @(
        [pscustomobject]@{ Key = 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\GameDVR'; Value = 'AppCaptureEnabled' },
        [pscustomobject]@{ Key = 'HKCU\System\GameConfigStore'; Value = 'GameDVR_Enabled' }
    )
    foreach ($item in $items) {
        & reg.exe add $item.Key /f /t REG_DWORD /v $item.Value /d 0 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw ("reg.exe could not set {0}\{1}." -f $item.Key, $item.Value)
        }
    }
}

function Invoke-PlayMode {
    Write-Header "$GameName - Portable Save Sync"
    Write-Info ("Flash drive : {0}" -f $GameDir)
    Write-Info ("SaveData    : {0}" -f $DataDir)
    Write-Host ''
    try {
        Set-GameDvrDisabled
    }
    catch {
        Write-Warn ("Could not apply the GameDVR setup commands: {0}" -f $_.Exception.Message)
    }
    Write-Host '  Save mode for this session:' -ForegroundColor Cyan
    Write-Muted '  - Your PC save folder is moved aside to PortableGameSaves.'
    Write-Muted '  - The game uses the save folder on the flash drive directly.'
    Write-Muted '  - When you quit, your PC save folder is moved back untouched.'
    Write-Muted '  - New progress stays on the flash drive.'
    Write-Host ''

    if (-not (Test-Path -LiteralPath $GameExePath -PathType Leaf)) {
        throw "Game executable not found: $GameExePath"
    }
    $processName = [System.IO.Path]::GetFileNameWithoutExtension($GameExe)
    $running = @(Get-Process -Name $processName -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        Write-Warn ("{0} is already running. Close it before launching from this drive." -f $GameName)
        return
    }

    $entries = @(Read-SaveEntries)
    Write-Host ("  Save folders ({0}):" -f $entries.Count) -ForegroundColor Cyan
    foreach ($entry in $entries) {
        Write-Host ("    - {0}" -f $entry.Label)
        Write-Muted ("      PC    : {0}" -f $entry.LocalPath)
        Write-Muted ("      Flash : {0}" -f $entry.PortablePath)
    }
    Write-Host ''

    if (-not (Get-Command Enable-FlashLink -ErrorAction SilentlyContinue)) {
        throw 'The save link module (_portable-link.ps1) is missing.'
    }

    try {
        Install-PortableWatcher $script:LinkModule (Join-Path $PSScriptRoot '_portable-watch.ps1')
    }
    catch {
        Write-Warn ("Could not start the save watcher: {0}" -f $_.Exception.Message)
    }

    try {
        $linked = @(Enable-FlashLink $GameName $entries)
        if ($linked.Count -gt 0) {
            Write-Ok 'PC save folder(s) moved aside for this session.'
            Write-Ok 'Saves are read from and written to the flash drive.'
        }
    }
    catch {
        $reason = $_.Exception.Message
        Write-Warn 'Any parked PC save folders were moved back.'
        throw ("Could not prepare the save folders: {0}. Launch cancelled; the game was not started." -f $reason)
    }

    $launched = $false
    try {
        $launched = [bool](Start-Game)
    }
    catch {
        try { [void](Disable-FlashLink $GameName $entries) } catch { }
        throw
    }
    if (-not $launched) {
        try { [void](Disable-FlashLink $GameName $entries) } catch { }
        return
    }

    $restoredOk = $false
    try {
        $restoredOk = [bool](Disable-FlashLink $GameName $entries)
    }
    catch {
        Write-Err ("Could not put the PC save folder back: {0}" -f $_.Exception.Message)
        $restoredOk = $false
    }

    Write-Host ''
    if ($restoredOk) {
        Write-Ok 'Game closed. Your PC save folder was moved back untouched.'
        Write-Ok 'New progress from this session is saved on the flash drive.'
        Write-Info 'Eject the flash drive safely before unplugging it.'
    }
    else {
        Write-Err 'WARNING: The PC save folder could not be moved back yet.'
        Write-Warn 'The background watcher will keep trying to restore it.'
        Write-Warn 'Do not unplug the flash drive until the PC save is restored.'
        Write-Muted 'The new progress is on the flash drive; the parked copy is in PortableGameSaves.'
    }
    if ($script:IsInteractive) { Start-Sleep -Seconds 2 }
}

# ---------------------------------------------------------------------------
# Add save folder
# ---------------------------------------------------------------------------

function Select-FolderDialog([string]$Description, [string]$InitialPath) {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = $Description
    $dialog.ShowNewFolderButton = $false
    if ($InitialPath -and (Test-Path -LiteralPath $InitialPath)) {
        $dialog.SelectedPath = $InitialPath
    }
    $result = $dialog.ShowDialog()
    if ($result -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    return $dialog.SelectedPath
}

function Convert-FolderToEntryParts([string]$Folder) {
    $folderFull = Get-NormalizedPath $Folder
    $roots = @(
        [pscustomobject]@{ Kind = 'LOCALLOW';   Path = (Join-Path $env:USERPROFILE 'AppData\LocalLow') },
        [pscustomobject]@{ Kind = 'ROAMING';    Path = $env:APPDATA },
        [pscustomobject]@{ Kind = 'LOCAL';      Path = $env:LOCALAPPDATA },
        [pscustomobject]@{ Kind = 'DOCUMENTS';  Path = [Environment]::GetFolderPath('MyDocuments') },
        [pscustomobject]@{ Kind = 'SAVEDGAMES'; Path = (Join-Path $env:USERPROFILE 'Saved Games') }
    )

    foreach ($root in $roots) {
        if (-not $root.Path) { continue }
        $rootFull = Trim-EndSeparator (Get-NormalizedPath $root.Path)
        if ($folderFull.ToLowerInvariant() -eq $rootFull.ToLowerInvariant()) { continue }
        if ($folderFull.ToLowerInvariant().StartsWith($rootFull.ToLowerInvariant() + '\')) {
            return [pscustomobject]@{
                Kind = $root.Kind
                Path = $folderFull.Substring($rootFull.Length).TrimStart('\')
            }
        }
    }

    return [pscustomobject]@{ Kind = 'CUSTOM'; Path = $folderFull }
}

function Add-SaveFolder {
    Write-Header "Add a save folder - $GameName"

    $selected = $env:PORTABLE_ADD_PATH
    if ([string]::IsNullOrWhiteSpace($selected)) {
        if (-not $script:IsInteractive) {
            Write-Warn 'No folder was selected.'
            Write-Info 'Set PORTABLE_ADD_PATH to the save folder and run this again.'
            return
        }
        $selected = Select-FolderDialog "Select the folder where $GameName stores its saves." $env:USERPROFILE
        if (-not $selected) {
            Write-Info 'Cancelled.'
            return
        }
    }

    $selected = Get-NormalizedPath $selected
    if (-not (Test-Path -LiteralPath $selected -PathType Container)) {
        throw "Folder not found: $selected"
    }

    $dataFull = Trim-EndSeparator (Get-NormalizedPath $DataDir)
    if ($selected.ToLowerInvariant() -eq $dataFull.ToLowerInvariant() -or
        $selected.ToLowerInvariant().StartsWith($dataFull.ToLowerInvariant() + '\')) {
        throw 'That folder is inside the portable SaveData folder.'
    }

    $parts = Convert-FolderToEntryParts $selected
    $label = $env:PORTABLE_ADD_LABEL
    if ([string]::IsNullOrWhiteSpace($label) -and $script:IsInteractive) {
        $label = Read-Host 'Name for this save folder [Main save]'
    }
    if ([string]::IsNullOrWhiteSpace($label)) { $label = 'Main save' }
    $label = $label.Trim()

    $entry = New-SaveEntry $parts.Kind $parts.Path $label

    $entries = Read-SaveEntries
    $duplicate = $null
    foreach ($existing in $entries) {
        if ($existing.LocalPath.ToLowerInvariant() -eq $entry.LocalPath.ToLowerInvariant()) {
            $duplicate = $existing
            break
        }
    }

    Write-Host ''
    Write-Info ("PC folder    : {0}" -f $selected)
    Write-Info ("Flash folder : {0}" -f $entry.PortablePath)
    Write-Info ("Entry        : {0}|{1}|{2}" -f $entry.Kind, $entry.ConfigPath, $entry.Label)

    if ($duplicate -and (Test-HasAnyFile $entry.PortablePath)) {
        Write-Warn ("That folder is already in _saves.txt as '{0}'." -f $duplicate.Label)
        Write-Muted 'Nothing was changed.'
        return
    }

    if (Test-HasAnyFile $entry.PortablePath) {
        $archiveDir = New-ArchiveDirectory
        [void](Archive-Entry 'flash-drive' $entry.PortablePath $entry $archiveDir)
        Write-Muted ("Archived the existing flash copy in {0}" -f $archiveDir)
    }

    if (Test-HasAnyFile $selected) {
        $fileCount = @(Get-ChildItem -LiteralPath $selected -Recurse -File -Force -ErrorAction SilentlyContinue).Count
        Copy-SaveFolder $selected $entry.PortablePath
        Write-Ok ("Copied {0} existing file(s) from this PC to the flash folder." -f $fileCount)
    }
    else {
        [void](New-Item -ItemType Directory -Path $entry.PortablePath -Force)
        Write-Ok 'Created an empty save folder on the flash drive.'
    }

    if (-not $duplicate) {
        $entries.Add($entry)
        Write-SavesFile $entries
        Write-Ok ("Added '{0}' to _saves.txt." -f $entry.Label)
    }
    else {
        Write-Ok ("'{0}' is already listed in _saves.txt." -f $duplicate.Label)
    }
    Write-Muted ("_saves.txt   : {0}" -f $SavesFile)
}

# ---------------------------------------------------------------------------
# Manage saves
# ---------------------------------------------------------------------------

function New-SaveProfile {
    $entries = Read-SaveEntries
    $pcNewest = [datetime]::MinValue
    $flashNewest = [datetime]::MinValue
    foreach ($entry in $entries) {
        $pc = Get-SaveSnapshot $entry.LocalPath
        $flash = Get-SaveSnapshot $entry.PortablePath
        if ($pc.Newest -gt $pcNewest) { $pcNewest = $pc.Newest }
        if ($flash.Newest -gt $flashNewest) { $flashNewest = $flash.Newest }
    }

    $source = ''
    while ($true) {
        Write-Header "Create a save profile - $GameName"
        Write-Host '  Copy saves from:' -ForegroundColor Cyan
        Write-Info ("  [1] This PC     (newest: {0})" -f (Format-Date $pcNewest))
        Write-Info ("  [2] Flash drive (newest: {0})" -f (Format-Date $flashNewest))
        $answer = Read-Host 'Copy from 1 or 2? [Enter = flash, 0 = cancel]'
        if ([string]::IsNullOrWhiteSpace($answer)) { $source = '2'; break }
        switch ($answer.Trim().ToLowerInvariant()) {
            '0' { Write-Info 'Cancelled.'; return }
            'cancel' { Write-Info 'Cancelled.'; return }
            '1' { $source = '1'; break }
            'pc' { $source = '1'; break }
            '2' { $source = '2'; break }
            'flash' { $source = '2'; break }
            default {
                Write-Warn ("Invalid choice '{0}'. Enter 1 for this PC, 2 for the flash drive, or 0 to cancel." -f $answer.Trim())
                Write-Host ''
            }
        }
        if ($source) { break }
    }

    $name = Read-Host 'Profile name [Enter for date/time name]'
    if ([string]::IsNullOrWhiteSpace($name)) {
        $name = 'Profile ' + (Get-Date -Format 'yyyy-MM-dd HH:mm')
    }
    $name = $name.Trim()

    $profilePath = New-ProfileDirectory
    $created = Split-Path -Leaf $profilePath
    $copied = 0
    $savedEntries = @()

    foreach ($entry in $entries) {
        $sourcePath = if ($source -eq '1') { $entry.LocalPath } else { $entry.PortablePath }
        if (-not (Test-HasAnyFile $sourcePath)) { continue }

        $destination = Join-Path (Join-Path $profilePath $entry.KindFolder) $entry.RelativePath
        Copy-Tree $sourcePath $destination
        $copied++
        $savedEntries += $entry
    }

    if ($copied -eq 0) {
        Remove-Item -LiteralPath $profilePath -Recurse -Force -ErrorAction SilentlyContinue
        Write-Warn 'There were no save files to copy from that location.'
        return
    }

    Write-ProfileInfo $profilePath $name $created $savedEntries
    Write-Host ''
    Write-Ok ("Created profile '{0}' with {1} save folder(s)." -f $name, $copied)
    Write-Muted ("Profile folder: {0}" -f $profilePath)
}

function Restore-SaveProfile {
    $profiles = @(Get-Profiles)
    if ($profiles.Count -eq 0) {
        Write-Warn 'There are no save profiles yet.'
        return
    }

    $profile = $null
    while ($true) {
        Write-Header "Restore a save profile - $GameName"
        Write-Host '  Saved profiles:' -ForegroundColor Cyan
        for ($i = 0; $i -lt $profiles.Count; $i++) {
            Write-Info ("  [{0}] {1}  ({2})" -f ($i + 1), $profiles[$i].Name, $profiles[$i].Created)
        }
        Write-Host ''
        $answer = Read-Host 'Profile number (Enter or 0 to cancel)'
        if ([string]::IsNullOrWhiteSpace($answer) -or $answer.Trim() -eq '0') {
            Write-Info 'Cancelled.'
            return
        }
        $index = 0
        if ([int]::TryParse($answer.Trim(), [ref]$index) -and $index -ge 1 -and $index -le $profiles.Count) {
            $profile = $profiles[$index - 1]
            break
        }
        Write-Warn ("Invalid profile number '{0}'. Enter a number from 1 to {1}, or 0 to cancel." -f $answer.Trim(), $profiles.Count)
        Write-Host ''
    }

    if (-not (Read-YesNo ("Restore '{0}'? This replaces the current saves. (y/N)" -f $profile.Name))) {
        Write-Info 'Cancelled.'
        return
    }

    $entries = Get-ProfileEntries $profile
    $archiveDir = New-ArchiveDirectory
    foreach ($entry in $entries) {
        [void](Archive-Entry 'this-pc' $entry.LocalPath $entry $archiveDir)
        [void](Archive-Entry 'flash-drive' $entry.PortablePath $entry $archiveDir)
    }

    $restored = 0
    foreach ($entry in $entries) {
        $source = Join-Path (Join-Path $profile.Path $entry.KindFolder) $entry.RelativePath
        if (-not (Test-HasAnyFile $source)) { continue }
        Copy-SaveFolder $source $entry.LocalPath
        Copy-SaveFolder $source $entry.PortablePath
        $restored++
    }

    if ($restored -eq 0) {
        Write-Warn 'That profile does not contain any matching save files.'
        return
    }
    Write-Host ''
    Write-Ok ("Restored profile '{0}' to this PC and the flash drive." -f $profile.Name)
    Write-Muted ("Backup of the previous saves: {0}" -f $archiveDir)
}

function Remove-SaveProfile {
    $profiles = @(Get-Profiles)
    if ($profiles.Count -eq 0) {
        Write-Warn 'There are no save profiles yet.'
        return
    }

    $profile = $null
    while ($true) {
        Write-Header "Delete a save profile - $GameName"
        Write-Host '  Saved profiles:' -ForegroundColor Cyan
        for ($i = 0; $i -lt $profiles.Count; $i++) {
            Write-Info ("  [{0}] {1}  ({2})" -f ($i + 1), $profiles[$i].Name, $profiles[$i].Created)
        }
        Write-Host ''
        $answer = Read-Host 'Profile number (Enter or 0 to cancel)'
        if ([string]::IsNullOrWhiteSpace($answer) -or $answer.Trim() -eq '0') {
            Write-Info 'Cancelled.'
            return
        }
        $index = 0
        if ([int]::TryParse($answer.Trim(), [ref]$index) -and $index -ge 1 -and $index -le $profiles.Count) {
            $profile = $profiles[$index - 1]
            break
        }
        Write-Warn ("Invalid profile number '{0}'. Enter a number from 1 to {1}, or 0 to cancel." -f $answer.Trim(), $profiles.Count)
        Write-Host ''
    }

    if (-not (Read-YesNo ("Delete profile '{0}'? (y/N)" -f $profile.Name))) {
        Write-Info 'Cancelled.'
        return
    }

    Remove-Item -LiteralPath $profile.Path -Recurse -Force
    Write-Host ''
    Write-Ok ("Deleted profile '{0}'." -f $profile.Name)
}

function Backup-Now {
    Write-Header "Back up current saves - $GameName"
    $entries = Read-SaveEntries
    $archiveDir = New-ArchiveDirectory
    $count = 0
    foreach ($entry in $entries) {
        if (Archive-Entry 'this-pc' $entry.LocalPath $entry $archiveDir) { $count++ }
        if (Archive-Entry 'flash-drive' $entry.PortablePath $entry $archiveDir) { $count++ }
    }
    Write-Host ''
    if ($count -eq 0) {
        Write-Warn 'There were no save files to back up.'
        if (Test-Path -LiteralPath $archiveDir) {
            Remove-Item -LiteralPath $archiveDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    else {
        Write-Ok ("Saved a backup of {0} save folder(s)." -f $count)
        Write-Muted ("Backup folder: {0}" -f $archiveDir)
    }
}

function Manage-SaveFolders {
    $clearScreen = $true
    while ($true) {
        if ($clearScreen) { Clear-ScreenIfInteractive } else { Write-Host '' }
        $entries = Read-SaveEntries
        Write-Header "Save folders - $GameName"
        Write-Muted ("_saves.txt: {0}" -f $SavesFile)
        Write-Host ''
        for ($i = 0; $i -lt $entries.Count; $i++) {
            Write-Host ("  [{0}] {1}  ({2}|{3})" -f ($i + 1), $entries[$i].Label, $entries[$i].Kind, $entries[$i].ConfigPath)
            Write-Muted ("      PC    : {0}" -f $entries[$i].LocalPath)
            Write-Muted ("      Flash : {0}" -f $entries[$i].PortablePath)
        }
        Write-Host ''
        Write-Host '  [A] Add another save folder'
        Write-Host '  [R] Remove a save folder from the list'
        Write-Host '  [B] Back'
        $choice = Read-Host 'Choose'
        if ([string]::IsNullOrWhiteSpace($choice) -or $choice.Trim() -eq '0') { return }

        switch ($choice.Trim().ToUpperInvariant()) {
            'A' {
                Add-SaveFolder
                Pause-IfInteractive
                $clearScreen = $true
            }
            'R' {
                if ($entries.Count -le 1) {
                    Write-Warn 'Keep at least one save folder in _saves.txt.'
                    Pause-IfInteractive
                    $clearScreen = $true
                    continue
                }
                $remove = $null
                while ($true) {
                    $answer = Read-Host 'Number to remove (Enter or 0 to cancel)'
                    if ([string]::IsNullOrWhiteSpace($answer) -or $answer.Trim() -eq '0') {
                        Write-Info 'Cancelled.'
                        break
                    }
                    $index = 0
                    if ([int]::TryParse($answer.Trim(), [ref]$index) -and $index -ge 1 -and $index -le $entries.Count) {
                        $remove = $entries[$index - 1]
                        break
                    }
                    Write-Warn ("Invalid number '{0}'. Enter a number from 1 to {1}, or 0 to cancel." -f $answer.Trim(), $entries.Count)
                }
                if ($remove) {
                    if (Read-YesNo ("Remove '{0}' from _saves.txt? Files will not be deleted. (y/N)" -f $remove.Label)) {
                        $kept = @($entries | Where-Object { $_.LocalPath -ne $remove.LocalPath })
                        Write-SavesFile $kept
                        Write-Ok 'Removed from _saves.txt. The save files were not deleted.'
                    }
                    else {
                        Write-Info 'Cancelled.'
                    }
                }
                Pause-IfInteractive
                $clearScreen = $true
            }
            'B' { return }
            default {
                Write-Warn ("Invalid choice '{0}'. Enter A, R, or B." -f $choice.Trim())
                $clearScreen = $false
            }
        }
    }
}

function Manage-Saves {
    $clearScreen = $true
    while ($true) {
        if ($clearScreen) { Clear-ScreenIfInteractive } else { Write-Host '' }
        Write-Header "Manage saves - $GameName"
        Write-Muted ("SaveData: {0}" -f $DataDir)
        $entries = Read-SaveEntries
        $anyLinked = $false
        for ($i = 0; $i -lt $entries.Count; $i++) {
            if (Show-EntryStatus $entries[$i] ($i + 1)) { $anyLinked = $true }
        }
        if ($anyLinked) {
            Write-Host ''
            Write-Warn 'WARNING: A save folder is currently linked to the flash drive.'
            Write-Warn 'A game session may be active. Do not change saves while it is running.'
            Write-Muted 'Close the game and let Play finish so the PC save is restored.'
        }

        Write-Host ''
        Write-Host '  [1] Back up current saves now'
        Write-Host '  [2] Create a named save profile'
        Write-Host '  [3] Restore a save profile'
        Write-Host '  [4] Delete a save profile'
        Write-Host '  [5] Manage save folders in _saves.txt'
        Write-Host '  [6] Open the SaveData folder'
        Write-Host '  [0] Exit'
        $choice = Read-Host 'Choose an option'
        if ([string]::IsNullOrWhiteSpace($choice) -or $choice.Trim() -eq '0') { return }

        switch ($choice.Trim()) {
            '1' { Backup-Now; Pause-IfInteractive; $clearScreen = $true }
            '2' { New-SaveProfile; Pause-IfInteractive; $clearScreen = $true }
            '3' { Restore-SaveProfile; Pause-IfInteractive; $clearScreen = $true }
            '4' { Remove-SaveProfile; Pause-IfInteractive; $clearScreen = $true }
            '5' { Manage-SaveFolders; $clearScreen = $true }
            '6' {
                if (-not (Test-Path -LiteralPath $DataDir)) {
                    [void](New-Item -ItemType Directory -Path $DataDir -Force)
                }
                Start-Process explorer.exe -ArgumentList ('"' + $DataDir + '"')
                Write-Ok ("Opened {0}" -f $DataDir)
                Pause-IfInteractive
                $clearScreen = $true
            }
            default {
                Write-Warn ("Invalid choice '{0}'. Enter a number from 0 to 6." -f $choice.Trim())
                $clearScreen = $false
            }
        }
    }
}

function Manage-SaveProfiles {
    $clearScreen = $true
    while ($true) {
        if ($clearScreen) { Clear-ScreenIfInteractive } else { Write-Host '' }
        Write-Header "Edit save profiles - $GameName"
        Write-Muted ("SaveData: {0}" -f $DataDir)
        $entries = Read-SaveEntries
        $anyLinked = $false
        for ($i = 0; $i -lt $entries.Count; $i++) {
            if (Show-EntryStatus $entries[$i] ($i + 1)) { $anyLinked = $true }
        }
        if ($anyLinked) {
            Write-Host ''
            Write-Warn 'WARNING: A save folder is currently linked to the flash drive.'
            Write-Warn 'A game session may be active. Do not change saves while it is running.'
            Write-Muted 'Close the game and let Play finish so the PC save is restored.'
        }

        Write-Host ''
        Write-Host '  [1] Load a save profile'
        Write-Host '  [2] Make a new save profile'
        Write-Host '  [3] Delete a save profile'
        Write-Host '  [0] Exit'
        $choice = Read-Host 'Choose an option'
        if ([string]::IsNullOrWhiteSpace($choice) -or $choice.Trim() -eq '0') { return }

        switch ($choice.Trim()) {
            '1' { Restore-SaveProfile; Pause-IfInteractive; $clearScreen = $true }
            '2' { New-SaveProfile; Pause-IfInteractive; $clearScreen = $true }
            '3' { Remove-SaveProfile; Pause-IfInteractive; $clearScreen = $true }
            default {
                Write-Warn ("Invalid choice '{0}'. Enter a number from 0 to 3." -f $choice.Trim())
                $clearScreen = $false
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Game detection and picker
# ---------------------------------------------------------------------------

function Get-GameSettings([string]$GameDir) {
    $settings = @{}
    $path = Join-Path $GameDir '_portable-settings.txt'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $settings }
    foreach ($line in (Get-Content -LiteralPath $path -ErrorAction SilentlyContinue)) {
        $line = $line.Trim()
        if (-not $line -or $line.StartsWith('#') -or $line.StartsWith(';')) { continue }
        $idx = $line.IndexOf('=')
        if ($idx -lt 1) { continue }
        $key = $line.Substring(0, $idx).Trim().ToLowerInvariant()
        $value = $line.Substring($idx + 1).Trim().Trim('"')
        if ($key -and $value) { $settings[$key] = $value }
    }
    return $settings
}

function Get-NormalizedName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    return ($Name -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
}

function Test-IsHelperExecutable([string]$Name) {
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Name)
    if ($base -match '(?i)^(UnityCrashHandler|CrashReportClient|CrashHandler|unins\d*|uninstall|setup|install|vcredist|dxsetup|dotnet|UE4PrereqSetup|UEPrereqSetup|oalinst|PhysX)') {
        return $true
    }
    if ($base -match '(?i)(_setup|-setup|_installer|-installer)$') { return $true }
    return $false
}

function Get-GameExecutableCandidates([string]$GameDir) {
    $files = @(Get-ChildItem -LiteralPath $GameDir -Filter '*.exe' -File -Force -ErrorAction SilentlyContinue |
        Where-Object { -not (Test-IsHelperExecutable $_.Name) })
    if ($files.Count -eq 0) {
        $files = @(Get-ChildItem -LiteralPath $GameDir -Filter '*.exe' -File -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-IsHelperExecutable $_.Name) })
    }
    return $files
}

function Find-GameExecutable([string]$GameDir, [string]$GameName) {
    $candidates = @(Get-GameExecutableCandidates $GameDir)
    if ($candidates.Count -eq 0) { return $null }

    $gameToken = Get-NormalizedName $GameName
    if ($gameToken) {
        foreach ($file in $candidates) {
            $exeToken = Get-NormalizedName ([System.IO.Path]::GetFileNameWithoutExtension($file.Name))
            if ($exeToken -eq $gameToken) {
                return $file.FullName.Substring($GameDir.Length).TrimStart('\')
            }
        }
        $partial = @($candidates | Where-Object {
            $exeToken = Get-NormalizedName ([System.IO.Path]::GetFileNameWithoutExtension($_.Name))
            $exeToken.Length -ge 3 -and $gameToken.Length -ge 3 -and
                ($exeToken.StartsWith($gameToken) -or $gameToken.StartsWith($exeToken))
        })
        if ($partial.Count -eq 1) {
            return $partial[0].FullName.Substring($GameDir.Length).TrimStart('\')
        }
    }

    if ($candidates.Count -eq 1) {
        return $candidates[0].FullName.Substring($GameDir.Length).TrimStart('\')
    }
    return $null
}

function Get-GameCandidateFolders {
    $result = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $script:LibraryRoot -PathType Container)) { return $result }
    $dirs = @(Get-ChildItem -LiteralPath $script:LibraryRoot -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($dir in $dirs) {
        if ($dir.Name.StartsWith('_') -or $dir.Name.StartsWith('.') -or $dir.Name.StartsWith('$')) { continue }
        if ($dir.FullName -ieq $script:ToolkitDir) { continue }
        $hasMarker = (Test-Path -LiteralPath (Join-Path $dir.FullName '_saves.txt')) -or
                     (Test-Path -LiteralPath (Join-Path $dir.FullName 'SaveData'))
        $hasExe = (@(Get-GameExecutableCandidates $dir.FullName).Count -gt 0)
        if ($hasMarker -or $hasExe) { $result.Add($dir) }
    }
    return $result
}

function Select-GameFolder {
    $candidates = @(Get-GameCandidateFolders)
    if ($candidates.Count -eq 0) {
        throw "No game folders found in $script:LibraryRoot."
    }
    if ($candidates.Count -eq 1) {
        return $candidates[0].FullName
    }
    if (-not $script:IsInteractive) {
        throw 'No game folder was specified. Pass a game folder or set PORTABLE_GAME_DIR.'
    }

    while ($true) {
        Write-Header 'Portable Save Sync - choose a game'
        for ($i = 0; $i -lt $candidates.Count; $i++) {
            $c = $candidates[$i]
            $exe = Find-GameExecutable $c.FullName $c.Name
            $detail = if ($exe) { $exe } else { 'multiple or unknown executables - use _portable-settings.txt' }
            Write-Info ("[{0}] {1}  ({2})" -f ($i + 1), $c.Name, $detail)
        }
        Write-Info '[0] Cancel'
        $answer = Read-Host 'Select a game'
        if ([string]::IsNullOrWhiteSpace($answer)) {
            Write-Info 'Cancelled.'
            return $null
        }
        $choice = 0
        if ([int]::TryParse($answer.Trim(), [ref]$choice) -and $choice -ge 0 -and $choice -le $candidates.Count) {
            if ($choice -eq 0) {
                Write-Info 'Cancelled.'
                return $null
            }
            return $candidates[$choice - 1].FullName
        }
        Write-Warn ("Invalid choice '{0}'. Enter a number from 0 to {1}." -f $answer.Trim(), $candidates.Count)
    }
}

function Resolve-GameDir([string]$Provided) {
    if (-not [string]::IsNullOrWhiteSpace($Provided)) { return $Provided }
    if (-not [string]::IsNullOrWhiteSpace($env:PORTABLE_GAME_DIR)) { return $env:PORTABLE_GAME_DIR }
    return (Select-GameFolder)
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

$GameDir = Resolve-GameDir $GameDir
if ([string]::IsNullOrWhiteSpace($GameDir)) { exit 0 }

$GameDir = Trim-EndSeparator (Get-NormalizedPath $GameDir)
if (-not (Test-Path -LiteralPath $GameDir -PathType Container)) {
    throw "Game folder not found: $GameDir"
}

$settings = Get-GameSettings $GameDir

if ([string]::IsNullOrWhiteSpace($GameName)) {
    if ($settings.ContainsKey('gamename')) { $GameName = $settings['gamename'] }
    else { $GameName = Split-Path -Leaf $GameDir }
}

if ([string]::IsNullOrWhiteSpace($GameExe)) {
    if ($settings.ContainsKey('gameexe')) { $GameExe = $settings['gameexe'] }
    else { $GameExe = Find-GameExecutable $GameDir $GameName }
}
if ([string]::IsNullOrWhiteSpace($GameExe)) {
    throw "Could not find the game executable in $GameDir. Add GameExe=... to _portable-settings.txt in the game folder."
}
$GameExe = [Environment]::ExpandEnvironmentVariables($GameExe.Trim().Trim('"'))

if ([string]::IsNullOrWhiteSpace($SaveKind)) {
    if ($settings.ContainsKey('savekind')) { $SaveKind = $settings['savekind'] }
    else { $SaveKind = 'LOCALLOW' }
}
if ([string]::IsNullOrWhiteSpace($SavePath)) {
    if ($settings.ContainsKey('savepath')) { $SavePath = $settings['savepath'] }
    else { $SavePath = $GameName }
}

$DataDir = Join-Path $GameDir 'SaveData'
$SavesFile = Join-Path $GameDir '_saves.txt'
$ArchiveRoot = Join-Path (Join-Path $DataDir '_archive') $GameName
$ProfilesRoot = Join-Path $DataDir 'Profiles'
$GameExePath = if ([System.IO.Path]::IsPathRooted($GameExe)) { Get-NormalizedPath $GameExe } else { Join-Path $GameDir $GameExe }

if ($script:Mode -ne 'Play') {
    $host.UI.RawUI.WindowTitle = "Save Sync - $GameName"
}

try {
    switch ($script:Mode) {
        'Add' {
            Add-SaveFolder
            Pause-IfInteractive
        }
        'Manage' {
            Manage-Saves
            Pause-IfInteractive
        }
        'Profiles' {
            Manage-SaveProfiles
            Pause-IfInteractive
        }
        default {
            Invoke-PlayMode
        }
    }
    exit 0
}
catch {
    Write-Host ''
    Write-Err $_.Exception.Message
    if ($script:IsInteractive) {
        Write-Host ''
        [void](Read-Host 'Press Enter to close')
    }
    exit 1
}
