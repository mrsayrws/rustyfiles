<#
    uninstall-fork.ps1 - removes the rustyfiles fork and puts the machine back the way it was before the fork.

    Started by the app's Settings -> About -> "Uninstall fork..." button, or by hand:

        powershell -NoProfile -ExecutionPolicy Bypass -File uninstall-fork.ps1
        powershell -NoProfile -ExecutionPolicy Bypass -File uninstall-fork.ps1 -InstallRoot D:\scratch\rustyfiles -NoRestart -NoUi

    With a pre-fork backup (fork-backup\ + fork-install.json written by install-fork.ps1 or the fork Setup):
      * stops rustyfiles,
      * puts the pre-fork current\ folder back, the root launcher (rustyfiles.exe), the administrator helper in
        C:\Program Files\rustyfiles-helper (Windows asks for administrator permission if it has to be written) and
        the exact pre-fork settings.toml,
      * removes the fork's own files and backups (fork-backup, fork-install.json, current-backup-*, the settings
        backups the installers made, the baseline kept outside the install folder by the fork Setup),
      * starts the restored app again (unless -NoRestart).

    Without a pre-fork backup (a fresh fork Setup install, or an old fork install with no usable backup): removes the
    app with Velopack's own uninstaller (Update.exe uninstall --silent).

    Old fork installs made before fork-install.json existed are migrated on the spot: the newest current-backup-*
    that carries no fork marker is the pre-fork current\, the newest settings.toml.bak-* without hg_capture_visible is
    the pre-fork settings, the official Velopack launcher stub of that version is the pre-fork root launcher and the
    backup's rustyfiles-elevated.exe is the pre-fork administrator helper.
#>
param(
    [string]$InstallRoot = "",
    [switch]$NoRestart,
    [switch]$NoUi,
    [switch]$NoProcessStop
)

$ErrorActionPreference = "Stop"

$script:LogPath = Join-Path $env:TEMP "rustyfiles-uninstall-fork.log"
try { Set-Content -LiteralPath $script:LogPath -Value ("--- uninstall-fork " + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + " ---") -Encoding UTF8 } catch { }

function Say {
    param([string]$Message)
    Write-Host $Message
    try { Add-Content -LiteralPath $script:LogPath -Value ("[" + (Get-Date -Format "HH:mm:ss") + "] " + $Message) -Encoding UTF8 } catch { }
}

function Show-Box {
    param([string]$Message, [string]$Icon = "Information")
    if ($NoUi) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $kind = [System.Windows.Forms.MessageBoxIcon]::Information
        if ($Icon -eq "Error") { $kind = [System.Windows.Forms.MessageBoxIcon]::Error }
        [System.Windows.Forms.MessageBox]::Show($Message, "rustyfiles fork uninstall", [System.Windows.Forms.MessageBoxButtons]::OK, $kind) | Out-Null
    } catch { }
}

function Show-Problem {
    param([string]$Message)
    Say ("ERROR: " + $Message)
    Show-Box $Message "Error"
}

function Show-Note {
    param([string]$Message)
    Say $Message
    Show-Box $Message "Information"
}

function Quote-PS {
    param([string]$Text)
    return "'" + $Text.Replace("'", "''") + "'"
}

# --- where is the install? (decided before the script moves itself out of the install folder) ---
if ([string]::IsNullOrWhiteSpace($InstallRoot)) {
    $here = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "" }
    $detected = ""
    if ($here) {
        $parent = Split-Path -Parent $here
        if (((Split-Path -Leaf $here) -ieq "current") -and $parent -and (Test-Path -LiteralPath (Join-Path $parent "Update.exe"))) {
            $detected = $parent
        } elseif ((Test-Path -LiteralPath (Join-Path $here "Update.exe")) -or (Test-Path -LiteralPath (Join-Path $here "current")) -or (Test-Path -LiteralPath (Join-Path $here "fork-install.json"))) {
            $detected = $here
        }
    }
    if ($detected) { $InstallRoot = $detected } else { $InstallRoot = Join-Path $env:LOCALAPPDATA "rustyfiles" }
}
$InstallRoot = [System.IO.Path]::GetFullPath($InstallRoot)

# The app starts this script from inside the install folder and quits. A script that lives in the folder it is about
# to replace or delete is fragile (Update.exe removes the folder contents), so run a copy from %TEMP% and wait for it.
if ($PSCommandPath -and -not $env:RF_FORK_UNINSTALL_RELOCATED) {
    $selfFull = [System.IO.Path]::GetFullPath($PSCommandPath)
    $rootPrefix = $InstallRoot.TrimEnd('\') + '\'
    if ($selfFull.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        $copy = Join-Path $env:TEMP ("rustyfiles-uninstall-fork-" + [guid]::NewGuid().ToString("N") + ".ps1")
        Copy-Item -LiteralPath $selfFull -Destination $copy -Force
        $env:RF_FORK_UNINSTALL_RELOCATED = "1"
        $relay = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $copy, "-InstallRoot", $InstallRoot)
        if ($NoRestart) { $relay += "-NoRestart" }
        if ($NoUi) { $relay += "-NoUi" }
        if ($NoProcessStop) { $relay += "-NoProcessStop" }
        & powershell.exe @relay
        $relayCode = $LASTEXITCODE
        Remove-Item -LiteralPath $copy -Force -ErrorAction SilentlyContinue
        exit $relayCode
    }
}

Say ("install folder: " + $InstallRoot)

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

function Resolve-UnderRoot {
    param([string]$Root, [string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return (Join-Path $Root $Path)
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
                Say ("downloading official portable zip for the launcher stub: " + $url)
                $oldProgress = $ProgressPreference
                $ProgressPreference = 'SilentlyContinue'
                try {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 180
                    $downloaded = $true
                } catch {
                    Say ("WARN: could not download the official portable zip: " + $_.Exception.Message)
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
        Say ("WARN: launcher stub lookup failed: " + $_.Exception.Message)
    }
    return $null
}

function Get-SettingsBackupFiles {
    $settingsDir = Join-Path $env:APPDATA "rustyfiles"
    if (-not (Test-Path -LiteralPath $settingsDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $settingsDir -File -Filter "settings.toml.bak-*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object { $_.FullName })
}

# The pre-fork state of an install made before fork-install.json existed. Returns $null when there is no usable backup.
function Get-LegacyBaseline {
    param([string]$Root)
    $dirs = @(Get-ChildItem -LiteralPath $Root -Directory -Filter "current-backup-*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    $currentBak = $null
    foreach ($d in $dirs) {
        $exe = Join-Path $d.FullName "rustyfiles.exe"
        if ((Test-Path -LiteralPath $exe) -and -not (Test-ForkBinary $exe)) { $currentBak = $d.FullName; break }
    }
    if (-not $currentBak) { return $null }
    $settingsBak = $null
    foreach ($f in Get-SettingsBackupFiles) {
        try {
            $txt = [System.IO.File]::ReadAllText($f)
            if ($txt -notmatch "hg_capture_visible") { $settingsBak = $f; break }
        } catch { }
    }
    $version = Get-SqVersion (Join-Path $currentBak "sq.version")
    $stub = Get-OfficialStub $version
    $helper = Join-Path $currentBak "rustyfiles-elevated.exe"
    if (-not (Test-Path -LiteralPath $helper)) { $helper = $null }
    return @{
        Kind = "backup"
        Version = $version
        Current = $currentBak
        Launcher = $stub
        Helper = $helper
        Settings = $settingsBak
        SettingsExisted = [bool]$settingsBak
        HelperPath = "C:\Program Files\rustyfiles-helper\rustyfiles-elevated.exe"
        Legacy = $true
    }
}

function Remove-FileIfExists {
    param([string]$Path)
    if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
}

function Remove-SettingsBackup {
    param([string]$Path)
    if (-not $Path) { return }
    $settingsDir = [System.IO.Path]::GetFullPath((Join-Path $env:APPDATA "rustyfiles"))
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        $parent = [System.IO.Path]::GetDirectoryName($full)
        $leaf = [System.IO.Path]::GetFileName($full)
        if (($parent -ieq $settingsDir) -and ($leaf -like "settings.toml.bak-*") -and (Test-Path -LiteralPath $full -PathType Leaf)) {
            Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

# A baseline the fork Setup kept outside the install folder (%LOCALAPPDATA%\rustyfiles-fork-baseline\<stamp>).
function Remove-ExternalBaseline {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try {
        $extFull = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
        if ((Split-Path -Leaf (Split-Path -Parent $extFull)) -ine "rustyfiles-fork-baseline") { return }
        if ($extFull -ieq [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')) { return }
        if (Test-Path -LiteralPath $extFull -PathType Container) {
            Remove-Item -LiteralPath $extFull -Recurse -Force -ErrorAction SilentlyContinue
            Say ("external baseline folder removed: " + $extFull)
        }
    } catch { }
}

function Invoke-VelopackUninstall {
    param([string]$Root)
    $update = Join-Path $Root "Update.exe"
    if (-not (Test-Path -LiteralPath $update)) {
        throw "No pre-fork backup was found in $Root and Update.exe is missing, so the app cannot be removed automatically. Remove $Root and the rustyfiles shortcuts by hand."
    }
    Say "no pre-fork backup: removing the app with Velopack's own uninstaller"
    # (Update.exe is a GUI-subsystem program: Start-Process -Wait is what reliably waits for it to finish.)
    $argLine = 'uninstall --silent --rootDir "' + $Root + '"'
    $proc = Start-Process -FilePath $update -ArgumentList $argLine -WorkingDirectory $env:TEMP -WindowStyle Hidden -Wait -PassThru
    $code = $proc.ExitCode
    Say ("Update.exe uninstall exited with " + $code)
    if ($code -ne 0) { throw "Update.exe uninstall failed with exit code $code (see %LOCALAPPDATA%\velopack\velopack_rustyfiles.log)." }
}

# --- main ---
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$markerPath = Join-Path $InstallRoot "fork-install.json"
$marker = $null
if (Test-Path -LiteralPath $markerPath) {
    try { $marker = ([System.IO.File]::ReadAllText($markerPath) | ConvertFrom-Json) } catch { Say ("WARN: fork-install.json could not be read: " + $_.Exception.Message) }
}

$baseline = $null
$settingsBackups = @()
$externalDir = ""
$settingsExistedBefore = $null

if ($marker -and $marker.baseline) {
    $b = $marker.baseline
    $settingsBackups = @($marker.cleanup.settingsBackups | Where-Object { $_ })
    if ($marker.externalBaselineDir) { $externalDir = [string]$marker.externalBaselineDir }
    if ($null -ne $b.settingsExisted) { $settingsExistedBefore = [bool]$b.settingsExisted }
    if ([string]$b.kind -eq "backup") {
        $helperPath = "C:\Program Files\rustyfiles-helper\rustyfiles-elevated.exe"
        if ($b.helperPath) { $helperPath = [string]$b.helperPath }
        $baseline = @{
            Kind = "backup"
            Version = [string]$b.version
            Current = Resolve-UnderRoot $InstallRoot ([string]$b.current)
            Launcher = Resolve-UnderRoot $InstallRoot ([string]$b.launcher)
            Helper = Resolve-UnderRoot $InstallRoot ([string]$b.helper)
            Settings = Resolve-UnderRoot $InstallRoot ([string]$b.settings)
            SettingsExisted = if ($null -ne $b.settingsExisted) { [bool]$b.settingsExisted } else { $true }
            HelperPath = $helperPath
            Legacy = $false
            Update = Resolve-UnderRoot $InstallRoot ([string]$b.update)
            Packages = Resolve-UnderRoot $InstallRoot ([string]$b.packages)
            PackagesExisted = if ($null -ne $b.packagesExisted) { [bool]$b.packagesExisted } else { $true }
            UninstallKey = if ($b.uninstallKey) { [string]$b.uninstallKey } else { $null }
            UninstallKeyReg = Resolve-UnderRoot $InstallRoot ([string]$b.uninstallKeyReg)
            UninstallKeyExisted = if ($null -ne $b.uninstallKeyExisted) { [bool]$b.uninstallKeyExisted } else { $true }
        }
        Say ("pre-fork backup recorded in fork-install.json: version " + $baseline.Version + ", from " + $baseline.Current)
    } else {
        Say ("fork-install.json records no pre-fork backup (kind: " + [string]$b.kind + ")")
    }
} elseif (Test-Path -LiteralPath $InstallRoot) {
    $baseline = Get-LegacyBaseline $InstallRoot
    if ($baseline) {
        $settingsBackups = @(Get-SettingsBackupFiles)
        Say ("no fork-install.json; using the oldest pre-fork backup found: " + $baseline.Current)
    } else {
        Say "no fork-install.json and no pre-fork current-backup-* folder"
    }
} else {
    Say ("install folder does not exist: " + $InstallRoot)
}

$failed = $false
$failureMessage = ""
$warnings = @()

try {
    Stop-Rustyfiles

    if ($baseline -and $baseline.Kind -eq "backup") {
        $srcCurrent = $baseline.Current
        if (-not $srcCurrent -or -not (Test-Path -LiteralPath $srcCurrent -PathType Container)) {
            throw ("The pre-fork backup folder is missing: " + $srcCurrent + ". Nothing was changed.")
        }
        if (-not (Test-Path -LiteralPath (Join-Path $srcCurrent "rustyfiles.exe"))) {
            throw ("The pre-fork backup folder has no rustyfiles.exe: " + $srcCurrent + ". Nothing was changed.")
        }

        # 1. current\: move the fork's copy aside, copy the backup in, then drop the fork's copy.
        $cur = Join-Path $InstallRoot "current"
        $aside = Join-Path $InstallRoot ("current-fork-removed-" + $stamp)
        Say "restoring current\ from the pre-fork backup"
        if (Test-Path -LiteralPath $cur) {
            if (Test-Path -LiteralPath $aside) { Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue }
            Move-Item -LiteralPath $cur -Destination $aside -Force
        }
        try {
            Copy-Item -LiteralPath $srcCurrent -Destination $cur -Recurse -Force -ErrorAction Stop
            if (-not (Test-Path -LiteralPath (Join-Path $cur "rustyfiles.exe"))) { throw "the backup did not copy rustyfiles.exe" }
        } catch {
            Say ("restore of current failed: " + $_.Exception.Message)
            try { if (Test-Path -LiteralPath $cur) { Remove-Item -LiteralPath $cur -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
            try { if (Test-Path -LiteralPath $aside) { Move-Item -LiteralPath $aside -Destination $cur -Force -ErrorAction SilentlyContinue } } catch { }
            throw
        }
        if (Test-Path -LiteralPath $aside) { Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue }

        # 2. the root launcher (Velopack stub) of the restored version.
        if ($baseline.Launcher -and (Test-Path -LiteralPath $baseline.Launcher -PathType Leaf)) {
            Say "restoring the root launcher"
            $launcher = Join-Path $InstallRoot "rustyfiles.exe"
            $copied = $false
            for ($i = 0; $i -lt 8 -and -not $copied; $i++) {
                try { Copy-Item -LiteralPath $baseline.Launcher -Destination $launcher -Force -ErrorAction Stop; $copied = $true }
                catch { Stop-Rustyfiles; Start-Sleep -Milliseconds 400 }
            }
            if (-not $copied) { $warnings += "The root launcher (rustyfiles.exe) could not be replaced." }
        } else {
            $warnings += "No pre-fork root launcher backup was available; the launcher was left as it is."
        }

        # 3. the administrator helper in Program Files (needs administrator rights; ask once through Windows).
        if ($baseline.Helper -and (Test-Path -LiteralPath $baseline.Helper -PathType Leaf)) {
            $hp = $baseline.HelperPath
            $hdir = Split-Path -Parent $hp
            if (Test-Path -LiteralPath $hdir) {
                $needHelper = $true
                if (Test-Path -LiteralPath $hp) {
                    try {
                        $h1 = (Get-FileHash -LiteralPath $baseline.Helper -Algorithm SHA256).Hash
                        $h2 = (Get-FileHash -LiteralPath $hp -Algorithm SHA256).Hash
                        if ($h1 -eq $h2) { $needHelper = $false }
                    } catch { }
                }
                if ($needHelper) {
                    Say ("restoring the administrator helper in " + $hdir)
                    $done = $false
                    try {
                        Stop-Process -Name rustyfiles-elevated -Force -ErrorAction SilentlyContinue
                        Start-Sleep -Milliseconds 250
                        Copy-Item -LiteralPath $baseline.Helper -Destination $hp -Force -ErrorAction Stop
                        $done = $true
                        Say "administrator helper restored"
                    } catch {
                        Say ("direct copy of the helper failed (" + $_.Exception.Message + "); asking Windows for administrator permission")
                        try {
                            $code = "`$ErrorActionPreference='Stop'; Stop-Process -Name rustyfiles-elevated -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 300; Copy-Item -LiteralPath " + (Quote-PS $baseline.Helper) + " -Destination " + (Quote-PS $hp) + " -Force"
                            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
                            $elev = Start-Process -FilePath "powershell.exe" -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", $encoded)
                            if ($elev.ExitCode -eq 0) { $done = $true; Say "administrator helper restored (elevated)" }
                            else { Say ("elevated helper copy exited with " + $elev.ExitCode) }
                        } catch {
                            Say ("elevated helper copy failed: " + $_.Exception.Message)
                        }
                    }
                    if (-not $done) {
                        $warnings += "The administrator helper in $hdir could not be restored. Run uninstall-fork.ps1 as administrator to put the pre-fork helper back."
                    }
                } else {
                    Say "administrator helper already matches the pre-fork version"
                }
            }
        }

        # 4. the exact pre-fork settings.toml (or no settings.toml when there was none before the fork).
        $settingsPath = Join-Path $env:APPDATA "rustyfiles\settings.toml"
        if ($baseline.Settings -and (Test-Path -LiteralPath $baseline.Settings -PathType Leaf)) {
            Say "restoring the pre-fork settings.toml"
            New-Item -ItemType Directory -Path (Split-Path -Parent $settingsPath) -Force | Out-Null
            Copy-Item -LiteralPath $baseline.Settings -Destination $settingsPath -Force
        } elseif ($baseline.SettingsExisted -eq $false) {
            Remove-FileIfExists $settingsPath
        }

        # 4b. the update state (Update.exe, packages\) and the Windows uninstall entry, when the fork Setup recorded them.
        if ($baseline.Update -and (Test-Path -LiteralPath $baseline.Update -PathType Leaf)) {
            Say "restoring Update.exe"
            $updateDest = Join-Path $InstallRoot "Update.exe"
            $sameUpdate = $false
            if (Test-Path -LiteralPath $updateDest -PathType Leaf) {
                try {
                    if ((Get-FileHash -LiteralPath $baseline.Update -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $updateDest -Algorithm SHA256).Hash) { $sameUpdate = $true }
                } catch { }
            }
            if (-not $sameUpdate) {
                $copiedUpdate = $false
                for ($i = 0; $i -lt 8 -and -not $copiedUpdate; $i++) {
                    try { Copy-Item -LiteralPath $baseline.Update -Destination $updateDest -Force -ErrorAction Stop; $copiedUpdate = $true }
                    catch { Stop-Rustyfiles; Start-Sleep -Milliseconds 400 }
                }
                if (-not $copiedUpdate) { $warnings += "Update.exe could not be replaced with the pre-fork copy (it may be in use)." }
            }
        }
        $pkgDest = Join-Path $InstallRoot "packages"
        if ($baseline.Packages -and (Test-Path -LiteralPath $baseline.Packages -PathType Container)) {
            Say "restoring the packages folder"
            try {
                if (Test-Path -LiteralPath $pkgDest) { Remove-Item -LiteralPath $pkgDest -Recurse -Force -ErrorAction Stop }
                Copy-Item -LiteralPath $baseline.Packages -Destination $pkgDest -Recurse -Force -ErrorAction Stop
            } catch {
                $warnings += ("The packages folder could not be restored: " + $_.Exception.Message)
            }
        } elseif ($baseline.PackagesExisted -eq $false) {
            if (Test-Path -LiteralPath $pkgDest) {
                try { Remove-Item -LiteralPath $pkgDest -Recurse -Force -ErrorAction Stop } catch { }
            }
        }
        if ($baseline.UninstallKey) {
            Say "restoring the Windows uninstall entry"
            $regExe = Join-Path $env:SystemRoot "System32\reg.exe"
            try {
                if ($baseline.UninstallKeyExisted -eq $false) {
                    Start-Process -FilePath $regExe -ArgumentList ('delete "' + $baseline.UninstallKey + '" /f') -WindowStyle Hidden -Wait -PassThru | Out-Null
                } elseif ($baseline.UninstallKeyReg -and (Test-Path -LiteralPath $baseline.UninstallKeyReg -PathType Leaf)) {
                    Start-Process -FilePath $regExe -ArgumentList ('delete "' + $baseline.UninstallKey + '" /f') -WindowStyle Hidden -Wait -PassThru | Out-Null
                    $regProc = Start-Process -FilePath $regExe -ArgumentList ('import "' + $baseline.UninstallKeyReg + '"') -WindowStyle Hidden -Wait -PassThru
                    if ($regProc.ExitCode -ne 0) { $warnings += "The Windows uninstall entry could not be restored." }
                }
            } catch {
                $warnings += ("The Windows uninstall entry could not be restored: " + $_.Exception.Message)
            }
        }

        # 5. remove everything the fork added.
        Say "removing the fork's files and backups"
        Remove-FileIfExists $markerPath
        Remove-FileIfExists (Join-Path $InstallRoot "uninstall-fork.ps1")
        Remove-FileIfExists (Join-Path $cur "uninstall-fork.ps1")
        $forkBackup = Join-Path $InstallRoot "fork-backup"
        if (Test-Path -LiteralPath $forkBackup) { Remove-Item -LiteralPath $forkBackup -Recurse -Force -ErrorAction SilentlyContinue }
        Get-ChildItem -LiteralPath $InstallRoot -Directory -Filter "current-backup-*" -ErrorAction SilentlyContinue | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
        foreach ($f in $settingsBackups) { Remove-SettingsBackup $f }

        # 6. a baseline the fork Setup kept outside the install folder.
        Remove-ExternalBaseline $externalDir

        # 7. start the restored app again.
        if (-not $NoRestart) {
            $launcher = Join-Path $InstallRoot "rustyfiles.exe"
            $start = if (Test-Path -LiteralPath $launcher) { $launcher } else { Join-Path $cur "rustyfiles.exe" }
            if (Test-Path -LiteralPath $start) {
                try {
                    Start-Process -FilePath $start -WorkingDirectory (Split-Path -Parent $start) | Out-Null
                    Say ("restored app started: " + $start)
                } catch {
                    $warnings += "The restored app could not be started: $($_.Exception.Message)"
                }
            }
        }
        Say ("done; restored version " + $baseline.Version)
    } else {
        # No pre-fork state to restore: remove the app the way Velopack installations are removed.
        Invoke-VelopackUninstall -Root $InstallRoot
        if (Test-Path -LiteralPath $InstallRoot) {
            Remove-FileIfExists $markerPath
            Remove-FileIfExists (Join-Path $InstallRoot "uninstall-fork.ps1")
            $forkBackup = Join-Path $InstallRoot "fork-backup"
            if (Test-Path -LiteralPath $forkBackup) { Remove-Item -LiteralPath $forkBackup -Recurse -Force -ErrorAction SilentlyContinue }
        }
        Remove-ExternalBaseline $externalDir
        foreach ($f in $settingsBackups) { Remove-SettingsBackup $f }
        if ($marker -and $marker.baseline -and ([string]$marker.baseline.kind -eq "none") -and ($settingsExistedBefore -eq $false)) {
            # a fresh fork install made settings.toml; before the fork there was none
            $settingsPath = Join-Path $env:APPDATA "rustyfiles\settings.toml"
            if (Test-Path -LiteralPath $settingsPath -PathType Leaf) {
                Remove-Item -LiteralPath $settingsPath -Force -ErrorAction SilentlyContinue
                Say "settings.toml created by the fresh fork install removed (there was none before)"
            }
        }
        Say "the fork has been removed"
    }
} catch {
    $failed = $true
    $failureMessage = $_.Exception.Message
    Say ("FAILED: " + $failureMessage)
}

if ($failed) {
    Show-Problem ("Uninstalling the fork did not finish:" + [Environment]::NewLine + [Environment]::NewLine + $failureMessage + [Environment]::NewLine + [Environment]::NewLine + "Details were written to " + $script:LogPath)
    exit 1
}
if ($warnings.Count -gt 0) {
    Show-Note ("The fork was removed, with these notes:" + [Environment]::NewLine + [Environment]::NewLine + ($warnings -join ([Environment]::NewLine + [Environment]::NewLine)))
}
exit 0
