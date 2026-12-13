param([string]$InstallRoot)
$ErrorActionPreference = 'Stop'
try {
  . (Join-Path $PSScriptRoot 'update-common.ps1')
  if ($InstallRoot) { Close-OwnedIdleEngine $InstallRoot }
  Assert-DesktopQuiescent
  exit 0
} catch { exit 1 }
