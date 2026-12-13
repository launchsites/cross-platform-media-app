# Reviewed TDLib build input policy. Does not authenticate or create an account.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'update-common.ps1')

function Resolve-TdlibBuildInput([bool]$TelegramConfigured,[string]$Directory) {
  if ($Directory) { return Assert-TdlibPayload $Directory }
  if ($TelegramConfigured) { throw 'Telegram application configuration requires -TdlibDirectory from the pinned scripts/build-tdlib.ps1 build.' }
  return $null
}

function Assert-TdlibPayload([string]$Directory) {
  $root = [IO.Path]::GetFullPath($Directory).TrimEnd([IO.Path]::DirectorySeparatorChar)
  if (!(Test-Path -LiteralPath $root -PathType Container)) { throw 'Supply the complete output of scripts/build-tdlib.ps1.' }
  Assert-NoReparsePath $root
  $receiptPath = Get-ReleaseFile $root 'Build Receipt.json'
  if ((Get-Item -LiteralPath $receiptPath).Length -gt 8388608) { throw 'The TDLib build receipt is too large.' }
  try { $receipt = Get-Content -Raw -LiteralPath $receiptPath | ConvertFrom-Json -ErrorAction Stop }
  catch { throw 'The TDLib build receipt is invalid.' }
  foreach ($property in @('schemaVersion','tdlibVersion','tdlibRevision','source','vcpkgRevision','triplet','runtimePath','nativeBuildExecuted','files')) {
    if ($receipt.PSObject.Properties.Name -notcontains $property) { throw 'The TDLib build receipt is incomplete.' }
  }
  if ($receipt.schemaVersion -ne 1 -or $receipt.tdlibVersion -cne '1.8.71' -or
      $receipt.tdlibRevision -cne 'd18edaa2992e9caf2968d44b5fb8bec52ebd1e66' -or
      $receipt.vcpkgRevision -cne '96ac27bee4d2dbb244f9216289b1666d35f6714b' -or
      $receipt.source -cne 'https://github.com/tdlib/td' -or
      $receipt.triplet -cne 'x64-windows-static-md' -or
      $receipt.runtimePath -cne 'tools/tdlib/tdjson.dll' -or
      $receipt.nativeBuildExecuted -isnot [bool] -or !$receipt.nativeBuildExecuted) {
    throw 'The TDLib payload is not the pinned Windows build.'
  }
  $entries = @($receipt.files)
  if ($entries.Count -lt 5 -or $entries.Count -gt 20000) { throw 'Invalid TDLib payload file count.' }
  $verified = @{}
  foreach ($entry in $entries) {
    foreach ($property in @('path','bytes','sha256')) {
      if ($entry.PSObject.Properties.Name -notcontains $property) { throw 'A TDLib payload entry is incomplete.' }
    }
    if ($entry.path -isnot [string] -or $entry.path -ieq 'Build Receipt.json' -or
        $entry.sha256 -isnot [string] -or $entry.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or
        ($entry.bytes -isnot [int] -and $entry.bytes -isnot [long]) -or $entry.bytes -le 0 -or
        $verified.ContainsKey($entry.path)) { throw 'Invalid or duplicated TDLib payload entry.' }
    $source = Get-ReleaseFile $root $entry.path
    if ((Get-Item -LiteralPath $source).Length -ne $entry.bytes -or
        (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $entry.sha256) {
      throw 'TDLib payload integrity verification failed.'
    }
    $verified[$entry.path] = @{ Source = $source; Bytes = $entry.bytes; Sha256 = $entry.sha256.ToLowerInvariant() }
  }
  foreach ($required in @('tdjson.dll','TDLib-LICENSE.txt','dependency-notices/openssl.txt','dependency-notices/zlib.txt','include/td/telegram/td_json_client.h')) {
    if (!$verified.ContainsKey($required)) { throw 'The TDLib runtime, API header or dependency notices are missing.' }
  }
  foreach ($item in Get-ChildItem -LiteralPath $root -Recurse -Force) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'TDLib inputs cannot contain links or junctions.' }
    $relative = $item.FullName.Substring($root.Length + 1).Replace('\','/')
    if ($item.PSIsContainer) {
      if (@($verified.Keys | Where-Object { $_.StartsWith($relative + '/', [StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) {
        throw 'An undeclared directory exists in the TDLib payload.'
      }
    } elseif ($relative -ine 'Build Receipt.json' -and !$verified.ContainsKey($relative)) {
      throw 'An undeclared file exists in the TDLib payload.'
    }
  }
  return [pscustomobject]@{
    Root = $root; ReceiptPath = $receiptPath
    ReceiptSha256 = (Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash.ToLowerInvariant()
    TdlibVersion = $receipt.tdlibVersion; TdlibRevision = $receipt.tdlibRevision
    FileCount = $verified.Count; Files = $verified
  }
}

function Copy-TdlibPayload([string]$Directory,[string]$Destination) {
  $inputPayload = Assert-TdlibPayload $Directory
  if (Test-Path -LiteralPath $Destination) { throw 'The TDLib destination already exists.' }
  New-Item -ItemType Directory -Path $Destination | Out-Null
  foreach ($relative in $inputPayload.Files.Keys) {
    $target = Join-Path $Destination $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    Copy-Item -LiteralPath $inputPayload.Files[$relative].Source -Destination $target
  }
  Copy-Item -LiteralPath $inputPayload.ReceiptPath -Destination (Join-Path $Destination 'Build Receipt.json')
  $copied = Assert-TdlibPayload $Destination
  if ($copied.ReceiptSha256 -ne $inputPayload.ReceiptSha256) { throw 'The TDLib receipt changed while copying.' }
  return $copied
}

function Copy-TdlibNotices([string]$Directory,[string]$Destination) {
  $inputPayload = Assert-TdlibPayload $Directory
  if (Test-Path -LiteralPath $Destination) { throw 'TDLib notices already exist in the destination.' }
  New-Item -ItemType Directory -Path $Destination | Out-Null
  foreach ($notice in @{'TDLib-LICENSE.txt'='TDLib-LICENSE.txt';'dependency-notices/openssl.txt'='OpenSSL-LICENSE.txt';'dependency-notices/zlib.txt'='zlib-LICENSE.txt'}.GetEnumerator()) {
    Copy-Item -LiteralPath $inputPayload.Files[$notice.Key].Source -Destination (Join-Path $Destination $notice.Value)
  }
  Copy-Item -LiteralPath $inputPayload.ReceiptPath -Destination (Join-Path $Destination 'Build Receipt.json')
}

function Assert-TdlibRuntime([string]$Directory,[string]$AppRuntimeDirectory) {
  if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'TDLib DLL execution requires the Windows qualification host.' }
  $payload = Assert-TdlibPayload $Directory
  Assert-NoReparsePath $AppRuntimeDirectory
  if (!(Test-Path -LiteralPath $AppRuntimeDirectory -PathType Container)) { throw 'The packaged C++ runtime directory is missing.' }
  if (!('MediaWorkspaceTdlibProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class MediaWorkspaceTdlibProbe {
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
  static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
  [DllImport("kernel32.dll", CharSet=CharSet.Ansi, ExactSpelling=true, SetLastError=true)]
  static extern IntPtr GetProcAddress(IntPtr library, string name);
  [DllImport("kernel32.dll", ExactSpelling=true)] static extern bool FreeLibrary(IntPtr library);
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
  static extern IntPtr AddDllDirectory(string path);
  [DllImport("kernel32.dll", ExactSpelling=true)] static extern bool RemoveDllDirectory(IntPtr cookie);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
  delegate IntPtr Execute(IntPtr client, IntPtr request);
  static string Call(Execute execute, string json) {
    byte[] input = Encoding.UTF8.GetBytes(json + "\0");
    IntPtr request = Marshal.AllocHGlobal(input.Length);
    try {
      Marshal.Copy(input,0,request,input.Length);
      IntPtr response = execute(IntPtr.Zero,request);
      if(response==IntPtr.Zero) throw new InvalidOperationException("No native response.");
      int length=0;
      while(length<1048576 && Marshal.ReadByte(response,length)!=0) length++;
      if(length==1048576) throw new InvalidOperationException("Unbounded native response.");
      byte[] output=new byte[length]; Marshal.Copy(response,output,0,length);
      return new UTF8Encoding(false,true).GetString(output);
    } finally { Marshal.FreeHGlobal(request); }
  }
  public static string[] Probe(string path,string runtimeDirectory) {
    IntPtr cookie=AddDllDirectory(runtimeDirectory), library=IntPtr.Zero;
    if(cookie==IntPtr.Zero) throw new InvalidOperationException("Cannot add packaged runtime directory.");
    try {
      // Only this DLL's directory, application/user DLL directories and System32.
      library=LoadLibraryExW(path,IntPtr.Zero,0x00000100|0x00001000);
      if(library==IntPtr.Zero) throw new InvalidOperationException("Cannot load packaged TDLib.");
      foreach(string name in new[]{"td_json_client_create","td_json_client_send","td_json_client_receive","td_json_client_execute","td_json_client_destroy"}) {
        if(GetProcAddress(library,name)==IntPtr.Zero) throw new InvalidOperationException("Missing JSON ABI symbol.");
      }
      Execute execute=(Execute)Marshal.GetDelegateForFunctionPointer(GetProcAddress(library,"td_json_client_execute"),typeof(Execute));
      // These documented synchronous commands create no account or network client.
      return new[]{Call(execute,"{\"@type\":\"setLogStream\",\"log_stream\":{\"@type\":\"logStreamEmpty\"}}"),
        Call(execute,"{\"@type\":\"setLogVerbosityLevel\",\"new_verbosity_level\":0}"),
        Call(execute,"{\"@type\":\"getOption\",\"name\":\"version\"}"),
        Call(execute,"{\"@type\":\"getOption\",\"name\":\"commit_hash\"}")};
    } finally { if(library!=IntPtr.Zero) FreeLibrary(library); RemoveDllDirectory(cookie); }
  }
}
'@
  }
  try {
    $responses = [MediaWorkspaceTdlibProbe]::Probe((Join-Path $payload.Root 'tdjson.dll'),[IO.Path]::GetFullPath($AppRuntimeDirectory))
    $quiet = @($responses[0] | ConvertFrom-Json; $responses[1] | ConvertFrom-Json)
    if ($quiet[0].'@type' -ne 'ok' -or $quiet[1].'@type' -ne 'ok') { throw 'Logging policy failed.' }
    $version = $responses[2] | ConvertFrom-Json
    $revision = $responses[3] | ConvertFrom-Json
    if ($version.'@type' -ne 'optionValueString' -or $version.value -cne $payload.TdlibVersion -or
        $revision.'@type' -ne 'optionValueString' -or $revision.value -cne $payload.TdlibRevision) { throw 'Native TDLib version differs from receipt.' }
  } catch { throw 'The packaged TDLib JSON ABI/version check failed. Check the pinned DLL and its packaged C++ dependencies.' }
}
