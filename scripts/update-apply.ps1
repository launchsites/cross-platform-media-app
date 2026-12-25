# Explicit offline update. The caller supplies a trusted release; no update server.
[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$PayloadDirectory,
  [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA 'Programs\MediaWorkspace'),
  [string]$DataRoot = (Join-Path $env:LOCALAPPDATA 'MediaWorkspace\Capture'),
  [string]$ExpectedThumbprint,
  [switch]$AllowUnsignedDevelopment,
  [string]$RequiredCurrentVersion,
  [switch]$AlreadyInstalled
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
$source = [IO.Path]::GetFullPath($PayloadDirectory)
$root = [IO.Path]::GetFullPath($InstallRoot)
$manifest = Assert-ReleaseTree $source $ExpectedThumbprint -AllowUnsignedDevelopment:$AllowUnsignedDevelopment
Assert-DatabaseCompatible $manifest $DataRoot
New-Item -ItemType Directory -Force -Path (Join-Path $root 'versions') | Out-Null
Assert-NoReparsePath $root
$lock = [IO.File]::Open((Join-Path $root 'maintenance.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
try {
  Assert-DesktopQuiescent
  if ($RequiredCurrentVersion) {
    Assert-ReleaseVersion $RequiredCurrentVersion
    $pointer = Join-Path $root 'current.version'
    Assert-NoReparsePath $pointer
    if ([IO.File]::ReadAllText($pointer).Trim() -cne $RequiredCurrentVersion -or
        [version]$manifest.Version -le [version]$RequiredCurrentVersion) {
      throw 'The installed version changed during the update.'
    }
  }
  $destination = Join-Path (Join-Path $root 'versions') $manifest.Version
  if ($AlreadyInstalled) {
    if ($source -ne [IO.Path]::GetFullPath($destination)) { throw 'Installer payload directory mismatch.' }
    Assert-ReleaseMediaReady $manifest $destination $DataRoot
  } else {
    if (Test-Path -LiteralPath $destination) { throw 'That release directory already exists. It was not replaced.' }
    $stage = Join-Path $root ('.update-' + [Guid]::NewGuid().ToString('N'))
    try {
      New-Item -ItemType Directory -Path $stage | Out-Null
      Copy-Item -Path (Join-Path $source '*') -Destination $stage -Recurse -Force
      $null = Assert-ReleaseTree $stage $ExpectedThumbprint -AllowUnsignedDevelopment:$AllowUnsignedDevelopment
      Assert-ReleaseMediaReady $manifest $stage $DataRoot
      Assert-DesktopQuiescent
      Move-Item -LiteralPath $stage -Destination $destination
    } finally { if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force } }
  }
  Assert-DesktopQuiescent
  Set-ReleasePointer $root $manifest.Version
  Write-Output 'Release activated. Previous payload and all user data were retained.'
} finally { $lock.Dispose() }

} finally { $lifecycle.ReleaseMutex(); $lifecycle.Dispose() }
