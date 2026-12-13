[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$WorkDirectory,
  [Parameter(Mandatory = $true)][string]$OutputDirectory,
  [ValidateRange(1, 32)][int]$Parallel = 2
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
  throw 'TDLib Windows packaging requires Windows x64 and Visual Studio 2022 C++ tools.'
}
$tdRevision = 'd18edaa2992e9caf2968d44b5fb8bec52ebd1e66'
$tdVersion = '1.8.71'
$vcpkgRevision = '96ac27bee4d2dbb244f9216289b1666d35f6714b'
$work = [IO.Path]::GetFullPath($WorkDirectory)
$output = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $output) { throw 'Choose a new output folder; existing files are never replaced.' }
New-Item -ItemType Directory -Force -Path $work | Out-Null
function Invoke-Checked {
  param([string]$Program, [string[]]$Arguments)
  & $Program @Arguments
  if ($LASTEXITCODE -ne 0) { throw "$Program failed. The incomplete build has been retained for diagnostics." }
}
function Checkout-Pinned {
  param([string]$Repository, [string]$Revision, [string]$Destination)
  if (-not (Test-Path -LiteralPath $Destination)) {
    Invoke-Checked 'git' @('clone', '--filter=blob:none', '--no-checkout', $Repository, $Destination)
    Invoke-Checked 'git' @('-C', $Destination, 'fetch', '--depth', '1', 'origin', $Revision)
    Invoke-Checked 'git' @('-C', $Destination, 'checkout', '--detach', $Revision)
  }
  $actual = (& git -C $Destination rev-parse HEAD).Trim()
  if ($LASTEXITCODE -ne 0 -or $actual -ne $Revision) { throw 'The build checkout is not at its pinned revision.' }
  if (((Get-Item -LiteralPath $Destination -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Dependency checkouts must not be links or junctions.' }
  $changes = & git -C $Destination status --porcelain --untracked-files=normal
  if ($LASTEXITCODE -ne 0 -or $changes) { throw 'The dependency checkout contains local changes; preserve them and use a clean build folder.' }
}
$tdSource = Join-Path $work 'tdlib-source'
$vcpkgSource = Join-Path $work 'vcpkg-source'
$buildRoot = Join-Path $work ('.tdlib-build-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $buildRoot | Out-Null
$build = Join-Path $buildRoot 'build-windows-x64'
$install = Join-Path $buildRoot 'install-windows-x64'
$vcpkgInstalled = Join-Path $buildRoot 'vcpkg-installed'
Checkout-Pinned 'https://github.com/tdlib/td.git' $tdRevision $tdSource
Checkout-Pinned 'https://github.com/microsoft/vcpkg.git' $vcpkgRevision $vcpkgSource
Invoke-Checked (Join-Path $vcpkgSource 'bootstrap-vcpkg.bat') @('-disableMetrics')
Push-Location $work
try {
  Invoke-Checked (Join-Path $vcpkgSource 'vcpkg.exe') @(
    'install', '--classic', "--x-install-root=$vcpkgInstalled", 'openssl:x64-windows-static-md', 'zlib:x64-windows-static-md', 'gperf:x64-windows', '--clean-after-build'
  )
} finally { Pop-Location }
Invoke-Checked 'cmake' @(
  '-S', $tdSource, '-B', $build, '-G', 'Visual Studio 17 2022', '-A', 'x64',
  "-DCMAKE_TOOLCHAIN_FILE=$(Join-Path $vcpkgSource 'scripts/buildsystems/vcpkg.cmake')",
  "-DCMAKE_PROGRAM_PATH=$(Join-Path $vcpkgInstalled 'x64-windows/tools/gperf')",
  "-DVCPKG_INSTALLED_DIR=$vcpkgInstalled", "-DTD_GIT_COMMIT_HASH=$tdRevision", '-DOPENSSL_USE_STATIC_LIBS=TRUE',
  '-DVCPKG_TARGET_TRIPLET=x64-windows-static-md', "-DCMAKE_INSTALL_PREFIX=$install",
  '-DTD_INSTALL_STATIC_LIBRARIES=OFF', '-DTD_INSTALL_SHARED_LIBRARIES=ON', '-DBUILD_TESTING=OFF',
  '-DCMAKE_DISABLE_FIND_PACKAGE_Crc32c=TRUE', '-DTD_WITH_ABSEIL=OFF'
)
Invoke-Checked 'cmake' @('--build', $build, '--config', 'Release', '--target', 'install', '--parallel', "$Parallel")
$dll = Join-Path $install 'bin/tdjson.dll'
if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) { throw 'TDLib did not produce the expected tdjson.dll.' }
New-Item -ItemType Directory -Path $output | Out-Null
Copy-Item -LiteralPath $dll -Destination (Join-Path $output 'tdjson.dll')
Copy-Item -LiteralPath (Join-Path $install 'include') -Destination (Join-Path $output 'include') -Recurse
Copy-Item -LiteralPath (Join-Path $tdSource 'LICENSE_1_0.txt') -Destination (Join-Path $output 'TDLib-LICENSE.txt')
$notices = Join-Path $output 'dependency-notices'
New-Item -ItemType Directory -Path $notices | Out-Null
foreach ($dependency in @('openssl', 'zlib')) {
  $notice = Join-Path $vcpkgInstalled "x64-windows-static-md/share/$dependency/copyright"
  if (-not (Test-Path -LiteralPath $notice -PathType Leaf)) { throw 'A dependency licence notice is missing; the package is incomplete.' }
  Copy-Item -LiteralPath $notice -Destination (Join-Path $notices "$dependency.txt")
}
$files = @(Get-ChildItem -LiteralPath $output -Recurse -File | ForEach-Object {
  @{ path = $_.FullName.Substring($output.TrimEnd('\').Length + 1).Replace('\', '/'); bytes = $_.Length; sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
})
@{
  schemaVersion = 1; tdlibVersion = $tdVersion; tdlibRevision = $tdRevision;
  source = 'https://github.com/tdlib/td'; vcpkgRevision = $vcpkgRevision;
  triplet = 'x64-windows-static-md'; runtimePath = 'tools/tdlib/tdjson.dll';
  nativeBuildExecuted = $true; files = $files
} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $output 'Build Receipt.json') -Encoding utf8
Write-Output 'TDLib built. Package this folder under tools/tdlib and verify its DLL dependencies on a clean Windows installation.'
