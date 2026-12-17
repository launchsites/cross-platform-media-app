# Build a per-user installer and offline update payload from qualified native files.
[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$QualifiedDistribution,
  [Parameter(Mandatory=$true)][string]$Version,
  [Parameter(Mandatory=$true)][string]$InnoCompiler,
  [Parameter(Mandatory=$true)][string]$OutputDirectory,
  [string]$SigningCertificateThumbprint,
  [uri]$TimestampServer,
  [switch]$AllowUnsignedDevelopment,
  [int]$MinimumDatabaseSchema = 1,
  [int]$MaximumDatabaseSchema = 3
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Windows is required to package the native application.' }
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
. (Join-Path $repo 'packaging\windows\tdlib-payload.ps1')
Assert-ReleaseVersion $Version
$inputRoot = [IO.Path]::GetFullPath($QualifiedDistribution)
Assert-NoReparsePath $inputRoot
$receipt = Import-PowerShellDataFile -LiteralPath (Join-Path $repo 'packaging\windows\toolchain.psd1')
$compiler = Get-Item -LiteralPath $InnoCompiler
Assert-NoReparsePath $compiler.FullName
# ISCC loads the actual compiler engine from ISCmplr.dll. The launcher's
# ProductVersion resource does not identify that engine. Inno Setup 7 exposes
# its active version directly through the documented --version switch.
if ($compiler.Name -ine 'ISCC.exe') { throw 'Supply the Inno Setup command-line compiler.' }
$engineVersion = (& $compiler.FullName --version | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $engineVersion -cne $receipt.InnoSetupVersion) {
  throw "Expected Inno Setup engine $($receipt.InnoSetupVersion), got '$engineVersion'."
}
$buildReceipt = Get-Content -Raw -LiteralPath (Join-Path $inputRoot 'BUILD_RECEIPT.json') | ConvertFrom-Json
if ($buildReceipt.schemaVersion -ne 1 -or $buildReceipt.kind -ne 'unsigned-development-distribution') { throw 'Supply the qualified output of scripts/build-windows.ps1.' }
$externalMedia = $buildReceipt.PSObject.Properties.Name -contains 'mediaDelivery'
if ($externalMedia) {
  if ($buildReceipt.mediaDelivery -cne 'upstream-download-v1') { throw 'Unsupported media delivery mode.' }
  $mediaPin = Get-ReleaseFile $inputRoot 'tools/windows-media-tools.json'
  $compilerPin = Join-Path $PSScriptRoot 'windows-media-tools.json'
  $pin = Get-Content -Raw -LiteralPath $compilerPin | ConvertFrom-Json
  $pinHash = (Get-FileHash -LiteralPath $compilerPin -Algorithm SHA256).Hash
  $mediaProvisioner = Get-ReleaseFile $inputRoot 'tools/windows-media-tools.ps1'
  if ((Get-FileHash -LiteralPath $mediaPin -Algorithm SHA256).Hash -ne $pinHash -or
      $buildReceipt.mediaManifestSha256 -ne $pinHash -or
      $buildReceipt.mediaVersion -cne $pin.version -or
      $buildReceipt.mediaArchiveSha256 -ne $pin.archiveSha256 -or
      (Get-FileHash -LiteralPath $mediaProvisioner -Algorithm SHA256).Hash -ne
      (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'windows-media-tools.ps1') -Algorithm SHA256).Hash) {
    throw 'The online media source or helper differs from the reviewed qualification.'
  }
}
$telegramConfigured = $false
if ($buildReceipt.PSObject.Properties.Name -contains 'accountFeatures') {
  if ($buildReceipt.accountFeatures.telegram -isnot [bool]) { throw 'The account feature receipt is invalid.' }
  $telegramConfigured = $buildReceipt.accountFeatures.telegram
}
$tdlibRoot = Join-Path $inputRoot 'tools\tdlib'
$hasTdlib = Test-Path -LiteralPath $tdlibRoot -PathType Container
if ($telegramConfigured -and !$hasTdlib) { throw 'The qualified Telegram build is missing its pinned TDLib runtime.' }
if ($hasTdlib) {
  $tdlibPayload = Assert-TdlibPayload $tdlibRoot
  if ($buildReceipt.PSObject.Properties.Name -notcontains 'tdlib' -or $null -eq $buildReceipt.tdlib -or
      $buildReceipt.tdlib.runtimeProbePassed -ne $true -or
      $buildReceipt.tdlib.version -cne $tdlibPayload.TdlibVersion -or
      $buildReceipt.tdlib.revision -cne $tdlibPayload.TdlibRevision -or
      $buildReceipt.tdlib.receiptSha256 -ne $tdlibPayload.ReceiptSha256 -or
      $buildReceipt.tdlib.fileCount -ne $tdlibPayload.FileCount) {
    throw 'TDLib payload identity differs from native build qualification. Rebuild before packaging.'
  }
} elseif ($buildReceipt.PSObject.Properties.Name -contains 'tdlib' -and $null -ne $buildReceipt.tdlib) {
  throw 'The qualified TDLib payload has been removed.'
}
$appVersion = (Get-Item -LiteralPath (Join-Path $inputRoot 'studio_app.exe')).VersionInfo
$appVersionParts = @($appVersion.FileMajorPart,$appVersion.FileMinorPart,$appVersion.FileBuildPart,$appVersion.FilePrivatePart)
$releaseVersionParts = $Version.Split('.')
for ($index = 0; $index -lt $releaseVersionParts.Count; $index++) {
  if ([int]$releaseVersionParts[$index] -ne $appVersionParts[$index]) { throw 'The release version does not match the qualified application version resource.' }
}
if (!$buildReceipt.appVersion -or $buildReceipt.appVersion -ne $appVersion.ProductVersion -or $buildReceipt.appFileVersion -ne $appVersion.FileVersion) { throw 'Application version metadata differs from the qualification receipt. Rebuild before packaging.' }
$python = (Get-Command python -ErrorAction Stop).Source
$sourceFingerprint = (& $python (Join-Path $PSScriptRoot 'distribution_sources.py') --fingerprint-only)
if ($LASTEXITCODE -ne 0 -or !$buildReceipt.sourceFingerprint -or $sourceFingerprint -ne $buildReceipt.sourceFingerprint) { throw 'Source no longer matches the qualified build receipt. Rebuild before packaging.' }
$brand = Get-Content -Raw -LiteralPath (Join-Path $repo 'branding\brand.json') | ConvertFrom-Json
foreach ($label in @($brand.displayName,$brand.installerPublisher)) {
  if (!$label -or $label -match '["\x00-\x1f{};]') { throw 'Branding contains unsupported installer syntax.' }
}
$certificate = $null
if ($SigningCertificateThumbprint) {
  if ($SigningCertificateThumbprint -notmatch '^[a-fA-F0-9]{40}$' -or !$TimestampServer -or $TimestampServer.Scheme -ne 'https') { throw 'Supply an exact certificate thumbprint and a reviewed HTTPS timestamp server.' }
  $certificate = Get-Item -LiteralPath "Cert:\CurrentUser\My\$SigningCertificateThumbprint"
  if (!$certificate.HasPrivateKey) { throw 'The signing certificate has no private key.' }
} elseif (!$AllowUnsignedDevelopment) { throw 'Signing is required unless unsigned development output is explicitly requested.' }
$output = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $output) { throw 'Choose a new output directory.' }
$parent = Split-Path -Parent $output
New-Item -ItemType Directory -Force -Path $parent | Out-Null
$stage = Join-Path $parent ('.installer-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
try {
  $payload = Join-Path $stage 'payload'
  New-Item -ItemType Directory -Path $payload | Out-Null
  foreach ($item in Get-ChildItem -LiteralPath $inputRoot -Recurse -Force) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Release inputs cannot contain links or junctions.' }
    if ($externalMedia -and !$item.PSIsContainer -and
        $item.Name -match '^(?:(?:ffmpeg|ffprobe|ffplay)\.exe|ffmpeg.*\.(?:zip|7z)|release-manifest\.json)$') {
      throw 'The upstream-download release cannot include redistributable media inputs.'
    }
  }
  Copy-Item -Path (Join-Path $inputRoot '*') -Destination $payload -Recurse
  & $python (Join-Path $PSScriptRoot 'distribution_sources.py') --output (Join-Path $stage 'project-source.zip') --notices-directory (Join-Path $payload 'THIRD_PARTY_LICENSES') --dependency-source-output (Join-Path $stage 'dependency-source.zip')
  if ($LASTEXITCODE -ne 0) { throw 'Project source/dependency licence collection failed.' }
  if ($hasTdlib) {
    Copy-TdlibNotices (Join-Path $payload 'tools\tdlib') (Join-Path $payload 'THIRD_PARTY_LICENSES\native\TDLib')
  }
  $maintenance = Join-Path $stage 'maintenance'
  New-Item -ItemType Directory -Path $maintenance | Out-Null
  $maintenanceIdentity = $null
  if ($buildReceipt.PSObject.Properties.Name -contains 'maintenanceBundle') {
    $maintenanceIdentity = Assert-MaintenanceBuildReceipt $payload $buildReceipt.maintenanceBundle
  }
  foreach ($name in @('update-apply.ps1','update-rollback.ps1')) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $maintenance }
  foreach ($name in @('update-common.ps1','install-guard.ps1')) { Copy-Item -LiteralPath (Join-Path $repo "packaging\windows\$name") -Destination $maintenance }
  function Sign-ReleaseFile([string]$Path) {
    if ($null -eq $certificate) { return }
    $signed = Set-AuthenticodeSignature -LiteralPath $Path -Certificate $certificate -HashAlgorithm SHA256 -TimestampServer $TimestampServer.AbsoluteUri
    if ($signed.Status -ne 'Valid') { throw 'Code signing failed.' }
  }
  foreach ($item in Get-ChildItem -LiteralPath $maintenance -Filter '*.ps1') { Sign-ReleaseFile $item.FullName }
  foreach ($relative in @('studio_app.exe','media_workspace_launcher.exe','tools/recording_engine_probe.exe','tools/engine-maintenance/bin/engine_maintenance.exe','tools/windows-engine.ps1','tools/windows-engine-policy.ps1','tools/windows-firewall.ps1')) {
    Sign-ReleaseFile (Get-ReleaseFile $payload $relative)
  }
  if ($externalMedia) { Sign-ReleaseFile (Get-ReleaseFile $payload 'tools/windows-media-tools.ps1') }
  $libraryRoot = Join-Path $payload 'tools\engine-maintenance\lib'
  if (Test-Path -LiteralPath $libraryRoot -PathType Container) {
    foreach ($library in Get-ChildItem -LiteralPath $libraryRoot -Filter '*.dll' -File -Recurse) {
      Sign-ReleaseFile $library.FullName
    }
  }
  $lines = [Collections.Generic.List[string]]::new()
  $lines.Add('@{'); $lines.Add('SchemaVersion = 1'); $lines.Add("ProductId = 'media.workspace.desktop'")
  $lines.Add("Version = '$Version'"); $lines.Add("MinimumDatabaseSchema = $MinimumDatabaseSchema"); $lines.Add("MaximumDatabaseSchema = $MaximumDatabaseSchema")
  if ($externalMedia) { $lines.Add("MediaDelivery = 'upstream-download-v1'") }
  if ($null -ne $maintenanceIdentity) {
    $lines.Add('MaintenanceLibraries = @(')
    foreach ($path in $maintenanceIdentity.LibraryPaths) {
      $safePath = $path.Replace("'","''")
      $lines.Add("'$safePath'")
    }
    $lines.Add(')')
  }
  $lines.Add('Files = @(')
  foreach ($file in Get-ChildItem -LiteralPath $payload -Recurse -File | Sort-Object FullName) {
    $relative = $file.FullName.Substring($payload.Length + 1).Replace('\','/')
    $null = Get-ReleaseFile $payload $relative
    $safe = $relative.Replace("'","''")
    $digest = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $lines.Add("@{ Path = '$safe'; Size = $($file.Length); Sha256 = '$digest' }")
  }
  $lines.Add(')'); $lines.Add('}')
  $manifestPath = Join-Path $payload 'RELEASE.psd1'
  [IO.File]::WriteAllLines($manifestPath,$lines,[Text.UTF8Encoding]::new($true))
  Sign-ReleaseFile $manifestPath
  $null = Assert-ReleaseTree $payload $SigningCertificateThumbprint -AllowUnsignedDevelopment:(!$certificate)
  Copy-Item -LiteralPath (Join-Path $repo 'packaging\windows\studio.iss') -Destination $stage
  $installerOutput = Join-Path $stage 'output'
  New-Item -ItemType Directory -Path $installerOutput | Out-Null
  $args = @("/DPayloadRoot=$payload","/DReleaseVersion=$Version","/DBrandName=$($brand.displayName)","/DPublisher=$($brand.installerPublisher)","/DOutputRoot=$installerOutput","/DInstallerIcon=$(Join-Path $repo 'apps\studio\windows\runner\resources\app_icon.ico')")
  if ($externalMedia) { $args += '/DExternalMedia=yes' }
  if ($certificate) { $args += "/DSigningThumbprint=$SigningCertificateThumbprint" } else { $args += '/DDevelopmentUnsigned=yes' }
  & $compiler.FullName @args (Join-Path $stage 'studio.iss')
  if ($LASTEXITCODE -ne 0) { throw 'Inno Setup compilation failed.' }
  $installer = Join-Path $installerOutput "media-workspace-$Version-windows-x64.exe"
  if (!(Test-Path -LiteralPath $installer)) { throw 'The expected installer was not produced.' }
  Sign-ReleaseFile $installer
  Compress-Archive -Path (Join-Path $payload '*') -DestinationPath (Join-Path $installerOutput "media-workspace-$Version-payload.zip") -CompressionLevel Optimal
  Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $installerOutput 'RELEASE.psd1')
  Copy-Item -LiteralPath (Join-Path $stage 'project-source.zip') -Destination (Join-Path $installerOutput 'project-source.zip')
  Copy-Item -LiteralPath (Join-Path $stage 'dependency-source.zip') -Destination (Join-Path $installerOutput 'dependency-source.zip')
  $hashes = Get-ChildItem -LiteralPath $installerOutput -File | ForEach-Object { @{name=$_.Name;sha256=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant();bytes=$_.Length} }
  @{schemaVersion=1;productId='media.workspace.desktop';version=$Version;signingThumbprint=$SigningCertificateThumbprint;innoVersion=$receipt.InnoSetupVersion;innoCompilerSha256=(Get-FileHash -LiteralPath $compiler.FullName -Algorithm SHA256).Hash.ToLowerInvariant();sourceFingerprint=$sourceFingerprint;files=@($hashes);targetAcceptance='Unverified until clean-machine install, upgrade, rollback and recording hardware tests pass.'} | ConvertTo-Json -Depth 6 | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $installerOutput 'ARTIFACTS.json')
  Move-Item -LiteralPath $installerOutput -Destination $output
  Write-Output "Installer and offline payload produced: $output"
} finally {
  if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
