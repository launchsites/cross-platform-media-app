# Keep CMake and MSBuild tracker files below the legacy Windows path limit.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Destination)
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Windows build host required.' }
$manifest = Join-Path $PSScriptRoot '..\engines\discord_voice\Cargo.toml'
$target = Join-Path ([IO.Path]::GetTempPath()) ('sv-' + [IO.Path]::GetRandomFileName())
$null = New-Item -ItemType Directory -Path $target
try {
  & cargo +1.95.0 rustc --locked --release --lib --crate-type cdylib --target x86_64-pc-windows-msvc --target-dir $target --manifest-path $manifest
  if ($LASTEXITCODE -ne 0) { throw 'Windows voice build failed.' }
  $dll = Join-Path $target 'x86_64-pc-windows-msvc\release\studio_voice.dll'
  Copy-Item -LiteralPath $dll -Destination (Join-Path $Destination 'studio_voice.dll')
} finally {
  Remove-Item -LiteralPath $target -Recurse -Force
}
