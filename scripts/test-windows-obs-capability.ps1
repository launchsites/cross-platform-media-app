# CI diagnostic only: no OBS frontend, server, profiles, recordings or firewall changes.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
  throw 'This diagnostic requires actual Windows x64.'
}
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
if ($env:GITHUB_ACTIONS -cne 'true' -or [string]::IsNullOrWhiteSpace($env:GITHUB_WORKSPACE) -or
    ![string]::Equals($repo.TrimEnd('\'),[IO.Path]::GetFullPath($env:GITHUB_WORKSPACE).TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)) {
  throw 'This diagnostic is restricted to its checked-out GitHub Actions workspace.'
}
$root = Join-Path $repo 'build\qa-probe'
$receiptPath = Join-Path $root 'capability-result.json'
$receipt = [ordered]@{
  schemaVersion=1; qualified=$false; performanceVerified=$false
  recordingVerified=$false; captureHardwareVerified=$false
  scope='Hosted Windows x64 libobs capability diagnostic; no recording or hardware qualification'
  status='not-started'; obsVersion='33.0.3'; exitCode=$null; timedOut=$false
  stdout=''; stderr=''; stdoutTruncated=$false; stderrTruncated=$false
  runtime=@(); encoders=@(); sourceCommit=$env:GITHUB_SHA; runnerOS=$env:RUNNER_OS
}
function Assert-NoReparse([string]$Path) {
  $item=Get-Item -LiteralPath ([IO.Path]::GetFullPath($Path)) -Force
  while ($null -ne $item) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Diagnostic paths cannot contain reparse points.' }
    $item=if ($item -is [IO.DirectoryInfo]) { $item.Parent } else { $item.Directory }
  }
}
function Assert-Pe64([string]$Path) {
  Assert-NoReparse $Path
  $item=Get-Item -LiteralPath $Path -Force
  if ($item -isnot [IO.FileInfo] -or $item.Length -lt 256) { throw 'Expected a regular PE64 file.' }
  $stream=[IO.File]::OpenRead($Path)
  $reader=[IO.BinaryReader]::new($stream)
  try {
    if ($reader.ReadUInt16() -ne 0x5a4d) { throw 'Missing DOS header.' }
    $stream.Position=0x3c
    $offset=$reader.ReadUInt32()
    if ($offset -gt $stream.Length-26) { throw 'Invalid PE header offset.' }
    $stream.Position=$offset
    if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x8664) { throw 'Expected Windows AMD64 PE image.' }
    $stream.Position=$offset+24
    if ($reader.ReadUInt16() -ne 0x20b) { throw 'Expected PE32+ image.' }
  } finally { $reader.Dispose() }
}
function Assert-MicrosoftFile([string]$Path) {
  Assert-NoReparse $Path
  $signature=Get-AuthenticodeSignature -LiteralPath $Path
  if ($signature.Status -ne 'Valid' -or $null -eq $signature.SignerCertificate -or
      $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
    throw 'Trusted developer runtime input lacks a valid Microsoft signature.'
  }
}
function Save-Receipt {
  $receipt | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $receiptPath -Encoding utf8
  Write-Output ("OBS capability diagnostic: " + $receipt.status + '; performanceVerified=false')
}
function Missing-Prerequisite([string]$Reason) {
  $receipt.status='prerequisite-unavailable'
  $receipt['reason']=$Reason
  Save-Receipt
}
Assert-NoReparse $repo
if (Test-Path -LiteralPath $root) { throw 'Choose a fresh checkout: build/qa-probe already exists.' }
$buildParent=Split-Path -Parent $root
if (Test-Path -LiteralPath $buildParent) { Assert-NoReparse $buildParent }
$null=New-Item -ItemType Directory -Path $root
Assert-NoReparse $root
try {
  # Read installed Visual Studio redistributables; never copy Windows/System32 DLLs.
  $vswhere=Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
  if (!(Test-Path -LiteralPath $vswhere -PathType Leaf)) { Missing-Prerequisite 'Installed Visual Studio discovery tool missing.'; exit 0 }
  Assert-MicrosoftFile $vswhere
  $install=@(& $vswhere -latest -version '[17.0,18.0)' -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath)
  if ($LASTEXITCODE -ne 0) { throw 'Installed Visual Studio discovery failed.' }
  if ($install.Count -eq 0) { Missing-Prerequisite 'Visual Studio2022 C++ installation unavailable.'; exit 0 }
  if ($install.Count -ne 1 -or [string]::IsNullOrWhiteSpace($install[0])) { throw 'Ambiguous Visual Studio discovery result.' }
  Assert-NoReparse $install[0]
  $versionFile=Join-Path $install[0] 'VC\Auxiliary\Build\Microsoft.VCRedistVersion.default.txt'
  if (!(Test-Path -LiteralPath $versionFile -PathType Leaf)) { Missing-Prerequisite 'Visual Studio app-local redist version file missing.'; exit 0 }
  Assert-NoReparse $versionFile
  if ((Get-Item -LiteralPath $versionFile).Length -gt 256) { throw 'Unexpected redist version file.' }
  $runtimeVersion=(Get-Content -Raw -LiteralPath $versionFile).Trim()
  if ($runtimeVersion -notmatch '^14\.\d+\.\d+(?:\.\d+)?$') { throw 'Invalid installed redist version.' }
  $crt=Join-Path $install[0] "VC\Redist\MSVC\$runtimeVersion\x64\Microsoft.VC143.CRT"
  if (!(Test-Path -LiteralPath $crt -PathType Container)) { Missing-Prerequisite 'Installed Visual Studio app-local x64 CRT directory missing.'; exit 0 }
  Assert-NoReparse $crt
  $runtimeNames=@('msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll')
  foreach ($name in $runtimeNames) {
    $file=Join-Path $crt $name
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { Missing-Prerequisite 'Installed app-local x64 CRT is incomplete.'; exit 0 }
    Assert-Pe64 $file
    Assert-MicrosoftFile $file
    $receipt.runtime+=@{name=$name; version=$runtimeVersion; sha256=(Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()}
  }
  $cmake=Get-Command cmake -ErrorAction SilentlyContinue
  if ($null -eq $cmake) { Missing-Prerequisite 'CMake unavailable.'; exit 0 }
  $nativeBuild=Join-Path $root 'native-build'
  & $cmake.Source -S (Join-Path $repo 'engines\windows\native') -B $nativeBuild -G 'Visual Studio 17 2022' -A x64
  if ($LASTEXITCODE -ne 0) { throw 'Native capability helper configuration failed.' }
  & $cmake.Source --build $nativeBuild --config Release --target recording_engine_probe --parallel 2
  if ($LASTEXITCODE -ne 0) { throw 'Native capability helper compilation failed.' }
  $compiled=Join-Path $nativeBuild 'Release\recording_engine_probe.exe'
  Assert-Pe64 $compiled
  $receipt['helperSha256']=(Get-FileHash -LiteralPath $compiled -Algorithm SHA256).Hash.ToLowerInvariant()
  # Pinned dependency input is checked against source review before any download.
  $review=Get-Content -Raw -LiteralPath (Join-Path $repo 'engines\windows\upstream\review.json') | ConvertFrom-Json
  $url='https://github.com/obsproject/obs-studio/releases/download/33.0.3/OBS-Studio-33.0.3-Windows-x64.zip'
  $sha='18a68c325adbda6f6082d5281021a8d1e35a6432842800618e8690b71925c107'
  if ($review.obsVersion -cne '33.0.3' -or $review.archive.url -cne $url -or $review.archive.sha256 -cne $sha) { throw 'OBS reviewed dependency pin changed.' }
  $archive=Join-Path $root 'obs-pinned.zip'
  Invoke-WebRequest -Uri $url -OutFile $archive -TimeoutSec 180
  if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -cne $sha) { throw 'OBS archive integrity check failed.' }
  $receipt['archiveSha256']=$sha
  $obs=Join-Path $root 'obs'
  # Inspect archive names/attributes before extraction into an empty owned folder.
  $zip=[IO.Compression.ZipFile]::OpenRead($archive)
  try {
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [long]$expanded=0
    foreach ($entry in $zip.Entries) {
      $name=$entry.FullName.Replace('\','/')
      $parts=@($name.TrimEnd('/').Split('/'))
      if (!$name -or $name.StartsWith('/') -or $parts.Count -eq 0 -or
          @($parts | Where-Object { !$_ -or $_ -eq '.' -or $_ -eq '..' -or $_ -match '[\x00-\x1f:<>"|?*]' -or $_.EndsWith('.') -or $_.EndsWith(' ') }).Count -gt 0 -or
          !$seen.Add($name.TrimEnd('/'))) { throw 'Unsafe or ambiguous pinned archive entry.' }
      $attributes=[uint32]([int64]$entry.ExternalAttributes -band 0xffffffffL)
      if (($attributes -band 0x400) -ne 0 -or (($attributes -shr 16) -band 0xf000) -eq 0xa000) { throw 'Archive links/reparse points are forbidden.' }
      $expanded+=$entry.Length
      if ($expanded -gt 8GB -or $zip.Entries.Count -gt 30000) { throw 'Unexpected OBS archive size.' }
    }
  } finally { $zip.Dispose() }
  Expand-Archive -LiteralPath $archive -DestinationPath $obs
  foreach ($item in Get-ChildItem -LiteralPath $obs -Recurse -Force) { Assert-NoReparse $item.FullName }
  $bin=Join-Path $obs 'bin\64bit'
  Assert-Pe64 (Join-Path $bin 'obs.dll')
  Assert-Pe64 (Join-Path $bin 'libobs-d3d11.dll')
  $helperDirectory=Join-Path $root 'helper'
  $null=New-Item -ItemType Directory -Path $helperDirectory
  $helper=Join-Path $helperDirectory 'recording_engine_probe.exe'
  Copy-Item -LiteralPath $compiled -Destination $helper
  if ((Get-FileHash -LiteralPath $helper -Algorithm SHA256).Hash.ToLowerInvariant() -cne $receipt.helperSha256) { throw 'Helper copied-byte verification failed.' }
  foreach ($name in $runtimeNames) {
    foreach ($destination in @($bin,$helperDirectory)) {
      $copied=Join-Path $destination $name
      Copy-Item -LiteralPath (Join-Path $crt $name) -Destination $copied
      Assert-Pe64 $copied
      Assert-MicrosoftFile $copied
      if ((Get-FileHash -LiteralPath $copied).Hash -cne (Get-FileHash -LiteralPath (Join-Path $crt $name)).Hash) { throw 'CRT copied-byte verification failed.' }
    }
  }
  Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Diagnostics;
using System.Text;
using System.Threading.Tasks;
public static class StudioBoundedCapability {
  public sealed class Capture { public string Text; public bool Truncated; }
  public sealed class Result { public int ExitCode; public bool TimedOut; public Capture Stdout; public Capture Stderr; }
  static async Task<Capture> Drain(Stream stream) {
    byte[] buffer = new byte[4096];
    using (var saved = new MemoryStream()) {
      bool truncated = false;
      for (;;) {
        int count = await stream.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false);
        if (count == 0) break;
        int keep = Math.Min(count, 65536 - (int)saved.Length);
        if (keep > 0) saved.Write(buffer, 0, keep);
        if (keep < count) truncated = true;
      }
      return new Capture { Text = Encoding.UTF8.GetString(saved.ToArray()), Truncated = truncated };
    }
  }
  public static Result Run(string executable, string root, string cwd) {
    using (var process = new Process()) {
      process.StartInfo = new ProcessStartInfo(executable) { UseShellExecute=false, CreateNoWindow=true,
        RedirectStandardOutput=true, RedirectStandardError=true, WorkingDirectory=cwd };
      process.StartInfo.ArgumentList.Add(root);
      if (!process.Start()) throw new InvalidOperationException("Capability helper failed to start.");
      try {
        var stdout = Drain(process.StandardOutput.BaseStream);
        var stderr = Drain(process.StandardError.BaseStream);
        bool timedOut = !process.WaitForExit(20000);
        if (timedOut) { process.Kill(); if (!process.WaitForExit(5000)) throw new TimeoutException("Owned capability helper did not exit."); }
        if (!Task.WaitAll(new Task[] { stdout, stderr }, 5000)) throw new TimeoutException("Owned capability pipes did not close.");
        return new Result { ExitCode=process.ExitCode, TimedOut=timedOut, Stdout=stdout.Result, Stderr=stderr.Result };
      } finally {
        if (!process.HasExited) { process.Kill(); if (!process.WaitForExit(5000)) throw new TimeoutException("Owned capability helper cleanup failed."); }
      }
    }
  }
}
'@
  $result=[StudioBoundedCapability]::Run($helper,$obs,$helperDirectory)
  $receipt.exitCode=$result.ExitCode
  $receipt.timedOut=$result.TimedOut
  $receipt.stdout=$result.Stdout.Text
  $receipt.stderr=$result.Stderr.Text
  $receipt.stdoutTruncated=$result.Stdout.Truncated
  $receipt.stderrTruncated=$result.Stderr.Truncated
  if ($result.TimedOut) { $receipt.status='unavailable-timeout' }
  elseif ($result.ExitCode -eq 0) {
    if ($result.Stdout.Truncated -or $result.Stderr.Truncated) { throw 'Capability helper output exceeded diagnostic bounds.' }
    $capability=$result.Stdout.Text | ConvertFrom-Json
    if ($capability.schemaVersion -ne 1 -or $capability.obsVersion -cne '33.0.3' -or
        $capability.performanceVerified -isnot [bool] -or $capability.performanceVerified -ne $false -or
        $capability.encoders -isnot [Array]) { throw 'Invalid capability response.' }
    $ids=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($encoder in $capability.encoders) {
      if ($null -eq $encoder -or $encoder.id -isnot [string] -or
          [string]::IsNullOrWhiteSpace($encoder.id) -or $encoder.id.Length -gt 256 -or $encoder.id -match '[\x00-\x1f]' -or
          $encoder.displayName -isnot [string] -or [string]::IsNullOrWhiteSpace($encoder.displayName) -or
          $encoder.displayName.Length -gt 512 -or $encoder.displayName -match '[\x00-\x1f]' -or
          $encoder.codec -isnot [string] -or $encoder.codec -cne 'h264' -or !$ids.Add($encoder.id)) {
        throw 'Invalid or duplicated H264 encoder entry.'
      }
      $receipt.encoders+=@{id=$encoder.id; displayName=$encoder.displayName; codec='h264'}
    }
    if ($receipt.encoders.Count -eq 0) {
      $receipt.status='graphics-observed-no-h264-encoders'
      $receipt['reason']='libobs graphics initialized but no H264 encoder registration was observed; not qualified.'
    } else {
      $receipt.status='libobs-graphics-and-encoder-registration-observed'
      $receipt.qualified=$true
    }
  } else {
    $receipt.status='unavailable-helper-exit'
    $receipt['reason']=switch ($result.ExitCode) {
      2 { 'Helper usage failure; not qualified.' }
      3 { 'COM initialization or required obs.dll unavailable; not qualified.' }
      4 { 'obs.dll loader failure; not qualified.' }
      5 { 'Generic OBS ABI/startup/graphics/API failure; cause not distinguished; not qualified.' }
      default { 'Helper exited unsuccessfully; not qualified.' }
    }
  }
  Save-Receipt
} catch {
  $receipt.status='diagnostic-failed'
  $receipt['reason']='Diagnostic input, integrity, build or execution validation failed; see failing step.'
  Save-Receipt
  throw
}
# Only capability-result.json may be retained as evidence. Do not upload this
# directory: it also contains licensed runtime copies and the dependency ZIP.
