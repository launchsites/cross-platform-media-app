# Offline fixtures only. Run in an isolated user account with Studio and OBS closed.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'online-update.ps1')
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.IO.Compression
function Reject([scriptblock]$Action) {
  try { & $Action | Out-Null } catch { return }
  throw 'Expected rejection.'
}
$base = Join-Path ([IO.Path]::GetTempPath()) ('studio-qa-' + [guid]::NewGuid().ToString('N'))
$root = Join-Path $base 'Studio'
$data = Join-Path $base 'Data'
$src = Join-Path $base 'fixture'
$old = Join-Path $root 'versions/0.3.1.12'
$key = if ($PSVersionTable.PSEdition -eq 'Desktop') {
  [Security.Cryptography.RSACng]::new(3072)
} else { [Security.Cryptography.RSA]::Create(3072) }
$modulus = [Convert]::ToBase64String($key.ExportParameters($false).Modulus)
function Write-Fixture([string]$Path,[string]$Value) {
  [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
  [IO.File]::WriteAllText($Path,$Value)
}
try {
  Write-Fixture (Join-Path $root 'current.version') '0.3.1.12'
  Write-Fixture (Join-Path $data 'keep.txt') 'local state'
  $registration = 'tools/tdlib/studio-registration.json'
  $files = @('studio_app.exe','media_workspace_launcher.exe','flutter_windows.dll','msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll','tools/recording_engine_probe.exe','tools/engine-maintenance/bin/engine_maintenance.exe','tools/windows-engine-policy.ps1','tools/windows-segment-watchdog.lua','LICENSE','THIRD_PARTY_NOTICES.md','tools/ffmpeg.exe','tools/ffprobe.exe','tools/tdlib/tdjson.dll',$registration)
  $lines = @("@{ SchemaVersion=1; ProductId='media.workspace.desktop'; Version='0.3.1.13'; MinimumDatabaseSchema=1; MaximumDatabaseSchema=3; MaintenanceLibraries=@(); Files=@(")
  foreach ($name in $files) {
    $folder = if ($name -eq $registration) { $old } else { $src }
    $path = Join-Path $folder $name
    Write-Fixture $path 'fixture'
    $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    $lines += "@{ Path = '$name'; Size = 7; Sha256 = '$hash' }"
  }
  Write-Fixture (Join-Path $src 'RELEASE.psd1') (($lines + ')}') -join [Environment]::NewLine)
  $zip = Join-Path $base 'fixture.zip'
  $archive = [IO.Compression.ZipFile]::Open($zip,'Create')
  try {
    foreach ($name in ($files + 'RELEASE.psd1')) {
      if ($name -ne $registration) {
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive,(Join-Path $src $name),$name)
      }
    }
  } finally { $archive.Dispose() }
  $offer = @{ version='0.3.1.13'; size=(Get-Item $zip).Length; sha256=(Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant() }
  $signed = [Text.Encoding]::ASCII.GetBytes("studio.windows.x64.v1|$($offer.version)|$($offer.size)|$($offer.sha256)")
  $offer.signature = [Convert]::ToBase64String($key.SignData($signed,[Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1))
  $json = ConvertTo-Json $offer
  $verified = Read-StudioOffer $json $modulus
  Reject { Read-StudioOffer ($json.Replace('0.3.1.13','0.3.1.14')) $modulus }
  Reject { Read-StudioOffer ($json.Replace($offer.sha256,('0'*64))) $modulus }
  Reject { Read-StudioOffer ($json.Replace('0.3.1.13','../evil')) $modulus }
  Write-Output 'PASS publisher signature and tampering'
  $dest = Join-Path $base 'validated'
  $bad = Join-Path $base 'bad.zip'
  $bytes = [IO.File]::ReadAllBytes($zip)
  $bytes[0] = 0
  [IO.File]::WriteAllBytes($bad,$bytes)
  Reject { Expand-StudioUpdate $verified $bad $dest $root '0.3.1.12' }
  Write-Fixture (Join-Path $root 'current.version') '0.3.1.14'
  Reject { Expand-StudioUpdate $verified $zip $dest $root '0.3.1.14' }
  Write-Fixture (Join-Path $root 'current.version') '0.3.1.12'
  Write-Fixture (Join-Path $old $registration) 'invalid'
  Reject { Expand-StudioUpdate $verified $zip (Join-Path $base 'mismatch') $root '0.3.1.12' }
  Write-Fixture (Join-Path $old $registration) 'fixture'
  $null = Expand-StudioUpdate $verified $zip $dest $root '0.3.1.12'
  if ((Get-Content -Raw (Join-Path $dest $registration)) -ne 'fixture') { throw 'Registration lost.' }
  Write-Output 'PASS archive digest, stale version, restored registration'
  if ($env:OS -eq 'Windows_NT') {
    $hostExe = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' }
    $apply = Join-Path $PSScriptRoot 'update-apply.ps1'
    if (!(Test-Path $apply)) { $apply = Join-Path $PSScriptRoot '../../scripts/update-apply.ps1' }
    $params = @{InstallRoot=$root;PayloadDirectory=$dest;DataRoot=$data;AllowUnsignedDevelopment=$true;RequiredCurrentVersion='0.3.1.12'}
    $held = Enter-DesktopMaintenance
    try {
      # Another process must be unable to acquire the lifecycle mutex.
      $child = Start-Process -FilePath (Join-Path $PSHOME $hostExe) -ArgumentList "-NoProfile -NonInteractive -File `"$apply`" -InstallRoot `"$root`" -PayloadDirectory `"$dest`" -DataRoot `"$data`" -AllowUnsignedDevelopment" -Wait -PassThru -WindowStyle Hidden
      if (!$child.ExitCode -or (Read-CurrentVersion $root) -ne '0.3.1.12') { throw 'Busy update ran.' }
    } finally { $held.ReleaseMutex(); $held.Dispose() }
    & $apply @params
    if ((Read-CurrentVersion $root) -ne '0.3.1.13' -or
        (Get-Content -Raw (Join-Path $root 'previous.version')) -ne '0.3.1.12' -or
        (Get-Content -Raw (Join-Path $data 'keep.txt')) -ne 'local state') { throw 'Activation error.' }
    Write-Output 'PASS busy refusal, activation, previous pointer and retained data'
  }
} finally {
  $key.Dispose()
  if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
}
