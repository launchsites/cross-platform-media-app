# Generic pinned dependency only: no application registration, account or Flutter.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_OS -cne 'Windows' -or ![Environment]::Is64BitProcess -or $env:PROCESSOR_ARCHITECTURE -cne 'AMD64') { throw 'Requires the ordinary Windows x64 GitHub runner.' }
if ($env:GITHUB_REF -cne 'refs/heads/qa/windows-tdlib-native-20261217') { throw 'Dedicated dependency branch only.' }
$td = 'd18edaa2992e9caf2968d44b5fb8bec52ebd1e66'
$vcpkg = '96ac27bee4d2dbb244f9216289b1666d35f6714b'
$pins = @{
  'scripts/build-tdlib.ps1'='7cb71a6cb7644bd2c0c8b35f64c17e5207f576f4d0857dcef1cb4751081d43f0'
  'packaging/windows/tdlib-payload.ps1'='7e7b7cdf9132eb7cce308a0db180b678cdebc905839d0f8ef3ba87438f50a4d9'
  'packaging/windows/update-common.ps1'='91d65a1a98fd01393dcc541d53a6fb27a763c2b51e23d506285d7fc03f51565d'
}
if (!$env:RUNNER_TEMP -or ![IO.Path]::IsPathRooted($env:RUNNER_TEMP)) { throw 'Runner scratch is unavailable.' }
$bundle = Join-Path $env:RUNNER_TEMP 'studio-tdlib-artifact'
$work = Join-Path $env:RUNNER_TEMP 'studio-tdlib-build'
if ((Test-Path -LiteralPath $bundle) -or (Test-Path -LiteralPath $work)) { throw 'Preserve prior scratch; fresh runner folders required.' }
New-Item -ItemType Directory -Path $bundle | Out-Null
$payload = Join-Path $bundle 'payload'
$started = [DateTime]::UtcNow.ToString('o')
$passed = $false; $failure = $null; $transcript = $false; $crtMetadata = @(); $vsVersion = $null; $pinChecks = @(); $autoCrlf = $null
function Native([string]$Exe,[string[]]$Arguments) {
  & $Exe @Arguments
  if ($LASTEXITCODE -ne 0) { throw 'Native build/provenance command failed; preserve logs.' }
}
function Signed-Amd64([string]$File) {
  $item = Get-Item -LiteralPath $File -Force
  if ($item -isnot [IO.FileInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Installed runtime must be an ordinary file.' }
  $sig = Get-AuthenticodeSignature -LiteralPath $File
  if ($sig.Status -ne 'Valid' -or !$sig.SignerCertificate -or $sig.SignerCertificate.Subject -notmatch '(^|,\s*)(CN|O)=Microsoft Corporation(,|$)') { throw 'Installed Microsoft runtime signature invalid.' }
  $stream = [IO.File]::OpenRead($File); $reader = [IO.BinaryReader]::new($stream)
  try {
    if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5a4d) { throw 'Invalid PE.' }
    $stream.Position=0x3c; $offset=$reader.ReadUInt32()
    if ($offset -gt $stream.Length-24) { throw 'Invalid PE offset.' }
    $stream.Position=$offset
    if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x8664) { throw 'AMD64 runtime required.' }
  } finally { $reader.Dispose(); $stream.Dispose() }
  return @{name=$item.Name; bytes=$item.Length; sha256=(Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant(); signature='Valid Microsoft'; version=$item.VersionInfo.FileVersion}
}
try {
  Start-Transcript -LiteralPath (Join-Path $bundle 'build.log') -NoClobber | Out-Null; $transcript=$true
  # Preserve exact failed-byte diagnostics; do not normalize or bypass a pin.
  $autoCrlf = (& git -C $repo config --get core.autocrlf).Trim()
  if ($LASTEXITCODE -ne 0 -or $autoCrlf -cne 'false') { throw 'Exact-byte checkout process setting unavailable.' }
  $systemCrlf = & git -C $repo config --system --get core.autocrlf
  if ($LASTEXITCODE -eq 0) { Write-Output ('System core.autocrlf: '+$systemCrlf) }
  Write-Output ('Effective process core.autocrlf: '+$autoCrlf)
  foreach ($name in ($pins.Keys | Sort-Object)) {
    $actual = (Get-FileHash -LiteralPath (Join-Path $repo $name) -Algorithm SHA256).Hash.ToLowerInvariant()
    $pinChecks += @{path=$name;expectedSHA256=$pins[$name];actualSHA256=$actual;matched=($actual -ceq $pins[$name])}
    Write-Output ('Source helper '+$name+' expected='+$pins[$name]+' actual='+$actual)
  }
  if (@($pinChecks | Where-Object {!$_.matched}).Count -ne 0) { throw 'Reviewed source helper changed; exact path and digests retained.' }
  $vswhere=Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
  $vsraw = & $vswhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -format json
  if ($LASTEXITCODE -ne 0) { throw 'VS2022 C++ toolchain metadata failed.' }
  $instances=@(($vsraw -join "`n") | ConvertFrom-Json)
  if ($instances.Count -ne 1 -or !$instances[0].isComplete) { throw 'Complete VS2022 C++ installation required.' }
  $vs=$instances[0].installationPath; $vsVersion=$instances[0].installationVersion
  $redist=Join-Path $vs 'VC/Redist/MSVC'
  $versions=@(Get-ChildItem -LiteralPath $redist -Directory | Where-Object {$_.Name -match '^\d+\.\d+\.\d+(\.\d+)?$'} | Sort-Object {[version]$_.Name} -Descending)
  $runtime=$null
  foreach ($v in $versions) {
    $candidate=Join-Path $v.FullName 'x64/Microsoft.VC143.CRT'
    if (Test-Path -LiteralPath $candidate -PathType Container) { $runtime=$candidate; break }
  }
  if (!$runtime) { throw 'Legitimate installed VS release CRT unavailable; no System32 harvesting.' }
  foreach ($name in @('msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll')) { $crtMetadata += Signed-Amd64 (Join-Path $runtime $name) }
  Native 'git' @('--version'); Native 'cmake' @('--version')
  & (Join-Path $PSScriptRoot 'build-tdlib.ps1') -WorkDirectory $work -OutputDirectory $payload -Parallel 2
  . (Join-Path $repo 'packaging/windows/tdlib-payload.ps1')
  $verified=Assert-TdlibPayload $payload
  Assert-TdlibRuntime $payload $runtime
  $sources=Join-Path $bundle 'sources'; New-Item -ItemType Directory -Path $sources | Out-Null
  Native 'git' @('-C',(Join-Path $work 'tdlib-source'),'archive','--format=zip',('--output='+ (Join-Path $sources 'tdlib-source.zip')),$td)
  Native 'git' @('-C',(Join-Path $work 'vcpkg-source'),'archive','--format=zip',('--output='+ (Join-Path $sources 'vcpkg-source.zip')),$vcpkg)
  $passed=$true
} catch { $failure=$_ }
finally {
  if ($transcript) { Stop-Transcript | Out-Null }
  $receipt=@{
    schemaVersion=1; kind='generic-Windows-x64-TDLib-dependency-only'; passed=$passed
    startedUTC=$started; finishedUTC=[DateTime]::UtcNow.ToString('o'); failureClass=if($failure){$failure.Exception.GetType().Name}else{$null}
    applicationCommit=$env:GITHUB_SHA; runnerImage=$env:ImageOS; runnerImageVersion=$env:ImageVersion; visualStudioVersion=$vsVersion
    tdlibVersion='1.8.71'; tdlibRevision=$td; vcpkgRevision=$vcpkg; triplet='x64-windows-static-md'; parallel=2
    helperSHA256=$pins; sourceHelperChecks=$pinChecks; effectiveGitAutoCrlf=$autoCrlf; installedReleaseCRTMetadata=$crtMetadata; releaseCRTCopiedOrRedistributed=$false
    payloadInventoryVerified=$passed; fiveExportsAndNativeVersionCommitVerified=$passed; nativeLoggingDisabledBeforeVersionCheck=$passed
    sourceArchives='sources/tdlib-source.zip and sources/vcpkg-source.zip only on complete success'
    registrationConfigurationSupplied=$false; accountsOrSessionsOpened=$false; applicationBuilt=$false; flutterInstalled=$false
    windowsAppOrHardwareQualified=$false; buildDurationPromised=$false; failedAttemptMustNotBeUsedAsPayload=(!$passed)
  }
  $receipt | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $bundle 'QUALIFICATION.json') -Encoding utf8
  $manifest=@(Get-ChildItem -LiteralPath $bundle -Recurse -File | ForEach-Object {@{path=$_.FullName.Substring($bundle.Length+1).Replace('\','/');bytes=$_.Length;sha256=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()}})
  @{schemaVersion=1;files=$manifest;manifestDoesNotHashItself=$true} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $bundle 'ARTIFACT_SHA256.json') -Encoding utf8
}
if ($failure) { throw $failure }
if (!$passed) { throw 'Dependency qualification failed.' }
Write-Output 'Pinned generic TDLib payload and no-account native ABI check passed; no app/account acceptance implied.'
