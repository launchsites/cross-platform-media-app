[CmdletBinding()]
param(
  [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA 'Programs\MediaWorkspace'),
  [string]$DataRoot = (Join-Path $env:LOCALAPPDATA 'MediaWorkspace\Capture'),
  [string]$ExpectedThumbprint,
  [switch]$AllowUnsignedDevelopment
)
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Windows is required.' }
$common = Join-Path $PSScriptRoot 'update-common.ps1'
if (!(Test-Path -LiteralPath $common)) { $common = Join-Path $PSScriptRoot '..\packaging\windows\update-common.ps1' }
. $common
$lifecycle = Enter-DesktopMaintenance
try {
Close-OwnedIdleEngine $InstallRoot
Assert-DesktopQuiescent
Assert-NoReparsePath $InstallRoot
$previous = Join-Path $InstallRoot 'previous.version'
Assert-NoReparsePath $previous
$version = [IO.File]::ReadAllText($previous).Trim()
Assert-ReleaseVersion $version
$payload = Join-Path (Join-Path $InstallRoot 'versions') $version
$manifest = Assert-ReleaseTree $payload $ExpectedThumbprint -AllowUnsignedDevelopment:$AllowUnsignedDevelopment
Assert-DatabaseCompatible $manifest $DataRoot
$lock = [IO.File]::Open((Join-Path $InstallRoot 'maintenance.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
try {
  Assert-DesktopQuiescent
  Assert-ReleaseMediaReady $manifest $payload $DataRoot
  Set-ReleasePointer $InstallRoot $version
  Write-Output 'Previous compatible release activated. Metadata and footage were not modified.'
} finally { $lock.Dispose() }

} finally { $lifecycle.ReleaseMutex(); $lifecycle.Dispose() }
