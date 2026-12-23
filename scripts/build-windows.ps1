# Developer distribution qualification. This is not a signed installer.
[CmdletBinding(DefaultParameterSetName='BundledMedia')]
param(
  [Parameter(Mandatory=$true,ParameterSetName='BundledMedia')][string]$MediaToolsDirectory,
  [Parameter(ParameterSetName='BundledMedia')][string]$MediaManifest,
  [Parameter(Mandatory=$true,ParameterSetName='ExternalMedia')][string]$ExternalMediaArchive,
  [Parameter(Mandatory=$true)][string]$VisualCRuntimeDirectory,
  [string]$OutputDirectory,
  [string]$AccountConfiguration,
  [string]$TdlibDirectory,
  [switch]$DiscordVoice
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'A Windows 11/Windows build host with Visual Studio C++ tools is required.' }
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
. (Join-Path $repo 'packaging\windows\tdlib-payload.ps1')
$externalMedia = $PSCmdlet.ParameterSetName -eq 'ExternalMedia'
$mediaRoot = $null
$mediaPinPath = Join-Path $PSScriptRoot 'windows-media-tools.json'
$mediaProvisioner = Join-Path $PSScriptRoot 'windows-media-tools.ps1'
if ($externalMedia) {
  $mediaPin = Get-Content -Raw -LiteralPath $mediaPinPath | ConvertFrom-Json
  $ExternalMediaArchive = [IO.Path]::GetFullPath($ExternalMediaArchive)
} else {
  $mediaRoot = [IO.Path]::GetFullPath($MediaToolsDirectory)
  if (!$MediaManifest) { $MediaManifest = Join-Path $mediaRoot 'release-manifest.json' }
}
if (!$OutputDirectory) { $OutputDirectory = Join-Path $repo 'artifacts\windows-dev-dist' }
$output = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $output) { throw 'Choose a new output directory. Existing files will not be replaced.' }
$flutter = (Get-Command flutter -ErrorAction Stop).Source
$dart = (Get-Command dart -ErrorAction Stop).Source
$python = (Get-Command python -ErrorAction Stop).Source
$toolchain = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'toolchain.json') | ConvertFrom-Json
$actual = (& $flutter --version --machine | ConvertFrom-Json)
if ($LASTEXITCODE -ne 0 -or $actual.frameworkVersion -ne $toolchain.flutterVersion -or $actual.frameworkRevision -ne $toolchain.flutterRevision) {
  throw 'Use the Flutter version and revision pinned in scripts/toolchain.json.'
}

function Invoke-Checked([string]$Executable, [string[]]$Arguments) {
  & $Executable @Arguments
  if ($LASTEXITCODE -ne 0) { throw "A qualification command failed (exit $LASTEXITCODE)." }
}
# Registered application IDs come from an external private build input, never
# personal account tokens/sessions. Always regenerate even when empty so an old
# developer configuration cannot silently enable accounts in another build.
if (!$AccountConfiguration) { $AccountConfiguration = $env:STUDIO_ACCOUNT_CONFIG }
$definesPath = Join-Path $repo '.dart_tool\account-defines.json'
$emptyConfiguration = $null
if ($AccountConfiguration) {
  $accountInput = [IO.Path]::GetFullPath($AccountConfiguration)
  if ($accountInput.StartsWith($repo.TrimEnd('\') + '\',[StringComparison]::OrdinalIgnoreCase)) {
    throw 'Keep registered application configuration outside the source checkout.'
  }
  Assert-NoReparsePath $accountInput
} else {
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $definesPath) | Out-Null
  $emptyConfiguration = Join-Path (Split-Path -Parent $definesPath) ('.account-input-' + [Guid]::NewGuid().ToString('N') + '.json')
  [IO.File]::WriteAllText($emptyConfiguration,'{}',[Text.UTF8Encoding]::new($false))
  $accountInput = $emptyConfiguration
}
try {
  & $python (Join-Path $PSScriptRoot 'prepare_account_config.py') --input $accountInput --dart-output $definesPath | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Registered account build configuration could not be prepared. No values were logged.' }
} finally {
  if ($emptyConfiguration -and (Test-Path -LiteralPath $emptyConfiguration)) { Remove-Item -LiteralPath $emptyConfiguration }
}
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
& icacls.exe $definesPath /inheritance:r /grant:r "*${sid}:(F)" '*S-1-5-18:(F)' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Private account build configuration permissions could not be secured.' }
try { $accountValues = Get-Content -Raw -LiteralPath $definesPath | ConvertFrom-Json -ErrorAction Stop }
catch { throw 'Prepared account build configuration is invalid. No values were logged.' }
$accountKeys = @($accountValues.PSObject.Properties | ForEach-Object { $_.Name })
$accountFeatures = @{
  telegram = ($accountKeys -contains 'TELEGRAM_API_ID')
  twitch = ($accountKeys -contains 'TWITCH_CLIENT_ID')
  youtube = ($accountKeys -contains 'GOOGLE_CLIENT_ID_WINDOWS')
}
$tdlibInput = Resolve-TdlibBuildInput $accountFeatures.telegram $TdlibDirectory
& $python (Join-Path $PSScriptRoot 'apply_branding.py') --check-version
if ($LASTEXITCODE -ne 0) { throw 'Generated application version is stale. Regenerate branding/version files before qualification.' }
$sourceBefore = (& $python (Join-Path $PSScriptRoot 'distribution_sources.py') --fingerprint-only)
if ($LASTEXITCODE -ne 0) { throw 'Source inventory failed.' }
function Get-SafeMediaPath([string]$Relative) {
  if (!$Relative -or $Relative.Length -gt 500 -or $Relative.Contains('\') -or
      $Relative.Contains(':') -or $Relative.StartsWith('/') -or $Relative -match '[\x00-\x1f]') {
    throw 'The media manifest contains an unsafe relative path.'
  }
  $current = $mediaRoot
  foreach ($part in $Relative.Split('/')) {
    if (!$part -or $part -eq '.' -or $part -eq '..' -or $part.EndsWith(' ') -or $part.EndsWith('.')) {
      throw 'The media manifest contains an unsafe path component.'
    }
    $current = Join-Path $current $part
    $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw 'Symbolic links and junctions are not accepted in media tool inputs.'
    }
  }
  if (!(Test-Path -LiteralPath $current -PathType Leaf)) { throw 'A media manifest entry is not a regular file.' }
  return $current
}
$verified = @{}
if (!$externalMedia) {
  if (!(Test-Path -LiteralPath $mediaRoot -PathType Container)) { throw 'Supply a trusted media tools directory.' }
  if (((Get-Item -LiteralPath $mediaRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Media tools must not be a symbolic link or junction.' }
  $manifest = Get-Content -Raw -LiteralPath $MediaManifest | ConvertFrom-Json
  if ($manifest.schemaVersion -ne 1 -or !$manifest.version -or !$manifest.upstream -or
      !$manifest.licenseFile -or !$manifest.sourceArchive -or !$manifest.buildInstructions -or !$manifest.files) {
    throw 'Media manifest requires schemaVersion 1, version, upstream, licenseFile, sourceArchive, buildInstructions and files.'
  }
  # A manifest must be independently reviewed against the trusted distributor's
  # SHA-256 values. Hashes prove identity to that manifest, not its trustworthiness.
  foreach ($entry in $manifest.files) {
    if ($entry.sha256 -notmatch '^[a-fA-F0-9]{64}$') { throw 'An expected SHA-256 is missing or invalid.' }
    if ($verified.ContainsKey($entry.path)) { throw 'Duplicate or case-aliased media manifest paths are not allowed.' }
    $source = Get-SafeMediaPath $entry.path
    if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $entry.sha256) { throw 'Media tool integrity verification failed.' }
    $verified[$entry.path] = @{ Source = $source; Sha256 = $entry.sha256.ToLowerInvariant() }
  }
  foreach ($required in @('ffmpeg.exe','ffprobe.exe',$manifest.licenseFile,$manifest.sourceArchive,$manifest.buildInstructions)) {
    if (!$verified.ContainsKey($required)) { throw "Required verified media distribution file is missing: $required" }
  }
}
foreach ($required in @('LICENSE','THIRD_PARTY_NOTICES.md','SECURITY.md','IMPLEMENTATION_STATUS.md')) {
  if (!(Test-Path -LiteralPath (Join-Path $repo $required) -PathType Leaf)) { throw "Missing project distribution document: $required" }
}
if (!(Test-Path -LiteralPath (Join-Path $repo 'pubspec.lock'))) { throw 'The committed workspace pubspec.lock is required.' }

$parent = Split-Path -Parent $output
New-Item -ItemType Directory -Force -Path $parent | Out-Null
$stage = Join-Path $parent ('.windows-dist-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
$previousPath = $env:PATH
try {
  # Qualification uses exactly the verified FFmpeg/ffprobe tool set.
  $windowsBuild = @('build','windows','--release','--no-pub',"--dart-define-from-file=$definesPath")
  if ($externalMedia) {
    $mediaRoot = & $mediaProvisioner -Action Qualify -ArchivePath $ExternalMediaArchive -DestinationDirectory (Join-Path $stage '.qualification-media')
    $windowsBuild += "--dart-define=STUDIO_WINDOWS_EXTERNAL_MEDIA_FOLDER=$($mediaPin.directory)"
  }
  $env:PATH = "$mediaRoot;$env:PATH"
  if ($externalMedia) {
    foreach ($name in @('ffmpeg.exe','ffprobe.exe')) {
      if ((Get-Command $name -CommandType Application).Source -ne (Join-Path $mediaRoot $name)) {
        throw 'Qualification did not resolve the exact reviewed media executable.'
      }
    }
  }
  Push-Location $repo
  try {
    Invoke-Checked $flutter @('pub','get','--enforce-lockfile')
    Invoke-Checked $flutter @('analyze','--no-pub')
    foreach ($package in @('packages/core','packages/database','packages/storage','packages/media','packages/telegram','packages/stream_services','engines/windows')) {
      Push-Location (Join-Path $repo $package)
      try { Invoke-Checked $dart @('test','--compiler=source','--concurrency=1','test') } finally { Pop-Location }
    }
    Push-Location (Join-Path $repo 'apps/studio')
    try {
      Invoke-Checked $flutter @('test','--no-pub')
      Invoke-Checked $flutter $windowsBuild
    } finally { Pop-Location }
  } finally { Pop-Location }
  $release = Join-Path $repo 'apps\studio\build\windows\x64\runner\Release'
  if (!(Test-Path -LiteralPath $release -PathType Container)) { throw 'Flutter did not produce the expected Windows release directory.' }
  Copy-Item -Path (Join-Path $release '*') -Destination $stage -Recurse
  if ($DiscordVoice) {
    $voice = Join-Path $repo 'engines\discord_voice'
    $voiceTarget = Join-Path $voice 'target'
    Invoke-Checked (Get-Command cargo -ErrorAction Stop).Source @(
      '+1.95.0','rustc','--locked','--release','--lib','--crate-type','cdylib',
      '--target','x86_64-pc-windows-msvc','--target-dir',$voiceTarget,
      '--manifest-path',(Join-Path $voice 'Cargo.toml')
    )
    Copy-Item -LiteralPath (Join-Path $voiceTarget 'x86_64-pc-windows-msvc\release\studio_voice.dll') -Destination $stage
  }
  # App-local Microsoft C++ runtime avoids requiring an administrative runtime
  # installer on the user's machine. Supply the licensed VS redistributable CRT
  # folder, not arbitrary system DLL copies. Hashes enter the release manifest.
  foreach ($runtimeName in @('msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll')) {
    $runtimeFile = Join-Path ([IO.Path]::GetFullPath($VisualCRuntimeDirectory)) $runtimeName
    if (!(Test-Path -LiteralPath $runtimeFile -PathType Leaf)) { throw 'The app-local Visual C++ runtime is incomplete.' }
    $runtimeSignature = Get-AuthenticodeSignature -LiteralPath $runtimeFile
    if ($runtimeSignature.Status -ne 'Valid' -or $runtimeSignature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') { throw 'A Visual C++ runtime file does not have a valid Microsoft signature.' }
    Copy-Item -LiteralPath $runtimeFile -Destination (Join-Path $stage $runtimeName)
  }
  foreach ($requiredNative in @('media_workspace_launcher.exe','tools\recording_engine_probe.exe')) {
    if (!(Test-Path -LiteralPath (Join-Path $stage $requiredNative) -PathType Leaf)) { throw 'A required compiled Windows helper is missing.' }
  }
  $tools = Join-Path $stage 'tools'
  New-Item -ItemType Directory -Force -Path $tools | Out-Null
  $maintenanceBuild = Join-Path $stage '.maintenance-build'
  Invoke-Checked $dart @('build','cli','--root-package','studio_windows','--target',(Join-Path $repo 'apps\studio\bin\engine_maintenance.dart'),'--output',$maintenanceBuild)
  $maintenanceBundle = Join-Path $maintenanceBuild 'bundle'
  if (!(Test-Path -LiteralPath (Join-Path $maintenanceBundle 'bin\engine_maintenance.exe'))) { throw 'The native maintenance CLI bundle was not produced.' }
  Move-Item -LiteralPath $maintenanceBundle -Destination (Join-Path $tools 'engine-maintenance')
  Remove-Item -LiteralPath $maintenanceBuild -Recurse -Force
  foreach ($relative in $verified.Keys) {
    $destination = Join-Path $tools $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
    Copy-Item -LiteralPath $verified[$relative].Source -Destination $destination
    if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant() -ne $verified[$relative].Sha256) { throw 'Media copy integrity verification failed.' }
  }
  if ($externalMedia) {
    Copy-Item -LiteralPath $mediaProvisioner -Destination $tools
    Copy-Item -LiteralPath $mediaPinPath -Destination $tools
    foreach ($name in @('ffmpeg.exe','ffprobe.exe','ffplay.exe','release-manifest.json')) {
      if (Test-Path -LiteralPath (Join-Path $tools $name)) { throw 'External media qualification cannot redistribute publisher media files.' }
    }
  } else {
    Copy-Item -LiteralPath $MediaManifest -Destination (Join-Path $tools 'release-manifest.json')
  }
  foreach ($script in @('windows-engine.ps1','windows-engine-policy.ps1','windows-firewall.ps1','windows-segment-watchdog.lua')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $script) -Destination (Join-Path $tools $script)
  }
  foreach ($document in @('LICENSE','THIRD_PARTY_NOTICES.md','SECURITY.md','IMPLEMENTATION_STATUS.md','USER_GUIDE.md')) {
    Copy-Item -LiteralPath (Join-Path $repo $document) -Destination (Join-Path $stage $document)
  }
  foreach ($runtimeName in @('msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll')) {
    $runtimeSource = Join-Path $stage $runtimeName
    $runtimeTarget = Join-Path $tools $runtimeName
    if ((Test-Path -LiteralPath $runtimeTarget) -and (Get-FileHash -LiteralPath $runtimeTarget).Hash -ne (Get-FileHash -LiteralPath $runtimeSource).Hash) { throw 'Media tools and native helper require conflicting C++ runtime files.' }
    Copy-Item -LiteralPath $runtimeSource -Destination $runtimeTarget -Force
    Copy-Item -LiteralPath $runtimeSource -Destination (Join-Path (Join-Path $tools 'engine-maintenance\bin') $runtimeName) -Force
  }
  $maintenanceExecutable = Get-ReleaseFile $stage 'tools/engine-maintenance/bin/engine_maintenance.exe'
  $maintenance = [Diagnostics.Process]::new()
  try {
    $maintenance.StartInfo.FileName = $maintenanceExecutable
    $maintenance.StartInfo.Arguments = '--version'
    $maintenance.StartInfo.UseShellExecute = $false
    $maintenance.StartInfo.CreateNoWindow = $true
    $maintenance.StartInfo.RedirectStandardOutput = $true
    if (!$maintenance.Start()) { throw 'The native maintenance CLI did not launch.' }
    if (!$maintenance.WaitForExit(10000)) { $maintenance.Kill(); throw 'The maintenance CLI version check timed out.' }
    if ($maintenance.ExitCode -ne 0 -or $maintenance.StandardOutput.ReadToEnd().Trim() -cne 'studio-engine-maintenance-v1') {
      throw 'The qualified maintenance CLI did not report its expected identity.'
    }
  } finally { $maintenance.Dispose() }
  $maintenanceIdentity = @{
    schemaVersion = 1
    runtimeProbePassed = $true
    executableSha256 = (Get-FileHash -LiteralPath $maintenanceExecutable -Algorithm SHA256).Hash.ToLowerInvariant()
    libraries = @(Get-MaintenanceBundleLibraries $stage)
  }
  $tdlibReceipt = $null
  if ($null -ne $tdlibInput) {
    $tdlibCopied = Copy-TdlibPayload $tdlibInput.Root (Join-Path $tools 'tdlib')
    Assert-TdlibRuntime $tdlibCopied.Root $stage
    $tdlibReceipt = @{
      version = $tdlibCopied.TdlibVersion; revision = $tdlibCopied.TdlibRevision
      receiptSha256 = $tdlibCopied.ReceiptSha256; fileCount = $tdlibCopied.FileCount
      runtimeProbePassed = $true
    }
  }
  # Verify the packaged executables launch; this also detects missing DLLs in
  # ordinary configurations. It is not a full native dependency/security audit.
  $mediaTestRoot = if ($externalMedia) { $mediaRoot } else { $tools }
  Invoke-Checked (Join-Path $mediaTestRoot 'ffmpeg.exe') @('-version')
  Invoke-Checked (Join-Path $mediaTestRoot 'ffprobe.exe') @('-version')
  if ($externalMedia) { Remove-Item -LiteralPath $mediaRoot -Recurse -Force }
  $helper = [Diagnostics.Process]::new()
  $helper.StartInfo = [Diagnostics.ProcessStartInfo]::new()
  $helper.StartInfo.FileName = Join-Path $tools 'recording_engine_probe.exe'
  $helper.StartInfo.Arguments = '--version'
  $helper.StartInfo.UseShellExecute = $false
  $helper.StartInfo.CreateNoWindow = $true
  $helper.StartInfo.RedirectStandardOutput = $true
  $helper.StartInfo.RedirectStandardError = $true
  if (!$helper.Start()) { throw 'The recording helper did not launch.' }
  if (!$helper.WaitForExit(10000)) { $helper.Kill(); throw 'The recording helper version check timed out.' }
  $helperVersion = $helper.StandardOutput.ReadToEnd() | ConvertFrom-Json
  if ($helper.ExitCode -ne 0 -or $helperVersion.schemaVersion -ne 1 -or $helperVersion.helperVersion -ne '1' -or $helperVersion.obsVersion -ne '33.0.3') { throw 'Unexpected native recording helper version.' }
  $helper.Dispose()
  $sourceAfter = (& $python (Join-Path $PSScriptRoot 'distribution_sources.py') --fingerprint-only)
  if ($LASTEXITCODE -ne 0 -or $sourceAfter -ne $sourceBefore) { throw 'Source changed during qualification/build. Inspect generated changes and rebuild.' }
  $receiptMediaVersion = if ($externalMedia) { $mediaPin.version } else { $manifest.version }
  $receiptMediaManifestPath = if ($externalMedia) { $mediaPinPath } else { $MediaManifest }
  $receipt = @{
    sourceFingerprint = $sourceAfter
    schemaVersion = 1
    kind = 'unsigned-development-distribution'
    builtUtc = [DateTime]::UtcNow.ToString('o')
    flutterVersion = $toolchain.flutterVersion
    flutterRevision = $toolchain.flutterRevision
    appVersion = (Get-Item -LiteralPath (Join-Path $stage 'studio_app.exe')).VersionInfo.ProductVersion
    appFileVersion = (Get-Item -LiteralPath (Join-Path $stage 'studio_app.exe')).VersionInfo.FileVersion
    visualCRuntimeVersion = (Get-Item -LiteralPath (Join-Path $stage 'vcruntime140.dll')).VersionInfo.FileVersion
    mediaVersion = $receiptMediaVersion
    mediaManifestSha256 = (Get-FileHash -LiteralPath $receiptMediaManifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
    accountFeatures = $accountFeatures
    tdlib = $tdlibReceipt
    maintenanceBundle = $maintenanceIdentity
    acceptance = 'Source/tests/build qualification only; hardware, signing, installer and long-session acceptance remain separate.'
  }
  if ($externalMedia) {
    $receipt.mediaDelivery = 'upstream-download-v1'
    $receipt.mediaArchiveSha256 = $mediaPin.archiveSha256
  }
  $receipt | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $stage 'BUILD_RECEIPT.json')
  if (Test-Path -LiteralPath $output) { throw 'The output directory was created by another process. Choose a different path.' }
  Move-Item -LiteralPath $stage -Destination $output
  Write-Output "Unsigned developer distribution: $output"
  Write-Output 'OBS is provisioned separately by the managed engine setup; this directory is not a verified end-user installer.'
  if ($externalMedia) {
    Write-Output 'The installer must provision verified FFmpeg from its publisher. This payload contains no FFmpeg binaries.'
  } else {
    Write-Output 'Review FFmpeg source/license obligations before distribution.'
  }
  Write-Output 'Review OBS source availability, code signing, firewall setup and the physical acceptance checklist before distribution.'
} finally {
  $env:PATH = $previousPath
  # Only delete this invocation's generated staging directory; never user media.
  if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
