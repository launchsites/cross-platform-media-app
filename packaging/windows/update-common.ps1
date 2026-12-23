# Shared installer/update policy. Does not launch or stop the media engine.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# A launcher may inherit PowerShell 7's module search path. Load the matching
# Windows PowerShell hash and manifest commands from this host's own directory.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
  Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
  Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
}

function Assert-ReleaseVersion([string]$Version) {
  if ($Version -notmatch '^\d{1,4}\.\d{1,4}\.\d{1,4}(?:\.\d{1,4})?$') { throw 'Use a numeric three/four-component release version.' }
}
function Assert-NoReparsePath([string]$Path) {
  $item = Get-Item -LiteralPath ([IO.Path]::GetFullPath($Path)) -Force
  while ($null -ne $item) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Links and junctions are not accepted for release paths.' }
    $item = if ($item -is [IO.DirectoryInfo]) { $item.Parent } else { $item.Directory }
  }
}
function Get-ReleaseFile([string]$Root,[string]$Relative) {
  if (!$Relative -or $Relative.Length -gt 450 -or $Relative -match '[\\:\x00-\x1f]' -or $Relative.StartsWith('/')) { throw 'Unsafe manifest path.' }
  foreach ($part in $Relative.Split('/')) {
    if (!$part -or $part -in @('.','..') -or $part.EndsWith('.') -or $part.EndsWith(' ') -or $part -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') { throw 'Unsafe manifest component.' }
  }
  $path = Join-Path $Root $Relative
  Assert-NoReparsePath $path
  if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw 'A manifest file is missing.' }
  return $path
}
function Get-MaintenanceBundleLibraries([string]$Root) {
  $libraryRoot = Join-Path $Root 'tools/engine-maintenance/lib'
  if (!(Test-Path -LiteralPath $libraryRoot)) { return }
  Assert-NoReparsePath $libraryRoot
  if (!(Test-Path -LiteralPath $libraryRoot -PathType Container)) { throw 'Invalid maintenance CLI library directory.' }
  $rootPath = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar)
  foreach ($entry in Get-ChildItem -LiteralPath $libraryRoot -Recurse -Force | Sort-Object FullName) {
    Assert-NoReparsePath $entry.FullName
    if ($entry.PSIsContainer) { continue }
    $relative = $entry.FullName.Substring($rootPath.Length + 1).Replace('\','/')
    $file = Get-ReleaseFile $Root $relative
    @{Path=$relative;Sha256=(Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()}
  }
}
function Assert-MaintenanceBuildReceipt([string]$Root,$Identity) {
  if ($null -eq $Identity -or $Identity.schemaVersion -ne 1 -or $Identity.runtimeProbePassed -isnot [bool] -or !$Identity.runtimeProbePassed) {
    throw 'Missing verified maintenance CLI build identity.'
  }
  $executable = Get-ReleaseFile $Root 'tools/engine-maintenance/bin/engine_maintenance.exe'
  if ((Get-FileHash -LiteralPath $executable -Algorithm SHA256).Hash -ne $Identity.executableSha256) { throw 'The maintenance CLI executable changed after qualification.' }
  $libraries = @(Get-MaintenanceBundleLibraries $Root)
  $expected = @($Identity.libraries)
  if ($libraries.Count -ne $expected.Count) { throw 'The maintenance CLI library set changed after qualification.' }
  for ($index = 0; $index -lt $libraries.Count; $index++) {
    if ($libraries[$index].Path -cne $expected[$index].Path -or $libraries[$index].Sha256 -ne $expected[$index].Sha256) {
      throw 'A maintenance CLI library changed after qualification.'
    }
  }
  return @{LibraryPaths=@($libraries | ForEach-Object { $_.Path })}
}
function Assert-ReleaseTree([string]$Root,[string]$ExpectedThumbprint,[switch]$AllowUnsignedDevelopment) {
  Assert-NoReparsePath $Root
  $manifestPath = Join-Path $Root 'RELEASE.psd1'
  Assert-NoReparsePath $manifestPath
  if (!$AllowUnsignedDevelopment) {
    if ($ExpectedThumbprint -notmatch '^[a-fA-F0-9]{40}$') { throw 'A separately trusted signing certificate thumbprint is required.' }
    $signature = Get-AuthenticodeSignature -LiteralPath $manifestPath
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne $ExpectedThumbprint) { throw 'The release manifest signature is invalid or has an unexpected signer.' }
  }
  # Restricted PowerShell data syntax, never Invoke-Expression or dot sourcing.
  $manifest = Import-PowerShellDataFile -LiteralPath $manifestPath
  if ($manifest.SchemaVersion -ne 1 -or $manifest.ProductId -ne 'media.workspace.desktop') { throw 'Unsupported release manifest.' }
  Assert-ReleaseVersion $manifest.Version
  if ($manifest.MinimumDatabaseSchema -lt 1 -or $manifest.MaximumDatabaseSchema -lt $manifest.MinimumDatabaseSchema) { throw 'Invalid database compatibility range.' }
  if (@($manifest.Files).Count -lt 5 -or @($manifest.Files).Count -gt 20000) { throw 'Invalid release file count.' }
  $seen = @{}
  foreach ($entry in $manifest.Files) {
    if ($entry.Sha256 -notmatch '^[a-fA-F0-9]{64}$' -or $seen.ContainsKey($entry.Path)) { throw 'Invalid or duplicate release digest.' }
    $file = Get-ReleaseFile $Root $entry.Path
    if ((Get-Item -LiteralPath $file).Length -ne $entry.Size -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $entry.Sha256) { throw 'Release integrity verification failed.' }
    $seen[$entry.Path] = $true
  }
  $requiredMedia = @('tools/ffmpeg.exe','tools/ffprobe.exe')
  if ($manifest.ContainsKey('MediaDelivery')) {
    if ($manifest.MediaDelivery -cne 'upstream-download-v1') { throw 'Unsupported release media delivery mode.' }
    foreach ($path in $seen.Keys) {
      if ($path -match '(?:^|/)(?:(?:ffmpeg|ffprobe|ffplay)\.exe|ffmpeg.*\.(?:zip|7z)|release-manifest\.json)$') {
        throw 'The upstream-download release cannot include redistributable media inputs.'
      }
    }
    $requiredMedia = @('tools/windows-media-tools.ps1','tools/windows-media-tools.json')
  }
  $requiredFiles = @('studio_app.exe','media_workspace_launcher.exe','flutter_windows.dll','msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll','tools/recording_engine_probe.exe','tools/engine-maintenance/bin/engine_maintenance.exe','tools/windows-engine-policy.ps1','tools/windows-segment-watchdog.lua','LICENSE','THIRD_PARTY_NOTICES.md')
  foreach ($required in ($requiredFiles + $requiredMedia)) {
    if (!$seen.ContainsKey($required)) { throw "Release lacks a required runtime or notice: $required" }
  }
  if ($manifest.ContainsKey('MaintenanceLibraries')) {
    $listed = @{}
    $actual = @($seen.Keys | Where-Object { $_.StartsWith('tools/engine-maintenance/lib/',[StringComparison]::OrdinalIgnoreCase) })
    foreach ($path in @($manifest.MaintenanceLibraries)) {
      if ($path -isnot [string] -or !$path.StartsWith('tools/engine-maintenance/lib/',[StringComparison]::Ordinal) -or
          $listed.ContainsKey($path) -or !$seen.ContainsKey($path)) { throw 'Invalid maintenance CLI library declaration.' }
      $listed[$path] = $true
    }
    if ($listed.Count -ne $actual.Count) { throw 'The release does not contain its qualified maintenance CLI library set.' }
  } else {
    $snapshotDirectory = Join-Path $Root 'tools\engine-maintenance\lib'
    if (!(Test-Path -LiteralPath $snapshotDirectory -PathType Container) -or @(Get-ChildItem -LiteralPath $snapshotDirectory -File).Count -eq 0) { throw 'The maintenance CLI snapshot libraries are missing.' }
  }
  foreach ($file in Get-ChildItem -LiteralPath $Root -Recurse -Force) {
    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Links are not accepted in a release.' }
    if (!$file.PSIsContainer) {
      $relative = $file.FullName.Substring(([IO.Path]::GetFullPath($Root)).TrimEnd([IO.Path]::DirectorySeparatorChar).Length + 1).Replace('\','/')
      if ($relative -ne 'RELEASE.psd1' -and !$seen.ContainsKey($relative)) { throw 'An undeclared file exists in the release.' }
    }
  }
  return $manifest
}
function Assert-ReleaseMediaReady($Manifest,[string]$Payload,[string]$DataRoot) {
  if (!$Manifest.ContainsKey('MediaDelivery')) { return }
  $provisioner = Get-ReleaseFile $Payload 'tools/windows-media-tools.ps1'
  & $provisioner -Action Verify -DataRoot $DataRoot | Out-Null
}
function Assert-DesktopQuiescent {
  # Conservative: even an idle personal OBS instance blocks a maintenance action.
  # Never stop a process to make an upgrade succeed.
  foreach ($name in @('studio_app','obs64','recording_engine_probe')) {
    if (@(Get-Process -Name $name -ErrorAction SilentlyContinue).Count -gt 0) { throw 'Close the app and OBS before installing, updating, rolling back or uninstalling. Active footage was not stopped.' }
  }
}
function Assert-DatabaseCompatible($Manifest,[string]$DataRoot) {
  $path = Join-Path $DataRoot 'metadata.sqlite'
  if (!(Test-Path -LiteralPath $path)) { return }
  Assert-NoReparsePath $path
  $wal = "$path-wal"
  if ((Test-Path -LiteralPath $wal) -and (Get-Item -LiteralPath $wal).Length -gt 0) { throw 'The metadata database has an uncheckpointed journal. Reopen and close the current app before maintenance.' }
  $stream = [IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
  try {
    $header = New-Object byte[] 100
    if ($stream.Read($header,0,100) -ne 100 -or [Text.Encoding]::ASCII.GetString($header,0,16) -ne "SQLite format 3`0") { throw 'Metadata database header is invalid.' }
    $schema = [uint32]$header[60]*16777216 + [uint32]$header[61]*65536 + [uint32]$header[62]*256 + [uint32]$header[63]
    if ($schema -lt $Manifest.MinimumDatabaseSchema -or $schema -gt $Manifest.MaximumDatabaseSchema) { throw 'This release cannot open the existing metadata schema. No database or recordings were changed.' }
  } finally { $stream.Dispose() }
}
function Set-ReleasePointer([string]$InstallRoot,[string]$Version) {
  Assert-ReleaseVersion $Version
  $pointer = Join-Path $InstallRoot 'current.version'
  $temporary = Join-Path $InstallRoot ('.pointer-' + [Guid]::NewGuid().ToString('N'))
  [IO.File]::WriteAllText($temporary,$Version,[Text.UTF8Encoding]::new($false))
  if (Test-Path -LiteralPath $pointer) {
    [IO.File]::Replace($temporary,$pointer,(Join-Path $InstallRoot 'previous.version'),$true)
  } else { [IO.File]::Move($temporary,$pointer) }
}
function Enter-DesktopMaintenance {
  $mutex = [Threading.Mutex]::new($false,'Local\MediaWorkspaceLifecycle')
  $acquired = $false
  try { $acquired = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
  if (!$acquired) { $mutex.Dispose(); throw 'The app or another maintenance action is running. Nothing was changed.' }
  return $mutex
}

function Close-OwnedIdleEngine([string]$InstallRoot) {
  if (@(Get-Process -Name studio_app -ErrorAction SilentlyContinue).Count -gt 0) { throw 'Close the application before engine maintenance.' }
  if (@(Get-Process -Name obs64 -ErrorAction SilentlyContinue).Count -eq 0) { return }
  $pointer = Join-Path $InstallRoot 'current.version'
  if (!(Test-Path -LiteralPath $pointer)) { return }
  Assert-NoReparsePath $pointer
  $version = [IO.File]::ReadAllText($pointer).Trim()
  Assert-ReleaseVersion $version
  $helper = Join-Path (Join-Path (Join-Path $InstallRoot 'versions') $version) 'tools\engine-maintenance\bin\engine_maintenance.exe'
  if (!(Test-Path -LiteralPath $helper)) { return }
  Assert-NoReparsePath $helper
  $process = [Diagnostics.Process]::new()
  $process.StartInfo = [Diagnostics.ProcessStartInfo]::new()
  $process.StartInfo.FileName = $helper
  $process.StartInfo.Arguments = '--close-idle'
  $process.StartInfo.UseShellExecute = $false
  $process.StartInfo.CreateNoWindow = $true
  if (!$process.Start()) { throw 'Engine maintenance helper did not start.' }
  if (!$process.WaitForExit(30000)) { $process.Dispose(); throw 'Engine maintenance did not finish. No recording was stopped.' }
  $result = $process.ExitCode
  $process.Dispose()
  if ($result -ne 0) { throw 'OBS did not close. Check for a recording, stream or open dialog in OBS, then try again.' }
}
