# Build a private, unsigned rehearsal installer on a disposable Windows build host.
# The hosted path has no account configuration. Only use registered app inputs locally.
[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$WorkDirectory,
  [string]$AccountConfiguration,
  [string]$TdlibDirectory,
  [string]$ExternalMediaArchive,
  [string]$InnoCompiler
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Use a Windows x64 build host.' }
if ($env:STUDIO_ACCOUNT_CONFIG) { throw 'Unset STUDIO_ACCOUNT_CONFIG. Use an explicit local input only.' }
if ($env:GITHUB_ACTIONS -and ($AccountConfiguration -or $TdlibDirectory)) {
  throw 'Hosted installer rehearsals must be unconfigured.'
}
if ([bool]$AccountConfiguration -ne [bool]$TdlibDirectory) {
  throw 'For Telegram supply both the private app registration and the pinned TDLib payload.'
}
$work = [IO.Path]::GetFullPath($WorkDirectory)
if (Test-Path -LiteralPath $work) { throw 'Choose a new workspace outside the checkout.' }
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..')).TrimEnd('\') + '\'
if (($work + '\').StartsWith($repo,[StringComparison]::OrdinalIgnoreCase)) { throw 'Use a workspace outside the checkout.' }
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ($LASTEXITCODE -ne 0 -or !$vs) { throw 'Install Visual Studio 2022 C++ x64 tools.' }
$crt = Get-ChildItem -LiteralPath (Join-Path $vs 'VC\Redist\MSVC') -Directory |
  Where-Object Name -Match '^\d+\.\d+\.\d+$' |
  Sort-Object { [version]$_.Name } -Descending |
  ForEach-Object { Join-Path $_.FullName 'x64\Microsoft.VC143.CRT' } |
  Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -First 1
if (!$crt) { throw 'Missing licensed Visual Studio x64 redistributable directory.' }
New-Item -ItemType Directory -Path $work | Out-Null
function Get-PinnedInput([uri]$Url,[string]$Hash,[string]$File) {
  if ($Url.Scheme -ne 'https' -or $Hash -notmatch '^[a-fA-F0-9]{64}$') { throw 'Invalid download pin.' }
  Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $File -TimeoutSec 300
  if ((Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash -ne $Hash) { throw 'Installer input digest mismatch.' }
}
if (!$ExternalMediaArchive) {
  $media = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'windows-media-tools.json') | ConvertFrom-Json
  $ExternalMediaArchive = Join-Path $work 'media.zip'
  Get-PinnedInput $media.url $media.archiveSha256 $ExternalMediaArchive
}
if (!$InnoCompiler) {
  $setup = Join-Path $work 'inno.exe'
  Get-PinnedInput 'https://github.com/jrsoftware/issrc/releases/download/is-7_1_1/innosetup-7.1.1-x64.exe' '8a5a6711c3766a6e5fb74f280ba0e3551e719ce94538d901fdbd1f8f9920b3f0' $setup
  if ((Get-AuthenticodeSignature -LiteralPath $setup).Status -ne 'Valid') { throw 'Invalid compiler installer signature.' }
  $dir = Join-Path $work 'compiler'
  $process = Start-Process -Wait -PassThru -FilePath $setup -ArgumentList @('/CURRENTUSER','/VERYSILENT','/NORESTART','/SUPPRESSMSGBOXES','/NOICONS',('/DIR="' + $dir + '"'))
  if ($process.ExitCode -ne 0) { throw 'Inno Setup installation failed.' }
  $InnoCompiler = Join-Path $dir 'ISCC.exe'
}
$dist = Join-Path $work 'qualified'
& (Join-Path $PSScriptRoot 'build-windows.ps1') -ExternalMediaArchive $ExternalMediaArchive -VisualCRuntimeDirectory $crt -OutputDirectory $dist -AccountConfiguration $AccountConfiguration -TdlibDirectory $TdlibDirectory
$receipt = Get-Content -Raw -LiteralPath (Join-Path $dist 'BUILD_RECEIPT.json') | ConvertFrom-Json
if ($receipt.accountFeatures.telegram -ne [bool]$AccountConfiguration) { throw 'Unexpected Telegram build state.' }
$file = (Get-Item -LiteralPath (Join-Path $dist 'studio_app.exe')).VersionInfo
$version = $file.FileMajorPart,$file.FileMinorPart,$file.FileBuildPart,$file.FilePrivatePart -join '.'
$output = Join-Path $work 'installer'
& (Join-Path $PSScriptRoot 'package-windows.ps1') -QualifiedDistribution $dist -Version $version -InnoCompiler $InnoCompiler -OutputDirectory $output -AllowUnsignedDevelopment
$installer = Get-Item -LiteralPath (Join-Path $output "media-workspace-$version-windows-x64.exe")
$index = Get-Content -Raw -LiteralPath (Join-Path $output 'ARTIFACTS.json') | ConvertFrom-Json
$entries = @($index.files | Where-Object name -EQ $installer.Name)
if ($entries.Count -ne 1 -or $entries[0].sha256 -ne (Get-FileHash -LiteralPath $installer.FullName -Algorithm SHA256).Hash) { throw 'Installer receipt mismatch.' }
Write-Output "Unsigned development installer verified against packaging receipt: $($installer.Name)"
