# Exercises the release policy, and optionally the retained publisher archive.
# Never downloads binaries or launches ffmpeg in these fixtures.
param([string]$ArchivePath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'update-common.ps1')
$scripts = Join-Path $PSScriptRoot '../../scripts'
$provisioner = Join-Path $scripts 'windows-media-tools.ps1'
$pinPath = Join-Path $scripts 'windows-media-tools.json'
$pin = Get-Content -Raw -LiteralPath $pinPath | ConvertFrom-Json
$root = Join-Path ([IO.Path]::GetTempPath()) ('studio-media-policy-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null

function Reject([scriptblock]$Action,[string]$Message) {
  try { & $Action | Out-Null } catch { return }
  throw $Message
}

function Write-Manifest([string]$Mode) {
  $rows = foreach ($file in Get-ChildItem -LiteralPath $payload -Recurse -File) {
    if ($file.Name -eq 'RELEASE.psd1') { continue }
    $name = $file.FullName.Substring($payload.Length + 1).Replace('\','/')
    "@{Path='$name';Size=$($file.Length);Sha256='$((Get-FileHash -LiteralPath $file.FullName).Hash)'}"
  }
  $body = "@{SchemaVersion=1;ProductId='media.workspace.desktop';Version='0.1.0';MinimumDatabaseSchema=1;MaximumDatabaseSchema=2;"
  if ($Mode) { $body += "MediaDelivery='$Mode';" }
  [IO.File]::WriteAllText((Join-Path $payload 'RELEASE.psd1'),$body + "Files=@(`n" + ($rows -join "`n") + ')}')
}

try {
  $payload = Join-Path $root 'payload'
  $required = @('studio_app.exe','media_workspace_launcher.exe','flutter_windows.dll','msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll','tools/recording_engine_probe.exe','tools/engine-maintenance/bin/engine_maintenance.exe','tools/engine-maintenance/lib/snapshot.dll','tools/windows-engine-policy.ps1','tools/windows-segment-watchdog.lua','LICENSE','THIRD_PARTY_NOTICES.md')
  foreach ($name in $required) {
    $path = Join-Path $payload $name
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    [IO.File]::WriteAllText($path,'Synthetic release fixture')
  }
  Copy-Item -LiteralPath $provisioner -Destination (Join-Path $payload 'tools')
  Copy-Item -LiteralPath $pinPath -Destination (Join-Path $payload 'tools')
  Write-Manifest ''
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'A default release without bundled media was accepted.'
  Write-Manifest 'unsupported'
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'An unknown media mode was accepted.'

  $mediaFile = Join-Path $payload 'tools/ffmpeg.exe'
  [IO.File]::WriteAllText($mediaFile,'Must not be redistributed')
  Write-Manifest 'upstream-download-v1'
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'An external release containing FFmpeg was accepted.'
  Remove-Item -LiteralPath $mediaFile
  Write-Manifest 'upstream-download-v1'
  $manifest = Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment
  $dataRoot = Join-Path $root 'userdata'
  Reject { Assert-ReleaseMediaReady $manifest $payload $dataRoot } 'Offline activation accepted an empty user cache.'
  if (Test-Path -LiteralPath $dataRoot) { throw 'Verify-only activation created a user data directory.' }

  $badArchive = Join-Path $root 'bad.zip'
  [IO.File]::WriteAllText($badArchive,'Wrong publisher archive')
  $qualification = Join-Path $root 'qualification'
  Reject { & $provisioner -Action Qualify -ArchivePath $badArchive -DestinationDirectory $qualification -DataRoot $dataRoot } 'An invalid qualification archive was accepted.'
  if (Test-Path -LiteralPath $qualification) { throw 'Qualification published an invalid extraction.' }

  if ($ArchivePath) {
    $null = & $provisioner -Action Qualify -ArchivePath $ArchivePath -DestinationDirectory $qualification -DataRoot $dataRoot
    $cache = & $provisioner -Action Provision -ArchivePath $ArchivePath -DataRoot $dataRoot
    if ([IO.Path]::GetFileName($cache) -cne $pin.directory) { throw 'The media tools used an unexpected cache folder.' }
    Assert-ReleaseMediaReady $manifest $payload $dataRoot
    # A second setup reuses the verified cache without needing the archive.
    if ((& $provisioner -Action Provision -DataRoot $dataRoot) -cne $cache) { throw 'Verified tools were not reusable.' }
    $extra = Join-Path $cache 'extra.dll'
    [IO.File]::WriteAllText($extra,'Undeclared DLL')
    Reject { Assert-ReleaseMediaReady $manifest $payload $dataRoot } 'An untrusted side-by-side library was accepted.'
    Remove-Item -LiteralPath $extra
    [IO.File]::WriteAllText((Join-Path $cache 'LICENSE'),'Changed')
    Reject { Assert-ReleaseMediaReady $manifest $payload $dataRoot } 'Changed publisher bytes were accepted.'
    Write-Output 'Passed external media qualification, provisioning, cache reuse and negative policy checks.'
  } else {
    Write-Output 'Passed external media release policy checks. Archive extraction was not requested.'
  }
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
