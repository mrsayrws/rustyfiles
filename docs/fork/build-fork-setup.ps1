<#
    build-fork-setup.ps1 - builds rustyfiles-fork-Setup.exe: the self-extracting wrapper (setup-wrapper.rs) with the
    Velopack Setup (rustyfiles-win-Setup.exe), fork-setup.ps1 and uninstall-fork.ps1 appended to it.

    Usage (from the repository root, after `vpk pack` produced Releases\rustyfiles-win-Setup.exe):
        powershell -ExecutionPolicy Bypass -File docs\fork\build-fork-setup.ps1 -InnerSetup Releases\rustyfiles-win-Setup.exe -Output Releases\rustyfiles-fork-Setup.exe

    Needs rustc (MSVC toolchain) and rc.exe (Windows SDK). The scripts and the wrapper source must stay ASCII-only so
    Windows PowerShell 5.1 reads them correctly on any code page.
#>
param(
    [Parameter(Mandatory = $true)][string]$InnerSetup,
    [string]$Output = "",
    [string]$RepoRoot = "",
    [string]$Version = "",
    [string]$RcExe = ""
)

$ErrorActionPreference = "Stop"

if (-not $RepoRoot) {
    $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
}
if (-not (Test-Path -LiteralPath $InnerSetup -PathType Leaf)) { throw "inner Setup not found: $InnerSetup" }
$InnerSetup = (Resolve-Path -LiteralPath $InnerSetup).Path
if (-not $Output) { $Output = Join-Path $RepoRoot "Releases\rustyfiles-fork-Setup.exe" }
$outDir = Split-Path -Parent $Output
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
$Output = [System.IO.Path]::GetFullPath($Output)

# version: -Version, else the newest git tag if git is there, else 0.0.0-fork
if (-not $Version) {
    try {
        $tag = (& git -C $RepoRoot describe --tags --abbrev=0 2>$null | Select-Object -First 1)
        if ($tag) { $Version = ([string]$tag).TrimStart("v") }
    } catch { }
}
if (-not $Version) { $Version = "0.0.0-fork" }

$wrapperSrc = Join-Path $PSScriptRoot "setup-wrapper.rs"
$forkSetup = Join-Path $PSScriptRoot "fork-setup.ps1"
$uninstaller = Join-Path $PSScriptRoot "uninstall-fork.ps1"
$icon = Join-Path $RepoRoot "crates\rf-app\assets\rustyfiles.ico"
foreach ($f in @($wrapperSrc, $forkSetup, $uninstaller, $icon)) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "missing file: $f" }
}

$rustc = (Get-Command rustc.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $rustc) { throw "rustc.exe was not found in PATH" }
if (-not $RcExe) {
    $kits = Join-Path ${env:ProgramFiles(x86)} "Windows Kits\10\bin"
    if (Test-Path -LiteralPath $kits) {
        $foundRc = @(Get-ChildItem -LiteralPath $kits -Recurse -Filter rc.exe -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\rc\.exe$' } | Sort-Object FullName -Descending | Select-Object -First 1 |
            ForEach-Object { $_.FullName })
        if ($foundRc.Count -gt 0) { $RcExe = [string]$foundRc[0] } else { $RcExe = "" }
    }
}
if (-not $RcExe -or -not (Test-Path -LiteralPath $RcExe -PathType Leaf)) {
    Write-Host "WARN: rc.exe (Windows SDK) not found; the wrapper gets no icon and no version resource"
}

$work = Join-Path $env:TEMP ("rustyfiles-sfx-build-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
try {
    $resArg = @()
    if ($RcExe -and (Test-Path -LiteralPath $RcExe -PathType Leaf)) {
        $n = @($Version -split '[.\-+]' | Select-Object -First 3 | ForEach-Object { $v = 0; [void][int]::TryParse($_, [ref]$v); $v })
        while ($n.Count -lt 3) { $n += 0 }
        $commas = "$($n[0]),$($n[1]),$($n[2]),0"
        $rcFile = Join-Path $work "wrapper.rc"
        $iconRc = $icon.Replace("\", "\\")
        $rcText = @"
1 ICON "$iconRc"
1 VERSIONINFO
FILEVERSION $commas
PRODUCTVERSION $commas
FILEFLAGSMASK 0x3fL
FILEFLAGS 0x0L
FILEOS 0x40004L
FILETYPE 0x1L
FILESUBTYPE 0x0L
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904b0"
    BEGIN
      VALUE "CompanyName", "rustyfiles fork (mrsayrws)"
      VALUE "FileDescription", "rustyfiles fork Setup"
      VALUE "FileVersion", "$Version"
      VALUE "InternalName", "rustyfiles-fork-Setup"
      VALUE "OriginalFilename", "rustyfiles-fork-Setup.exe"
      VALUE "ProductName", "rustyfiles fork"
      VALUE "ProductVersion", "$Version"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x409, 1200
  END
END
"@
        [System.IO.File]::WriteAllText($rcFile, $rcText, (New-Object System.Text.UTF8Encoding($false)))
        $resFile = Join-Path $work "wrapper.res"
        & $RcExe /nologo /fo $resFile $rcFile | Out-Null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $resFile)) { throw "rc.exe failed (exit $LASTEXITCODE)" }
        $resArg = @("-C", ("link-arg=" + $resFile))
    }

    $stub = Join-Path $work "wrapper-stub.exe"
    Write-Host "compiling the wrapper..."
    & $rustc -O -C panic=abort -C strip=symbols @resArg $wrapperSrc -o $stub
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $stub)) { throw "rustc failed (exit $LASTEXITCODE)" }
    $stubLen = (Get-Item -LiteralPath $stub).Length
    Write-Host ("wrapper stub: " + $stubLen + " bytes")

    if (Test-Path -LiteralPath $Output) { Remove-Item -LiteralPath $Output -Force }
    $out = [System.IO.File]::Create($Output)
    try {
        foreach ($part in @($stub, $InnerSetup, $forkSetup, $uninstaller)) {
            $bytes = [System.IO.File]::ReadAllBytes($part)
            $out.Write($bytes, 0, $bytes.Length)
        }
        $setupLen = (Get-Item -LiteralPath $InnerSetup).Length
        $scriptLen = (Get-Item -LiteralPath $forkSetup).Length
        $uninstLen = (Get-Item -LiteralPath $uninstaller).Length
        $footer = New-Object byte[] 32
        [Array]::Copy([BitConverter]::GetBytes([uint64]$setupLen), 0, $footer, 0, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint64]$scriptLen), 0, $footer, 8, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint64]$uninstLen), 0, $footer, 16, 8)
        [Array]::Copy([System.Text.Encoding]::ASCII.GetBytes("RFSETUP1"), 0, $footer, 24, 8)
        $out.Write($footer, 0, $footer.Length)
    } finally {
        $out.Dispose()
    }
    Write-Host ("built " + $Output + " (" + (Get-Item -LiteralPath $Output).Length + " bytes, version " + $Version + ")")
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
