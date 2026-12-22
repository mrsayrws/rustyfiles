<#
    fork-setup.ps1 - runs around Velopack's Setup (rustyfiles-win-Setup.exe) for the fork installer
    (rustyfiles-fork-Setup.exe). Velopack's Setup wipes a non-empty install folder (it renames it away and deletes it),
    which would destroy the fork's pre-fork backup and the app's data that lives in the install folder (index, caches,
    dialog copy, logs). This script:

      1. stops rustyfiles and moves the existing install folder aside (a rename, same drive),
      2. works out the exact pre-fork state before Setup runs:
           - fork-install.json already there: keep the baseline it records,
           - a stock (upstream) install: current\, the root launcher, settings.toml, the administrator helper, Update.exe,
             packages\ and the Windows "Apps & features" entry as they are now,
           - an old fork install without fork-install.json: migrate the pre-fork backup it left (newest
             current-backup-* without the fork marker, newest settings.toml.bak-* without hg_capture_visible, the
             official Velopack launcher stub of that version, the helper from the backup) plus Update.exe, packages\
             and the uninstall entry from the old folder,
           - nothing installed: no pre-fork backup,
      3. copies that baseline to %LOCALAPPDATA%\rustyfiles-fork-baseline\<stamp>\ (outside the install folder),
      4. runs the inner Velopack Setup silently (-s --installto <install folder>) into the now empty/absent folder,
         showing a small progress window,
      5. moves the app's data folders (index, thumbcache, wallcache, dialog, logs, ...) back from the old folder and
         drops the rest of the old folder (old binaries, old current-backup-* copies),
      6. writes <install folder>\fork-install.json pointing at the baseline, keeps uninstall-fork.ps1 in current\,
         applies the fork defaults for a fresh install (auto_update = false, hg_capture_visible = true,
         desktop_live_wallpaper = true, live_wallpaper_offered = true; a stock install only gets hg_capture_visible = true
         when the setting is missing), updates the administrator helper when it can, and starts the app (unless
         -NoStart).

    The in-app "Uninstall fork..." button (uninstall-fork.ps1) reads fork-install.json: with a baseline it restores the
    pre-fork install exactly (current\, launcher, helper, settings.toml, Update.exe, packages\, uninstall entry) and
    deletes the external baseline folder; without one (fresh install) it removes the app with Velopack's own uninstaller.

    Called by rustyfiles-fork-Setup.exe; can also be run by hand:
        powershell -NoProfile -ExecutionPolicy Bypass -File fork-setup.ps1 -InnerSetup path\to\rustyfiles-win-Setup.exe
#>
param(
    [Parameter(Mandatory = $true)][string]$InnerSetup,
    [string]$InstallRoot = "",
    [string]$UninstallerPath = "",
    [string]$Version = "",
    [string]$HelperPath = "C:\Program Files\rustyfiles-helper\rustyfiles-elevated.exe",
    [string]$AppId = "rustyfiles",
    [switch]$NoStart,
    [switch]$NoUi,
    [switch]$NoProcessStop,
    [switch]$SkipHelper
)

$ErrorActionPreference = "Stop"

$script:LogPath = Join-Path $env:TEMP "rustyfiles-fork-setup.log"
try { Set-Content -LiteralPath $script:LogPath -Value ("--- fork-setup " + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + " ---") -Encoding UTF8 } catch { }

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
        [System.Windows.Forms.MessageBox]::Show($Message, "rustyfiles fork Setup", [System.Windows.Forms.MessageBoxButtons]::OK, $kind) | Out-Null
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

function New-ProgressForm {
    param([string]$Message)
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object System.Windows.Forms.Form
    $form.Text = "rustyfiles fork Setup"
    $form.ClientSize = New-Object System.Drawing.Size(420, 104)
    $form.StartPosition = "CenterScreen"
    $form.FormBorderStyle = "FixedDialog"
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.ControlBox = $false
    $form.TopMost = $true
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Message
    $label.Dock = "Top"
    $label.Height = 58
    $label.TextAlign = "MiddleCenter"
    $bar = New-Object System.Windows.Forms.ProgressBar
    $bar.Style = "Marquee"
    $bar.Dock = "Bottom"
    $bar.Height = 20
    $form.Controls.Add($bar)
    $form.Controls.Add($label)
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()
    return $form
}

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

function Resolve-UnderRoot {
    param([string]$Root, [string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return (Join-Path $Root $Path)
}

function Has-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $false }
    return ($null -ne $Object.PSObject.Properties[$Name])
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
                Say ("downloading the official portable zip for the launcher stub: " + $url)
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

# Exports an HKCU uninstall key to a .reg file. Returns $true when the key existed and was exported.
function Export-UninstallKey {
    param([string]$Key, [string]$File)
    try {
        $dir = Split-Path -Parent $File
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $argLine = 'export "' + $Key + '" "' + $File + '" /y'
        $p = Start-Process -FilePath (Join-Path $env:SystemRoot "System32\reg.exe") -ArgumentList $argLine -WindowStyle Hidden -Wait -PassThru
        if ($p.ExitCode -eq 0 -and (Test-Path -LiteralPath $File -PathType Leaf)) { return $true }
    } catch { }
    if (Test-Path -LiteralPath $File) { Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue }
    return $false
}

# Boolean in the ROOT table of settings.toml only (appending at the end can land inside the last [section]).
function Set-TomlRootBool {
    param([string]$Text, [string]$Key, [bool]$Value)
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } elseif ($Text.Length -gt 0) { "`n" } else { "`r`n" }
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
    $rest = [regex]::Replace($rest, "(?m)^[ \t]*$esc[ \t]*=[^\r\n]*(?:\r?\n|$)", "")
    if ([regex]::IsMatch($root, "(?m)^[ \t]*$esc[ \t]*=")) {
        $root = [regex]::Replace($root, "(?m)^[ \t]*$esc[ \t]*=[^\r\n]*", { param($m) $line })
    } else {
        if ($root.Length -gt 0 -and -not $root.EndsWith("`n")) { $root += $nl }
        $root += $line + $nl
    }
    return $root + $rest
}

function Test-TomlRootKey {
    param([string]$Text, [string]$Key)
    $head = [regex]::Match($Text, '(?m)^[ \t]*\[')
    $rootOnly = if ($head.Success) { $Text.Substring(0, $head.Index) } else { $Text }
    return [regex]::IsMatch($rootOnly, ('(?m)^[ \t]*' + [regex]::Escape($Key) + '[ \t]*='))
}

# --- main ---
$warnings = @()
$extRoot = ""
$createdExt = $false
$savedRoot = $null
$rootMoved = $false
$setupDone = $false
$form = $null
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$baseRoot = Join-Path $env:LOCALAPPDATA "rustyfiles-fork-baseline"
$uninstallKey = "HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\" + $AppId

try {
    if ([string]::IsNullOrWhiteSpace($InstallRoot)) { $InstallRoot = Join-Path $env:LOCALAPPDATA "rustyfiles" }
    $InstallRoot = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $InnerSetup = [System.IO.Path]::GetFullPath($InnerSetup)
    if (-not (Test-Path -LiteralPath $InnerSetup)) { throw "the inner Setup was not found: $InnerSetup" }

    $settingsDir = Join-Path $env:APPDATA "rustyfiles"
    $settingsPath = Join-Path $settingsDir "settings.toml"
    $markerPath = Join-Path $InstallRoot "fork-install.json"

    Say ("install folder: " + $InstallRoot)
    Stop-Rustyfiles

    # the existing marker has to be read before the folder is moved aside
    $existing = Read-JsonFile $markerPath

    # --- 1. move the existing install folder out of Setup's way (Setup wipes a non-empty install folder) ---
    $hadRoot = Test-Path -LiteralPath $InstallRoot -PathType Container
    $rootNonEmpty = $false
    if ($hadRoot) { $rootNonEmpty = [bool](Get-ChildItem -LiteralPath $InstallRoot -Force -ErrorAction SilentlyContinue | Select-Object -First 1) }
    if ($rootNonEmpty) {
        $savedRoot = $InstallRoot + ".fork-old-" + $stamp
        if (Test-Path -LiteralPath $savedRoot) { $savedRoot = $InstallRoot + ".fork-old-" + $stamp + "-" + [guid]::NewGuid().ToString("N").Substring(0, 6) }
        Move-Item -LiteralPath $InstallRoot -Destination $savedRoot -Force -ErrorAction Stop
        $rootMoved = $true
        Say ("existing install folder moved aside: " + $savedRoot)
    }
    $scanRoot = if ($rootMoved) { $savedRoot } else { $InstallRoot }

    # --- 2. work out the pre-fork state ---
    $baseline = @{
        Kind = "none"; Current = $null; Launcher = $null; Helper = $null; Settings = $null
        SettingsExisted = $true; Version = ""; Source = ""; CleanupSettings = @()
        ApplyForkDefaults = $false; EnsureCaptureDefault = $false
        Update = $null; Packages = $null; PackagesExisted = $true
        UninstallKeyReg = $null; UninstallKeyExisted = $true
    }
    $carryCleanup = @()
    $registryKnown = $false
    $resolved = $false

    if ($existing -and $existing.baseline -and ([string]$existing.baseline.kind -eq "backup" -or [string]$existing.baseline.kind -eq "none")) {
        $b = $existing.baseline
        $carryCleanup = @($existing.cleanup.settingsBackups | Where-Object { $_ })
        if (Has-Prop $b "version") { $baseline.Version = [string]$b.version }
        if (Has-Prop $b "settingsExisted" -and $null -ne $b.settingsExisted) { $baseline.SettingsExisted = [bool]$b.settingsExisted }
        if ([string]$b.kind -eq "none") {
            $baseline.Kind = "none"
            $baseline.Source = "previous-install-without-backup"
            $baseline.SettingsExisted = $true
            $baseline.EnsureCaptureDefault = $true
            $baseline.ApplyForkDefaults = -not (Test-Path -LiteralPath $settingsPath)
            $resolved = $true
            Say "existing fork-install.json records no pre-fork backup; the new install keeps it that way"
        } else {
            $srcCurrent = Resolve-UnderRoot $scanRoot ([string]$b.current)
            if ($srcCurrent -and (Test-Path -LiteralPath (Join-Path $srcCurrent "rustyfiles.exe") -PathType Leaf)) {
                $baseline.Kind = "backup"
                $baseline.Current = $srcCurrent
                if (Has-Prop $b "launcher") { $baseline.Launcher = Resolve-UnderRoot $scanRoot ([string]$b.launcher) }
                if (Has-Prop $b "helper") { $baseline.Helper = Resolve-UnderRoot $scanRoot ([string]$b.helper) }
                if (Has-Prop $b "settings") { $baseline.Settings = Resolve-UnderRoot $scanRoot ([string]$b.settings) }
                if (Has-Prop $b "update") { $baseline.Update = Resolve-UnderRoot $scanRoot ([string]$b.update) }
                if (Has-Prop $b "packages") { $baseline.Packages = Resolve-UnderRoot $scanRoot ([string]$b.packages) }
                if ((Has-Prop $b "packagesExisted") -and $null -ne $b.packagesExisted) { $baseline.PackagesExisted = [bool]$b.packagesExisted }
                $baseline.Source = if (Has-Prop $b "source") { [string]$b.source } else { "" }
                if (-not $baseline.Source) { $baseline.Source = "previous-fork-install" }
                $baseline.EnsureCaptureDefault = ($baseline.Source -eq "existing-install" -or $baseline.Source -eq "previous-install-without-backup")
                if (Has-Prop $b "uninstallKeyReg") { $baseline.UninstallKeyReg = Resolve-UnderRoot $scanRoot ([string]$b.uninstallKeyReg) }
                if ((Has-Prop $b "uninstallKeyExisted") -and $null -ne $b.uninstallKeyExisted) {
                    $baseline.UninstallKeyExisted = [bool]$b.uninstallKeyExisted
                    $registryKnown = $true
                }
                $resolved = $true
                Say ("existing fork-install.json: keeping the pre-fork baseline (version " + $baseline.Version + ", " + $baseline.Source + ")")
            } else {
                Say "WARN: the backup recorded in fork-install.json is gone; looking for another pre-fork backup"
            }
        }
    }

    if (-not $resolved) {
        $curDir = Join-Path $scanRoot "current"
        $curExe = Join-Path $curDir "rustyfiles.exe"
        if (-not (Test-Path -LiteralPath $curExe -PathType Leaf)) {
            $baseline.Kind = "none"
            $baseline.Source = "empty-install"
            $settingsExists = Test-Path -LiteralPath $settingsPath -PathType Leaf
            $baseline.SettingsExisted = $settingsExists
            $baseline.ApplyForkDefaults = -not $settingsExists
            $baseline.EnsureCaptureDefault = $true
            Say "no existing install: this is a fresh install"
        } elseif (-not (Test-ForkBinary $curExe)) {
            # a stock (upstream) install: what is in the folder now is the state before the fork
            $baseline.Kind = "backup"
            $baseline.Current = $curDir
            $baseline.Source = "existing-install"
            $baseline.Version = [string](Get-SqVersion (Join-Path $curDir "sq.version"))
            if (-not $baseline.Version) { $baseline.Version = "unknown" }
            $rootLauncher = Join-Path $scanRoot "rustyfiles.exe"
            if (Test-VelopackStub $rootLauncher) {
                $baseline.Launcher = $rootLauncher
            } else {
                $baseline.Launcher = Get-OfficialStub $baseline.Version
            }
            $h = Join-Path $curDir "rustyfiles-elevated.exe"
            if (Test-Path -LiteralPath $HelperPath -PathType Leaf) {
                # the helper in Program Files is the one the user has now: keep its exact bytes
                $baseline.Helper = $HelperPath
            } elseif (Test-Path -LiteralPath $h -PathType Leaf) {
                $baseline.Helper = $h
            }
            if (Test-Path -LiteralPath $settingsPath -PathType Leaf) {
                $baseline.Settings = $settingsPath
                $baseline.SettingsExisted = $true
            } else {
                $baseline.Settings = $null
                $baseline.SettingsExisted = $false
                $baseline.ApplyForkDefaults = $true
            }
            $baseline.EnsureCaptureDefault = $true
            $u = Join-Path $scanRoot "Update.exe"
            if (Test-Path -LiteralPath $u -PathType Leaf) { $baseline.Update = $u }
            $pkg = Join-Path $scanRoot "packages"
            $baseline.PackagesExisted = [bool](Test-Path -LiteralPath $pkg -PathType Container)
            if ($baseline.PackagesExisted) { $baseline.Packages = $pkg }
            Say ("stock install found: keeping version " + $baseline.Version + " as the pre-fork baseline")
        } else {
            # an old fork install without fork-install.json
            $dirs = @(Get-ChildItem -LiteralPath $scanRoot -Directory -Filter "current-backup-*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
            $srcDir = $null
            foreach ($d in $dirs) {
                $exe = Join-Path $d.FullName "rustyfiles.exe"
                if ((Test-Path -LiteralPath $exe) -and -not (Test-ForkBinary $exe)) { $srcDir = $d.FullName; break }
            }
            $baseline.CleanupSettings = @(Get-SettingsBackupFiles)
            if (-not $srcDir) {
                $baseline.Kind = "none"
                $baseline.Source = "legacy-without-backup"
                $baseline.SettingsExisted = $true
                Say "WARN: old fork install without fork-install.json and without a pre-fork current-backup-*; uninstalling will remove the app"
            } else {
                $baseline.Kind = "backup"
                $baseline.Current = $srcDir
                $baseline.Source = "legacy-migration"
                $baseline.Version = [string](Get-SqVersion (Join-Path $srcDir "sq.version"))
                if (-not $baseline.Version) { $baseline.Version = "unknown" }
                $baseline.Launcher = Get-OfficialStub $baseline.Version
                $h = Join-Path $srcDir "rustyfiles-elevated.exe"
                if (Test-Path -LiteralPath $h -PathType Leaf) { $baseline.Helper = $h }
                $preForkSettings = $null
                foreach ($f in $baseline.CleanupSettings) {
                    try {
                        if (([System.IO.File]::ReadAllText($f)) -notmatch "hg_capture_visible") { $preForkSettings = $f; break }
                    } catch { }
                }
                if ($preForkSettings) { $baseline.Settings = $preForkSettings }
                $baseline.SettingsExisted = $true
                $u = Join-Path $scanRoot "Update.exe"
                if (Test-Path -LiteralPath $u -PathType Leaf) { $baseline.Update = $u }
                $pkg = Join-Path $scanRoot "packages"
                $baseline.PackagesExisted = [bool](Test-Path -LiteralPath $pkg -PathType Container)
                if ($baseline.PackagesExisted) { $baseline.Packages = $pkg }
                Say ("old fork install found: migrating the pre-fork backup " + $srcDir + " (version " + $baseline.Version + ")")
            }
        }
    }

    # files install-fork.ps1 never recorded (it did not touch Update.exe, packages\ or the registry): take them from the old folder
    if ($baseline.Kind -eq "backup" -and $rootMoved) {
        if (-not $baseline.Update -and (Test-Path -LiteralPath (Join-Path $savedRoot "Update.exe") -PathType Leaf)) { $baseline.Update = Join-Path $savedRoot "Update.exe" }
        if (-not $baseline.Packages -and (-not $registryKnown) -and (Test-Path -LiteralPath (Join-Path $savedRoot "packages") -PathType Container)) {
            $baseline.Packages = Join-Path $savedRoot "packages"
            $baseline.PackagesExisted = $true
        }
    }
    $registryExportNeeded = ($baseline.Kind -eq "backup") -and (-not $registryKnown) -and (-not $baseline.UninstallKeyReg)

    $cleanup = @($carryCleanup + @($baseline.CleanupSettings) | Where-Object { $_ })
    $uniqueCleanup = @()
    foreach ($c in $cleanup) { if ($uniqueCleanup -notcontains $c) { $uniqueCleanup += $c } }
    $baseline.CleanupSettings = $uniqueCleanup

    # --- 3. keep the baseline outside the install folder (Setup wipes the install folder) ---
    $haveLauncher = $false
    $haveHelper = $false
    $haveSettings = $false
    $haveUpdate = $false
    $havePackages = $false
    $haveReg = $false
    if ($baseline.Kind -eq "backup") {
        $extRoot = Join-Path $baseRoot ($stamp + "-" + [guid]::NewGuid().ToString("N").Substring(0, 6))
        New-Item -ItemType Directory -Path $extRoot -Force | Out-Null
        $createdExt = $true
        try {
            if (-not (Test-Path -LiteralPath (Join-Path $baseline.Current "rustyfiles.exe") -PathType Leaf)) { throw "the pre-fork backup has no rustyfiles.exe: $($baseline.Current)" }
            Copy-Item -LiteralPath $baseline.Current -Destination (Join-Path $extRoot "current") -Recurse -Force -ErrorAction Stop
            if ($baseline.Launcher -and (Test-Path -LiteralPath $baseline.Launcher -PathType Leaf)) {
                Copy-Item -LiteralPath $baseline.Launcher -Destination (Join-Path $extRoot "rustyfiles.exe") -Force -ErrorAction Stop
                $haveLauncher = $true
            }
            if ($baseline.Helper -and (Test-Path -LiteralPath $baseline.Helper -PathType Leaf)) {
                Copy-Item -LiteralPath $baseline.Helper -Destination (Join-Path $extRoot "rustyfiles-elevated.exe") -Force -ErrorAction Stop
                $haveHelper = $true
            }
            if ($baseline.Settings -and (Test-Path -LiteralPath $baseline.Settings -PathType Leaf)) {
                Copy-Item -LiteralPath $baseline.Settings -Destination (Join-Path $extRoot "settings.toml") -Force -ErrorAction Stop
                $haveSettings = $true
            }
            if ($baseline.Update -and (Test-Path -LiteralPath $baseline.Update -PathType Leaf)) {
                Copy-Item -LiteralPath $baseline.Update -Destination (Join-Path $extRoot "Update.exe") -Force -ErrorAction Stop
                $haveUpdate = $true
            }
            if ($baseline.Packages -and (Test-Path -LiteralPath $baseline.Packages -PathType Container)) {
                Copy-Item -LiteralPath $baseline.Packages -Destination (Join-Path $extRoot "packages") -Recurse -Force -ErrorAction Stop
                $havePackages = $true
            }
            if ($registryExportNeeded) {
                $regFile = Join-Path $extRoot "uninstall-key.reg"
                if (Export-UninstallKey $uninstallKey $regFile) {
                    $haveReg = $true
                    $baseline.UninstallKeyExisted = $true
                    $baseline.UninstallKeyReg = $regFile
                } else {
                    $baseline.UninstallKeyExisted = $false
                    $baseline.UninstallKeyReg = $null
                }
            } elseif ($baseline.UninstallKeyReg -and (Test-Path -LiteralPath $baseline.UninstallKeyReg -PathType Leaf)) {
                Copy-Item -LiteralPath $baseline.UninstallKeyReg -Destination (Join-Path $extRoot "uninstall-key.reg") -Force -ErrorAction Stop
                $haveReg = $true
                $baseline.UninstallKeyReg = Join-Path $extRoot "uninstall-key.reg"
            }
        } catch {
            throw ("could not keep the pre-fork backup before Setup: " + $_.Exception.Message)
        }
        Say ("pre-fork baseline saved outside the install folder: " + $extRoot + " (version " + $baseline.Version + ", " + $baseline.Source + ")")
    }

    # --- 4. run Velopack's Setup silently into the now empty/absent install folder ---
    $setupLog = Join-Path $env:TEMP "rustyfiles-fork-setup-inner.log"
    $setupArgs = '--silent --installto "' + $InstallRoot + '" --log "' + $setupLog + '"'
    Say ("running Velopack Setup: " + $InnerSetup + " " + $setupArgs)
    if (-not $NoUi) {
        try { $form = New-ProgressForm "Installing rustyfiles...`nThe window closes by itself." } catch { $form = $null }
    }
    $proc = Start-Process -FilePath $InnerSetup -ArgumentList $setupArgs -WindowStyle Hidden -PassThru
    while (-not $proc.HasExited) {
        if ($form) { try { [System.Windows.Forms.Application]::DoEvents() } catch { } }
        Start-Sleep -Milliseconds 100
    }
    if ($form) { try { $form.Close(); $form.Dispose() } catch { }; $form = $null }
    $setupCode = $proc.ExitCode
    Say ("Velopack Setup exited with " + $setupCode)
    if ($setupCode -ne 0) { throw ("Velopack Setup failed with exit code " + $setupCode + " (log: " + $setupLog + "). The previous install was left as it was.") }
    if (-not (Test-Path -LiteralPath $InstallRoot -PathType Container)) { throw ("Velopack Setup reported success but " + $InstallRoot + " does not exist.") }
    $setupDone = $true

    # --- 5. move the app's own data from the old folder back (index, thumbcache, wallcache, dialog, logs, ...) ---
    if ($rootMoved) {
        $skipNames = @('current', 'packages', 'Update.exe', 'rustyfiles.exe', 'fork-install.json', 'fork-backup', 'uninstall-fork.ps1', ($AppId + '.exe'))
        $movedBack = 0
        Get-ChildItem -LiteralPath $savedRoot -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $name = $_.Name
            $skip = $false
            foreach ($s in $skipNames) { if ($name -ieq $s) { $skip = $true; break } }
            if (-not $skip -and ($name -like 'current-backup-*' -or $name -like 'current-fork-removed-*')) { $skip = $true }
            if ($skip) { return }
            $dest = Join-Path $InstallRoot $name
            if (Test-Path -LiteralPath $dest) {
                try { Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            }
            try {
                Move-Item -LiteralPath $_.FullName -Destination $dest -Force -ErrorAction Stop
                $movedBack++
            } catch {
                Say ("WARN: could not move " + $name + " back into the install folder: " + $_.Exception.Message)
                $warnings += ("The item '" + $name + "' from the old install folder could not be moved into the new install folder; it is still in " + $savedRoot + ".")
            }
        }
        Say ("app data moved back into the install folder: " + $movedBack + " item(s)")
        if ($warnings.Count -eq 0) {
            try { Remove-Item -LiteralPath $savedRoot -Recurse -Force -ErrorAction Stop; $savedRoot = $null }
            catch { Say ("WARN: the old install folder could not be removed: " + $_.Exception.Message) }
        } else {
            # keep the old folder when something could not be moved back
            $warnings += ("The rest of the old install folder was kept at " + $savedRoot + ".")
        }
    }

    # --- 6. record the baseline and finish the fork install ---
    $newCur = Join-Path $InstallRoot "current"
    $installedVersion = [string](Get-SqVersion (Join-Path $newCur "sq.version"))
    if (-not $installedVersion) { $installedVersion = $Version }
    if (-not $installedVersion) { $installedVersion = "unknown" }

    # the in-app uninstaller: the copy the wrapper extracted is the matching one, so it wins over the payload copy
    $curUninstaller = Join-Path $newCur "uninstall-fork.ps1"
    if ($UninstallerPath -and (Test-Path -LiteralPath $UninstallerPath -PathType Leaf)) {
        Copy-Item -LiteralPath $UninstallerPath -Destination $curUninstaller -Force
        Say "uninstaller written to current\uninstall-fork.ps1"
    } elseif (-not (Test-Path -LiteralPath $curUninstaller -PathType Leaf)) {
        $altUninstaller = Join-Path $PSScriptRoot "uninstall-fork.ps1"
        if (Test-Path -LiteralPath $altUninstaller -PathType Leaf) {
            Copy-Item -LiteralPath $altUninstaller -Destination $curUninstaller -Force
            Say "uninstaller copied to current\uninstall-fork.ps1"
        }
    }

    # settings.toml
    if ($baseline.ApplyForkDefaults) {
        $txt = ""
        if (Test-Path -LiteralPath $settingsPath) {
            $txt = [System.IO.File]::ReadAllText($settingsPath)
        } else {
            New-Item -ItemType Directory -Path $settingsDir -Force | Out-Null
        }
        $txt = Set-TomlRootBool -Text $txt -Key "auto_update" -Value $false
        $txt = Set-TomlRootBool -Text $txt -Key "desktop_live_wallpaper" -Value $true
        $txt = Set-TomlRootBool -Text $txt -Key "live_wallpaper_offered" -Value $true
        $txt = Set-TomlRootBool -Text $txt -Key "hg_capture_visible" -Value $true
        Write-Utf8NoBom $settingsPath $txt
        Say "fresh install: fork defaults written to settings.toml (auto_update = false, hg_capture_visible = true, desktop_live_wallpaper = true, live_wallpaper_offered = true)"
    } elseif ($baseline.EnsureCaptureDefault -and (Test-Path -LiteralPath $settingsPath -PathType Leaf)) {
        # stock install / existing settings: the fork adds hg_capture_visible; set it once when it is not there yet
        $txt = [System.IO.File]::ReadAllText($settingsPath)
        if (-not (Test-TomlRootKey $txt "hg_capture_visible")) {
            $txt = Set-TomlRootBool -Text $txt -Key "hg_capture_visible" -Value $true
            Write-Utf8NoBom $settingsPath $txt
            Say "hg_capture_visible = true added to settings.toml (screen shares stay visible with HyperGlass)"
        }
    }

    # the administrator helper in Program Files: update it when the folder is there and we are allowed to write
    $helperDir = Split-Path -Parent $HelperPath
    if (-not $SkipHelper -and (Test-Path -LiteralPath $helperDir -PathType Container)) {
        $newHelper = Join-Path $newCur "rustyfiles-elevated.exe"
        if (Test-Path -LiteralPath $newHelper -PathType Leaf) {
            $needHelper = $true
            if (Test-Path -LiteralPath $HelperPath -PathType Leaf) {
                try {
                    if ((Get-FileHash -LiteralPath $newHelper -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $HelperPath -Algorithm SHA256).Hash) { $needHelper = $false }
                } catch { }
            }
            if ($needHelper) {
                $done = $false
                try {
                    Stop-Process -Name rustyfiles-elevated -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 200
                    Copy-Item -LiteralPath $newHelper -Destination $HelperPath -Force -ErrorAction Stop
                    $done = $true
                } catch {
                    Say ("the administrator helper could not be updated without administrator rights: " + $_.Exception.Message)
                }
                if ($done) { Say "administrator helper updated" } else { $warnings += "The administrator helper in $helperDir was left at its previous version (updating it needs administrator rights)." }
            } else {
                Say "administrator helper already matches this build"
            }
        }
    }

    # fork-install.json: everything uninstall-fork.ps1 needs
    $marker = [ordered]@{
        schema = 1
        fork = "rustyfiles-fork"
        forkVersion = $installedVersion
        installedAt = (Get-Date -Format "yyyy-MM-ddTHH:mm:ss")
        installer = "rustyfiles-fork-Setup"
        installRoot = $InstallRoot
        baseline = [ordered]@{
            kind = $baseline.Kind
            version = [string]$baseline.Version
            current = $null
            launcher = $null
            helper = $null
            settings = $null
            settingsExisted = [bool]$baseline.SettingsExisted
            helperPath = $HelperPath
            capturedAt = (Get-Date -Format "yyyy-MM-ddTHH:mm:ss")
            source = [string]$baseline.Source
            update = $null
            packages = $null
            packagesExisted = [bool]$baseline.PackagesExisted
            uninstallKey = $uninstallKey
            uninstallKeyReg = $null
            uninstallKeyExisted = [bool]$baseline.UninstallKeyExisted
        }
        externalBaselineDir = ""
        cleanup = [ordered]@{ settingsBackups = @($baseline.CleanupSettings) }
        backups = @()
    }
    if ($baseline.Kind -eq "backup") {
        $marker.externalBaselineDir = $extRoot
        $marker.baseline.current = Join-Path $extRoot "current"
        if ($haveLauncher) { $marker.baseline.launcher = Join-Path $extRoot "rustyfiles.exe" }
        if ($haveHelper) { $marker.baseline.helper = Join-Path $extRoot "rustyfiles-elevated.exe" }
        if ($haveSettings) { $marker.baseline.settings = Join-Path $extRoot "settings.toml" }
        if ($haveUpdate) { $marker.baseline.update = Join-Path $extRoot "Update.exe" }
        if ($havePackages) { $marker.baseline.packages = Join-Path $extRoot "packages" }
        if ($haveReg) { $marker.baseline.uninstallKeyReg = Join-Path $extRoot "uninstall-key.reg" }
    }
    Write-Marker $markerPath $marker
    Say ("fork-install.json written (fork " + $installedVersion + ", baseline: " + $baseline.Kind + ")")

    # an older external baseline folder from a previous fork Setup install is no longer needed
    if ($existing -and $existing.externalBaselineDir -and $baseline.Kind -eq "backup") {
        try {
            $oldExt = [System.IO.Path]::GetFullPath([string]$existing.externalBaselineDir).TrimEnd('\')
            $basePrefix = [System.IO.Path]::GetFullPath($baseRoot).TrimEnd('\') + '\'
            if ($oldExt.StartsWith($basePrefix, [System.StringComparison]::OrdinalIgnoreCase) -and ($oldExt -ine [System.IO.Path]::GetFullPath($extRoot).TrimEnd('\')) -and (Test-Path -LiteralPath $oldExt)) {
                Remove-Item -LiteralPath $oldExt -Recurse -Force -ErrorAction SilentlyContinue
                Say ("old external baseline folder removed: " + $oldExt)
            }
        } catch { }
    }

    # --- 7. start the new build (silent Setup does not start it) ---
    if (-not $NoStart) {
        $startExe = Join-Path $InstallRoot "rustyfiles.exe"
        if (-not (Test-Path -LiteralPath $startExe -PathType Leaf)) { $startExe = Join-Path $newCur "rustyfiles.exe" }
        if (Test-Path -LiteralPath $startExe -PathType Leaf) {
            try {
                Start-Process -FilePath $startExe -WorkingDirectory (Split-Path -Parent $startExe) | Out-Null
                Say ("started " + $startExe)
            } catch {
                $warnings += "The installed app could not be started: $($_.Exception.Message)"
            }
        }
    }
} catch {
    $message = $_.Exception.Message
    Say ("FAILED: " + $message)
    if ($form) { try { $form.Close(); $form.Dispose() } catch { }; $form = $null }
    if (-not $setupDone) {
        # put the previous install folder back and drop the baseline copy this run made
        if ($rootMoved -and $savedRoot -and (Test-Path -LiteralPath $savedRoot -PathType Container)) {
            try {
                if (Test-Path -LiteralPath $InstallRoot) { Remove-Item -LiteralPath $InstallRoot -Recurse -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $savedRoot -Destination $InstallRoot -Force -ErrorAction Stop
                $savedRoot = $null
                Say "the previous install folder was put back"
            } catch {
                Say ("WARN: could not put the previous install folder back: " + $_.Exception.Message + " (it is at " + $savedRoot + ")")
            }
        }
        if ($createdExt -and $extRoot -and (Test-Path -LiteralPath $extRoot)) {
            try { Remove-Item -LiteralPath $extRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    Show-Problem ("Installing the rustyfiles fork did not finish:" + [Environment]::NewLine + [Environment]::NewLine + $message + [Environment]::NewLine + [Environment]::NewLine + "Details were written to " + $script:LogPath)
    exit 1
}

if ($warnings.Count -gt 0) {
    Show-Note ("The fork was installed, with these notes:" + [Environment]::NewLine + [Environment]::NewLine + ($warnings -join ([Environment]::NewLine + [Environment]::NewLine)))
}
exit 0
