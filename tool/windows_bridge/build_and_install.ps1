<#
.SYNOPSIS
    Builds and installs the optional BaoLink Windows Host Bridge (BaoLinkBridge.exe)
    with the embedded offline Microsoft WHQL-signed usbip-win2 virtual microphone driver
    using the built-in .NET Framework C# compiler (no Visual Studio required).
#>
param(
    [string]$InstallDir = "$env:LOCALAPPDATA\Programs\BaoLink",
    [switch]$AutoStart,
    [switch]$StartNow,
    [switch]$InstallDriver,
    [string[]]$PeerIps = @()
)

$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent (Split-Path -Parent $scriptDir)
$sourceCs = Join-Path $scriptDir "BaoLinkBridge.cs"
$driverZip = Join-Path $scriptDir "drivers\usbip2_x64.zip"
$iconIco = Join-Path $repoRoot "windows\runner\resources\app_icon.ico"
$csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"

if (-not (Test-Path $csc)) {
    throw "Built-in .NET Framework csc.exe not found at $csc"
}
if (-not (Test-Path $sourceCs)) {
    throw "Source file not found: $sourceCs"
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$outExe = Join-Path $InstallDir "BaoLinkBridge.exe"

# Stop existing bridge instances cleanly before replacing the binary
Get-Process -Name BaoLinkBridge, WeChatBoundsSync -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400

$cscArgs = @(
    "/nologo",
    "/target:winexe",
    "/optimize+",
    "/unsafe",
    "/out:$outExe",
    "/r:System.Windows.Forms.dll",
    "/r:System.Drawing.dll",
    "/r:System.IO.Compression.dll"
)
if (Test-Path $iconIco) {
    $cscArgs += "/win32icon:$iconIco"
}
if (Test-Path $driverZip) {
    $cscArgs += "/resource:$driverZip,BaoLinkBridge.usbip2_x64.zip"
}
$cscArgs += $sourceCs

Write-Host "Compiling BaoLinkBridge.exe..."
& $csc @cscArgs
if ($LASTEXITCODE -ne 0) {
    throw "csc.exe failed with exit code $LASTEXITCODE"
}
Write-Host "Installed: $outExe"

if ($PeerIps.Count -gt 0) {
    $cfgDir = Join-Path $env:APPDATA "BaoLink"
    New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
    $cfgPath = Join-Path $cfgDir "bridge_peers.txt"
    $lines = @("# BaoLink LAN client IPs (one per line)") + $PeerIps
    [IO.File]::WriteAllText($cfgPath, ($lines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "Saved peer hints: $cfgPath"
}

if ($InstallDriver) {
    $drv = Start-Process -FilePath $outExe -ArgumentList "--install-driver" -Wait -PassThru -NoNewWindow
    if ($drv.ExitCode -ne 0) { throw "Virtual microphone driver installation failed (exit $($drv.ExitCode))" }
    Write-Host "Virtual microphone driver (usbip-win2) is installed and ready."
}

if ($AutoStart) {
    $p = Start-Process -FilePath $outExe -ArgumentList "--enable-autostart" -Wait -PassThru -NoNewWindow
    if ($p.ExitCode -ne 0) { throw "Failed to enable auto-start" }
    Write-Host "Auto-start enabled (HKCU\Software\Microsoft\Windows\CurrentVersion\Run\BaoLinkBridge)"
}

if ($StartNow) {
    Start-Process -FilePath $outExe
    Write-Host "Started BaoLinkBridge.exe in background."
}
