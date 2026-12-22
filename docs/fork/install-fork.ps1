# Installs a locally built rustyfiles fork (Arabic + RTL, HyperGlass visible in screen sharing,
# in-app fork uninstall) over an existing Velopack install, so the existing shortcuts, HKCU Run entry
# and scheduled tasks keep working.
#
# What it does:
#   1. stops the running rustyfiles processes,
#   2. works out the exact pre-fork state and keeps it in <install>\fork-backup\ + fork-install.json
#      (the first time only; later runs keep the original baseline):
#        - fork-install.json already there: keep the baseline it records,
#        - a stock (upstream) install: snapshot current\, the root launcher, settings.toml and the
#          administrator helper as they are now,
#        - an old fork install without fork-install.json: migrate the pre-fork backup it left
#          (newest current-backup-* without the fork marker, newest settings.toml.bak-* without
#          hg_capture_visible, the official Velopack launcher stub of that version, the helper from
#          the backup),
#        - nothing installed: record that there is no pre-fork backup,
#   3. backs up the current install folder to current-backup-<stamp>, then overwrites the app binaries
#      in <install>\current, the root launcher and sq.version,
#   4. updates the administrator helper in C:\Program Files\rustyfiles-helper when present,
#   5. copies uninstall-fork.ps1 into the install root (the in-app "Uninstall fork..." button),
#   6. sets auto_update = false, desktop_live_wallpaper = true, live_wallpaper_offered = true and
#      hg_capture_visible = true in the root table of %APPDATA%\rustyfiles\settings.toml (the backup it
#      makes first is listed in fork-install.json so uninstall-fork.ps1 removes it again).
#
# uninstall-fork.ps1 reads fork-install.json and puts all of it back:
#   powershell -ExecutionPolicy Bypass -File docs\fork\uninstall-fork.ps1
#
# Usage (from the repository root, PowerShell):
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1 -BuildDir D:\build\target\release
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1 -NoLiveWallpaper
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1 -NoCaptureVisible
param(
    [string]$BuildDir = "",
    [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA "rustyfiles"),
    [string]$Version = "",
    [string]$HelperPath = "C:\Program Files\rustyfiles-helper\rustyfiles-elevated.exe",
    [switch]$SkipHelper,
    [switch]$NoLiveWallpaper,
    [switch]$NoCaptureVisible,
    [switch]$NoProcessStop
)

$ErrorActionPreference = "Stop"

$repoRoot = ""
try {
    $cand = (Resolve-Path (Join-Path $PSScriptRoot "..\..") -ErrorAction Stop).Path
    if (Test-Path -LiteralPath (Join-Path $cand "Cargo.toml")) { $repoRoot = $cand }
} catch { }

if (-not $BuildDir) {
    $BuildDir = Join-Path $PSScriptRoot "payload"
    if (-not (Test-Path -LiteralPath $BuildDir)) { $BuildDir = Join-Path $PSScriptRoot "..\..\target\release" }
}
if (-not (Test-Path -LiteralPath $BuildDir) -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot "payload"))) {
    # Release archive layout: install-fork.ps1 sits next to payload/ with the built binaries.
    $BuildDir = Join-Path $PSScriptRoot "payload"
}
if (-not (Test-Path -LiteralPath $BuildDir)) { throw "build folder not found: $BuildDir (build the fork first, or pass -BuildDir; see FORK.md)" }
$BuildDir = (Resolve-Path -LiteralPath $BuildDir).Path

$appFiles = @(
    "rustyfiles.exe",
    "directlook.exe",
    "rustyfiles-shellguard.exe",
    "rustyfiles-elevated.exe",
    "rustyfiles_dialog.dll"
)
foreach ($f in $appFiles + @("rustyfiles-launcher.exe")) {
    $src = Join-Path $BuildDir $f
    if (-not (Test-Path -LiteralPath $src)) {
        throw "missing build output: $src`nBuild it with:`n  cargo build --release --locked -p rf-app -p rf-dialog -p rf-shellguard -p rf-elevate -p rf-launcher"
    }
}

# Version stamped into sq.version: -Version, a VERSION file next to this script (release archives),
# or the workspace version from Cargo.toml.
if (-not $Version) {
    $versionFile = Join-Path $PSScriptRoot "VERSION"
    if (Test-Path -LiteralPath $versionFile) { $Version = (Get-Content -LiteralPath $versionFile -Raw).Trim() }
}
if (-not $Version -and $repoRoot) {
    $cargo = Join-Path $repoRoot "Cargo.toml"
    if (Test-Path -LiteralPath $cargo) {
        $m = Select-String -Path $cargo -Pattern '^\s*version\s*=\s*"([^"]+)"' | Select-Object -First 1
        if ($m -and $m.Matches.Count) { $Version = $m.Matches[0].Groups[1].Value }
    }
}
if (-not $Version) { $Version = "1.3.0" }

# ---------------------------------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------------------------------

# Stops every rustyfiles process and waits until they are gone: the dock watchdog and the logon task can
# otherwise start one again in the middle of the copy.
function Stop-Rustyfiles {
    if ($NoProcessStop) { return }
    $names = 'rustyfiles', 'directlook', 'rustyfiles-shellguard', 'rustyfiles-elevated'
    for ($i = 0; $i -lt 24; $i++) {
        $running = @(Get-Process $names -ErrorAction SilentlyContinue)
        if ($running.Count -eq 0) { return }
        foreach ($proc in $running) {
            try { Stop-Process -Id $proc.Id -Force -ErrorAction Stop } catch { }
        }
        Start-Sleep -Milliseconds 250
    }
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json) } catch { return $null }
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-Marker {
    param([string]$Path, $Marker)
    Write-Utf8NoBom $Path ($Marker | ConvertTo-Json -Depth 10)
}

# ASCII string search in a (large) binary without loading the whole file as a string.
function Test-FileContainsAscii {
    param([string]$Path, [string]$Needle)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $latin1 = [System.Text.Encoding]::GetEncoding(28591)
        $overlap = 64
        $chunk = 8MB
        $buf = New-Object byte[] ($chunk + $overlap)
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            while ($true) {
                $read = $fs.Read($buf, 0, $buf.Length)
                if ($read -le 0) { break }
                $text = $latin1.GetString($buf, 0, $read)
                if ($text.IndexOf($Needle, [System.StringComparison]::Ordinal) -ge 0) { return $true }
                if ($read -lt $buf.Length) { break }
                $fs.Seek(-$overlap, [System.IO.SeekOrigin]::Current) | Out-Null
            }
        } finally { $fs.Dispose() }
    } catch { }
    return $false
}

# Every fork build has the hg_capture_visible setting; upstream builds never had it.
function Test-ForkBinary {
    param([string]$Path)
    if (-not $Path) { return $false }
    return (Test-FileContainsAscii $Path "hg_capture_visible")
}

function Get-SqVersion {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($Path)
        $m = [regex]::Match($text, '<version>\s*([^<\s]+)\s*</version>')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch { }
    return $null
}

# A Velopack execution stub: small (under 2 MB) and it starts Update.exe.
function Test-VelopackStub {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $len = (Get-Item -LiteralPath $Path).Length
        if ($len -lt 100KB -or $len -gt 2MB) { return $false }
        return (Test-FileContainsAscii $Path "Update.exe")
    } catch { return $false }
}

function Get-SettingsBackupFiles {
    $settingsDir = Join-Path $env:APPDATA "rustyfiles"
    if (-not (Test-Path -LiteralPath $settingsDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $settingsDir -File -Filter "settings.toml.bak-*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object { $_.FullName })
}

# The official launcher stub of a version: the portable zip of the official GitHub release has it at its root.
# Look in the usual caches first, then download the release's portable zip; $null when it cannot be had.
function Get-OfficialStub {
    param([string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return $null }
    try {
        $cacheDir = Join-Path $env:TEMP ("rustyfiles-official-stub\v" + $Version)
        $cached = Join-Path $cacheDir "rustyfiles.exe"
        if (Test-VelopackStub $cached) { return $cached }
        $extra = Join-Path $env:TEMP ("opencode\rf-official\v" + $Version + "\rustyfiles.exe")
        if (Test-VelopackStub $extra) {
            New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
            Copy-Item -LiteralPath $extra -Destination $cached -Force
            return $cached
        }
        $zip = Join-Path $env:TEMP ("opencode\rf-official\v" + $Version + "-portable.zip")
        $downloaded = $false
        if (-not (Test-Path -LiteralPath $zip)) {
            $zip = Join-Path $env:TEMP ("rustyfiles-official-v" + $Version + "-portable.zip")
            if (-not (Test-Path -LiteralPath $zip)) {
                $url = "https://github.com/gelenmedya/rustyfiles/releases/download/v" + $Version + "/rustyfiles-win-Portable.zip"
                "downloading the official portable zip for the launcher stub: $url"
                $oldProgress = $ProgressPreference
                $ProgressPreference = 'SilentlyContinue'
                try {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 180
                    $downloaded = $true
                } catch {
                    "WARN: could not download the official portable zip: $($_.Exception.Message)"
                    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue }
                    $ProgressPreference = $oldProgress
                    return $null
                }
                $ProgressPreference = $oldProgress
            }
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [System.IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $entry = $archive.Entries | Where-Object { $_.FullName -ieq "rustyfiles.exe" } | Select-Object -First 1
            if (-not $entry) { return $null }
            New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $cached, $true)
        } finally { $archive.Dispose() }
        if ($downloaded) { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue }
        if (Test-VelopackStub $cached) { return $cached }
    } catch {
        "WARN: launcher stub lookup failed: $($_.Exception.Message)"
    }
    return $null
}

function New-Marker {
    return [ordered]@{
        schema = 1
        fork = "rustyfiles-fork"
        forkVersion = $Version
        installedAt = (Get-Date -Format "yyyy-MM-ddTHH:mm:ss")
        installer = "install-fork.ps1"
        installRoot = $InstallRoot
        baseline = [ordered]@{
            kind = "none"
            version = ""
            current = $null
            launcher = $null
            helper = $null
            settings = $null
            settingsExisted = $true
            helperPath = $HelperPath
            capturedAt = $null
            source = ""
        }
        externalBaselineDir = ""
        cleanup = [ordered]@{ settingsBackups = @() }
        backups = @()
    }
}

# Works out the pre-fork state and copies it into fork-backup\, filling $marker.baseline.
function Initialize-Baseline {
    param($marker, [string]$cur)
    $backupRoot = Join-Path $InstallRoot "fork-backup"
    $curExe = Join-Path $cur "rustyfiles.exe"
    $settingsDir = Join-Path $env:APPDATA "rustyfiles"
    $settingsPath = Join-Path $settingsDir "settings.toml"

    if (-not (Test-Path -LiteralPath $curExe)) {
        # nothing installed here yet: there is no pre-fork state to keep
        $marker.baseline.kind = "none"
        $marker.baseline.source = "empty-install"
        return
    }

    $sourceDir = $null
    $sourceKind = ""
    $cleanupSettings = @()

    if (-not (Test-ForkBinary $curExe)) {
        # a stock (upstream) install: what is in current\ now is the state before the fork
        $sourceDir = $cur
        $sourceKind = "existing-install"
    } else {
        # an old fork install (before fork-install.json): the newest backup without the fork marker is the pre-fork app
        $dirs = @(Get-ChildItem -LiteralPath $InstallRoot -Directory -Filter "current-backup-*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
        foreach ($d in $dirs) {
            $exe = Join-Path $d.FullName "rustyfiles.exe"
            if ((Test-Path -LiteralPath $exe) -and -not (Test-ForkBinary $exe)) { $sourceDir = $d.FullName; break }
        }
        if (-not $sourceDir) {
            $marker.baseline.kind = "none"
            $marker.baseline.source = "legacy-without-backup"
            "WARN: this looks like an old fork install but no pre-fork current-backup-* was found; uninstalling will remove the app"
            return
        }
        $sourceKind = "legacy-migration"
        $cleanupSettings = @(Get-SettingsBackupFiles)
    }

    New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null

    # current\
    $bcur = Join-Path $backupRoot "current"
    if (Test-Path -LiteralPath $bcur) { Remove-Item -LiteralPath $bcur -Recurse -Force }
    Copy-Item -LiteralPath $sourceDir -Destination $bcur -Recurse -Force
    $marker.baseline.kind = "backup"
    $marker.baseline.current = "fork-backup\current"
    $marker.baseline.version = [string](Get-SqVersion (Join-Path $bcur "sq.version"))
    if (-not $marker.baseline.version) { $marker.baseline.version = "unknown" }

    # settings.toml
    $bset = Join-Path $backupRoot "settings.toml"
    if ($sourceKind -eq "existing-install") {
        if (Test-Path -LiteralPath $settingsPath) {
            Copy-Item -LiteralPath $settingsPath -Destination $bset -Force
            $marker.baseline.settings = "fork-backup\settings.toml"
            $marker.baseline.settingsExisted = $true
        } else {
            $marker.baseline.settings = $null
            $marker.baseline.settingsExisted = $false
        }
    } else {
        $preForkSettings = $null
        foreach ($f in Get-SettingsBackupFiles) {
            try {
                if (([System.IO.File]::ReadAllText($f)) -notmatch "hg_capture_visible") { $preForkSettings = $f; break }
            } catch { }
        }
        if ($preForkSettings) {
            Copy-Item -LiteralPath $preForkSettings -Destination $bset -Force
            $marker.baseline.settings = "fork-backup\settings.toml"
            $marker.baseline.settingsExisted = $true
        } else {
            # no pre-fork settings backup: leave the settings file alone on uninstall
            $marker.baseline.settings = $null
            $marker.baseline.settingsExisted = $true
        }
    }

    # the root launcher (Velopack's execution stub of the pre-fork version)
    $rootLauncher = Join-Path $InstallRoot "rustyfiles.exe"
    $blauncher = Join-Path $backupRoot "rustyfiles.exe"
    $gotLauncher = $false
    if ($sourceKind -eq "existing-install" -and (Test-VelopackStub $rootLauncher)) {
        Copy-Item -LiteralPath $rootLauncher -Destination $blauncher -Force
        $gotLauncher = $true
    } else {
        $stub = Get-OfficialStub $marker.baseline.version
        if ($stub) { Copy-Item -LiteralPath $stub -Destination $blauncher -Force; $gotLauncher = $true }
    }
    if ($gotLauncher) {
        $marker.baseline.launcher = "fork-backup\rustyfiles.exe"
    } else {
        $marker.baseline.launcher = $null
        "WARN: no official launcher stub for version $($marker.baseline.version) was found; the root launcher will be left as it is on uninstall"
    }

    # the administrator helper that came with the pre-fork app
    $srcHelper = Join-Path $bcur "rustyfiles-elevated.exe"
    if (Test-Path -LiteralPath $srcHelper) {
        Copy-Item -LiteralPath $srcHelper -Destination (Join-Path $backupRoot "rustyfiles-elevated.exe") -Force
        $marker.baseline.helper = "fork-backup\rustyfiles-elevated.exe"
    } else {
        $marker.baseline.helper = $null
    }

    $marker.baseline.capturedAt = (Get-Date -Format "yyyy-MM-ddTHH:mm:ss")
    $marker.baseline.source = $sourceKind
    $marker.cleanup.settingsBackups = @($cleanupSettings)
    "pre-fork baseline saved to $backupRoot (version $($marker.baseline.version), source: $sourceKind)"
}

# ---------------------------------------------------------------------------------------------------
# install
# ---------------------------------------------------------------------------------------------------

Stop-Rustyfiles

$cur = Join-Path $InstallRoot "current"
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null

$markerPath = Join-Path $InstallRoot "fork-install.json"
$marker = $null
$existing = Read-JsonFile $markerPath
if ($existing -and $existing.baseline -and ([string]$existing.baseline.kind -eq "backup" -or [string]$existing.baseline.kind -eq "none")) {
    # Keep the original baseline across fork re-installs (an uninstall still goes back to before the fork).
    $marker = $existing
    $marker.forkVersion = $Version
    $marker.installedAt = (Get-Date -Format "yyyy-MM-ddTHH:mm:ss")
    $marker.installRoot = $InstallRoot
    "keeping the pre-fork baseline recorded in fork-install.json (version $($marker.baseline.version))"
} else {
    $marker = New-Marker
    Initialize-Baseline -marker $marker -cur $cur
    Write-Marker $markerPath $marker
}

# Keep a full copy of the previous install (assets and all), then overwrite in place.
if (Test-Path -LiteralPath $cur) {
    if (Get-ChildItem -LiteralPath $cur -Force) {
        $bak = Join-Path $InstallRoot ("current-backup-" + $stamp)
        Copy-Item -LiteralPath $cur -Destination $bak -Recurse -Force
        "previous install backed up to $bak"
    }
}
New-Item -ItemType Directory -Path $cur -Force | Out-Null

# The launcher or shell guard may restart a process while we copy: retry after stopping them again.
function Copy-WithRetry {
    param([string]$From, [string]$To)
    for ($i = 0; $i -lt 8; $i++) {
        try {
            Copy-Item -LiteralPath $From -Destination $To -Force -ErrorAction Stop
            return
        } catch {
            if ($i -eq 7) { throw }
            Stop-Rustyfiles
            Start-Sleep -Milliseconds 400
        }
    }
}

foreach ($f in $appFiles) {
    Copy-WithRetry (Join-Path $BuildDir $f) (Join-Path $cur $f)
}

# The launcher at the install root (replaces Velopack's stub; same name and job).
Copy-WithRetry (Join-Path $BuildDir "rustyfiles-launcher.exe") (Join-Path $InstallRoot "rustyfiles.exe")

# sq.version of this build, newer than the packaged release so Velopack does not think it is stale.
# (The authors line is built from code points: Windows PowerShell 5.1 misreads UTF-8 scripts without a BOM.)
$authors = ([string][char]0xD6) + "zer G" + ([string][char]0xFC) + "zel"
$sq = @"
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2010/07/nuspec.xsd">
<metadata>
<id>rustyfiles</id>
<title>rustyfiles</title>
<description>rustyfiles</description>
<authors>$authors</authors>
<version>$Version</version>
<channel>win</channel>
<mainExe>rustyfiles.exe</mainExe>
<os>win</os>
<rid>win</rid>
<shortcutLocations>Desktop,StartMenuRoot</shortcutLocations>
<shortcutAumid>velopack.rustyfiles</shortcutAumid>
<splashProgressColor>#ff6a1a</splashProgressColor>
</metadata>
</package>
"@
Write-Utf8NoBom (Join-Path $cur "sq.version") $sq
$license = ""
foreach ($l in @((Join-Path $repoRoot "LICENSE"), (Join-Path $PSScriptRoot "LICENSE"), (Join-Path $PSScriptRoot "payload\LICENSE"), (Join-Path $PSScriptRoot "..\..\LICENSE"))) {
    if ($l -and (Test-Path -LiteralPath $l)) { $license = $l; break }
}
if ($license) { Copy-Item -LiteralPath $license -Destination (Join-Path $cur "LICENSE") -Force }

# The elevated helper lives in Program Files (scheduled task "rustyfiles helper ..."): keep it in step.
if (-not $SkipHelper) {
    $helperDir = Split-Path -Parent $HelperPath
    if (Test-Path -LiteralPath $helperDir) {
        try {
            Get-Process rustyfiles-elevated -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 300
            Copy-WithRetry (Join-Path $BuildDir "rustyfiles-elevated.exe") $HelperPath
            "updated elevated helper in $helperDir"
        } catch {
            "WARN: could not update the elevated helper (run PowerShell as administrator to update it): $($_.Exception.Message)"
        }
    }
}

# The uninstaller the in-app button (Settings -> About) runs, and that also works on its own.
$uninstallerSource = Join-Path $PSScriptRoot "uninstall-fork.ps1"
if (Test-Path -LiteralPath $uninstallerSource) {
    Copy-WithRetry $uninstallerSource (Join-Path $InstallRoot "uninstall-fork.ps1")
    "uninstaller copied to $(Join-Path $InstallRoot 'uninstall-fork.ps1')"
} else {
    "WARN: uninstall-fork.ps1 was not found next to install-fork.ps1; the in-app uninstall button will not show"
}

# Settings: update a boolean in the ROOT table only. Appending a key at the end of the file can land
# it inside the last [section] (for example [menu]), where the app never reads it.
function Set-TomlRootBool {
    param([string]$Text, [string]$Key, [bool]$Value)
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $line = "$Key = $($Value.ToString().ToLower())"
    $esc = [regex]::Escape($Key)
    $head = [regex]::Match($Text, '(?m)^[ \t]*\[')
    if ($head.Success) {
        $root = $Text.Substring(0, $head.Index)
        $rest = $Text.Substring($head.Index)
    } else {
        $root = $Text
        $rest = ""
    }
    # Drop any copy that an earlier run wrongly placed inside a table (it lands under the last [section]).
    $rest = [regex]::Replace($rest, "(?m)^[ \t]*$esc[ \t]*=[^\r\n]*(?:\r?\n|$)", "")
    # Replace the value of an existing root key (whatever it was), or add the key at the end of the root table.
    if ([regex]::IsMatch($root, "(?m)^[ \t]*$esc[ \t]*=")) {
        $root = [regex]::Replace($root, "(?m)^[ \t]*$esc[ \t]*=[^\r\n]*", { param($m) $line })
    } else {
        if ($root.Length -gt 0 -and -not $root.EndsWith("`n")) { $root += $nl }
        $root += $line + $nl
    }
    return $root + $rest
}

$settingsDir = Join-Path $env:APPDATA "rustyfiles"
$settingsPath = Join-Path $settingsDir "settings.toml"
$settingsBackupName = "settings.toml.bak-$stamp"
if (Test-Path -LiteralPath $settingsPath) {
    $settingsBackupPath = Join-Path $settingsDir $settingsBackupName
    Copy-Item -LiteralPath $settingsPath -Destination $settingsBackupPath -Force
    $txt = [System.IO.File]::ReadAllText($settingsPath)
} else {
    New-Item -ItemType Directory -Path $settingsDir -Force | Out-Null
    $settingsBackupName = $null
    $txt = ""
}
$txt = Set-TomlRootBool -Text $txt -Key "auto_update" -Value $false
if (-not $NoLiveWallpaper) {
    $txt = Set-TomlRootBool -Text $txt -Key "desktop_live_wallpaper" -Value $true
    $txt = Set-TomlRootBool -Text $txt -Key "live_wallpaper_offered" -Value $true
}
if (-not $NoCaptureVisible) {
    $txt = Set-TomlRootBool -Text $txt -Key "hg_capture_visible" -Value $true
}
Write-Utf8NoBom $settingsPath $txt
if ($settingsBackupName) { "settings updated (backup: $settingsBackupName):" } else { "settings created:" }

# Record the backup made above so uninstalling removes it, and store the fork version.
if ($settingsBackupName) {
    $cleanup = @($marker.cleanup.settingsBackups | Where-Object { $_ })
    $backupFull = [System.IO.Path]::GetFullPath((Join-Path $settingsDir $settingsBackupName))
    if ($cleanup -notcontains $backupFull) { $cleanup += $backupFull }
    $marker.cleanup.settingsBackups = @($cleanup)
}
$entries = @($marker.backups | Where-Object { $_ })
$entry = [ordered]@{ at = (Get-Date -Format "yyyy-MM-ddTHH:mm:ss"); current = if (Test-Path -LiteralPath (Join-Path $InstallRoot ("current-backup-" + $stamp))) { "current-backup-$stamp" } else { $null }; settings = $settingsBackupName }
$entries += $entry
$marker.backups = @($entries)
$marker.forkVersion = $Version
$marker.installRoot = $InstallRoot
Write-Marker $markerPath $marker

# Show the root table values (before the first [section]).
$firstTable = [regex]::Match($txt, '(?m)^[ \t]*\[')
$rootOnly = if ($firstTable.Success) { $txt.Substring(0, $firstTable.Index) } else { $txt }
[regex]::Matches($rootOnly, '(?m)^(auto_update|desktop_live_wallpaper|live_wallpaper_offered|hg_capture_visible)[ \t]*=.*$') |
    ForEach-Object { "  " + $_.Value }

"--- current ---"
Get-ChildItem -LiteralPath $cur | Select-Object Name, Length | Format-Table -AutoSize
"installed version $Version to $cur"
