# Installs a locally built rustyfiles fork (Arabic + RTL, HyperGlass visible in screen sharing)
# over an existing Velopack install, so the existing shortcuts, HKCU Run entry and scheduled tasks
# keep working.
#
# What it does:
#   1. stops the running rustyfiles processes,
#   2. backs up the current install folder and settings.toml,
#   3. overwrites the app binaries in %LOCALAPPDATA%\rustyfiles\current and the root launcher,
#   4. writes sq.version with the workspace version from Cargo.toml,
#   5. updates the administrator helper in C:\Program Files\rustyfiles-helper when present,
#   6. sets auto_update = false, desktop_live_wallpaper = true, live_wallpaper_offered = true and
#      hg_capture_visible = true (HyperGlass stays visible in Discord, OBS, Zoom and screenshots)
#      in the root table of %APPDATA%\rustyfiles\settings.toml.
#
# Usage (from the repository root, PowerShell):
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1 -BuildDir D:\build\target\release
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1 -NoLiveWallpaper
#   powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1 -NoCaptureVisible
param(
    [string]$BuildDir = (Join-Path $PSScriptRoot "..\..\target\release"),
    [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA "rustyfiles"),
    [switch]$SkipHelper,
    [switch]$NoLiveWallpaper,
    [switch]$NoCaptureVisible
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
if (-not (Test-Path $BuildDir) -and (Test-Path (Join-Path $PSScriptRoot "payload"))) {
    # Release archive layout: install-fork.ps1 sits next to payload/ with the built binaries.
    $BuildDir = Join-Path $PSScriptRoot "payload"
}
if (-not (Test-Path $BuildDir)) { throw "build folder not found: $BuildDir (build the fork first, or pass -BuildDir; see FORK.md)" }
$BuildDir = (Resolve-Path $BuildDir).Path

$appFiles = @(
    "rustyfiles.exe",
    "directlook.exe",
    "rustyfiles-shellguard.exe",
    "rustyfiles-elevated.exe",
    "rustyfiles_dialog.dll"
)
foreach ($f in $appFiles + @("rustyfiles-launcher.exe")) {
    $src = Join-Path $BuildDir $f
    if (-not (Test-Path $src)) {
        throw "missing build output: $src`nBuild it with:`n  cargo build --release --locked -p rf-app -p rf-dialog -p rf-shellguard -p rf-elevate -p rf-launcher"
    }
}

# Version stamped into sq.version: the workspace version from Cargo.toml when available.
$version = "1.3.0"
$cargo = Join-Path $repoRoot "Cargo.toml"
if (Test-Path $cargo) {
    $m = Select-String -Path $cargo -Pattern '^\s*version\s*=\s*"([^"]+)"' | Select-Object -First 1
    if ($m -and $m.Matches.Count) { $version = $m.Matches[0].Groups[1].Value }
}

# Stops every rustyfiles process and waits until they are gone: the dock watchdog and the logon task can
# otherwise start one again in the middle of the copy.
function Stop-Rustyfiles {
    $names = 'rustyfiles', 'directlook', 'rustyfiles-shellguard', 'rustyfiles-elevated'
    for ($i = 0; $i -lt 24; $i++) {
        $running = Get-Process $names -ErrorAction SilentlyContinue
        if (-not $running) { return }
        $running | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 250
    }
}
Stop-Rustyfiles

$cur = Join-Path $InstallRoot "current"
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null

# Keep a full copy of the previous install (assets and all), then overwrite in place.
if (Test-Path $cur) {
    if (Get-ChildItem $cur -Force) {
        $bak = Join-Path $InstallRoot "current-backup-$stamp"
        Copy-Item $cur $bak -Recurse -Force
        "previous install backed up to $bak"
    }
}
New-Item -ItemType Directory -Path $cur -Force | Out-Null

# The launcher or shell guard may restart a process while we copy: retry after stopping them again.
function Copy-WithRetry {
    param([string]$From, [string]$To)
    for ($i = 0; $i -lt 8; $i++) {
        try {
            Copy-Item $From $To -Force -ErrorAction Stop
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
$sq = @"
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2010/07/nuspec.xsd">
<metadata>
<id>rustyfiles</id>
<title>rustyfiles</title>
<description>rustyfiles</description>
<authors>Özer Güzel</authors>
<version>$version</version>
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
[System.IO.File]::WriteAllText((Join-Path $cur "sq.version"), $sq, (New-Object System.Text.UTF8Encoding($false)))
if (Test-Path (Join-Path $repoRoot "LICENSE")) {
    Copy-Item (Join-Path $repoRoot "LICENSE") (Join-Path $cur "LICENSE") -Force
} elseif (Test-Path (Join-Path $PSScriptRoot "LICENSE")) {
    Copy-Item (Join-Path $PSScriptRoot "LICENSE") (Join-Path $cur "LICENSE") -Force
}

# The elevated helper lives in Program Files (scheduled task "rustyfiles helper ..."): keep it in step.
if (-not $SkipHelper) {
    $helperDir = "C:\Program Files\rustyfiles-helper"
    if (Test-Path $helperDir) {
        try {
            Get-Process rustyfiles-elevated -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 300
            Copy-WithRetry (Join-Path $BuildDir "rustyfiles-elevated.exe") (Join-Path $helperDir "rustyfiles-elevated.exe")
            "updated elevated helper in $helperDir"
        } catch {
            "WARN: could not update the elevated helper (run PowerShell as administrator to update it): $($_.Exception.Message)"
        }
    }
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
if (Test-Path $settingsPath) {
    Copy-Item $settingsPath (Join-Path $settingsDir "settings.toml.bak-$stamp") -Force
    $txt = [System.IO.File]::ReadAllText($settingsPath)
} else {
    New-Item -ItemType Directory -Path $settingsDir -Force | Out-Null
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
[System.IO.File]::WriteAllText($settingsPath, $txt, (New-Object System.Text.UTF8Encoding($false)))
"settings updated (backup: settings.toml.bak-$stamp):"
# Show the root table values (before the first [section]).
$firstTable = [regex]::Match($txt, '(?m)^[ \t]*\[')
$rootOnly = if ($firstTable.Success) { $txt.Substring(0, $firstTable.Index) } else { $txt }
[regex]::Matches($rootOnly, '(?m)^(auto_update|desktop_live_wallpaper|live_wallpaper_offered|hg_capture_visible)[ \t]*=.*$') |
    ForEach-Object { "  " + $_.Value }

"--- current ---"
Get-ChildItem $cur | Select-Object Name, Length | Format-Table -AutoSize
"installed version $version to $cur"
