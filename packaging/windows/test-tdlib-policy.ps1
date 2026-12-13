# Real filesystem/JSON policy tests with synthetic DLL bytes, never a native
# TDLib execution claim. No account credentials or recording data are used.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'tdlib-payload.ps1')
$script:passed = 0
$script:skipped = 0
function Check([bool]$Condition,[string]$Message) { if (!$Condition) { throw $Message }; $script:passed++ }
function Reject([scriptblock]$Action,[string]$Message) {
  $rejected = $false
  try { $null = & $Action } catch { $rejected = $true }
  Check $rejected $Message
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('tdlib-policy-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
  $fixture = Join-Path $root 'native-input'
  New-Item -ItemType Directory -Path $fixture | Out-Null
  $files = @()
  foreach ($relative in @('tdjson.dll','TDLib-LICENSE.txt','dependency-notices/openssl.txt','dependency-notices/zlib.txt','include/td/telegram/td_json_client.h')) {
    $target = Join-Path $fixture $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    [IO.File]::WriteAllText($target,"Synthetic policy fixture; not a native binary: $relative")
    $files += @{path=$relative;bytes=(Get-Item -LiteralPath $target).Length;sha256=(Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()}
  }
  $receiptPath = Join-Path $fixture 'Build Receipt.json'
  $original = @{schemaVersion=1;tdlibVersion='1.8.71';tdlibRevision='d18edaa2992e9caf2968d44b5fb8bec52ebd1e66';source='https://github.com/tdlib/td';vcpkgRevision='96ac27bee4d2dbb244f9216289b1666d35f6714b';triplet='x64-windows-static-md';runtimePath='tools/tdlib/tdjson.dll';nativeBuildExecuted=$true;files=$files} | ConvertTo-Json -Depth 8
  [IO.File]::WriteAllText($receiptPath,$original)
  function Reject-Receipt([scriptblock]$Change,[string]$Message) {
    $changed = $original | ConvertFrom-Json
    & $Change $changed
    [IO.File]::WriteAllText($receiptPath,($changed | ConvertTo-Json -Depth 8))
    try { Reject { Assert-TdlibPayload $fixture } $Message }
    finally { [IO.File]::WriteAllText($receiptPath,$original) }
  }
  $valid = Assert-TdlibPayload $fixture
  Check ($valid.FileCount -eq 5) 'A complete pinned receipt did not validate.'
  Check ($null -eq (Resolve-TdlibBuildInput $false '')) 'Optional Telegram required a native input.'
  Reject { Resolve-TdlibBuildInput $true '' } 'Configured Telegram accepted a missing native runtime.'
  $copy = Copy-TdlibPayload $fixture (Join-Path $root 'copied')
  Check ($copy.ReceiptSha256 -eq $valid.ReceiptSha256 -and $copy.FileCount -eq 5) 'Copied payload did not retain its verified identity.'
  $notices = Join-Path $root 'notices'
  Copy-TdlibNotices $fixture $notices
  Check (@(Get-ChildItem -LiteralPath $notices -File -Filter '*LICENSE.txt').Count -eq 3) 'Native About notices were not collected.'
  Reject-Receipt {param($r) $r.tdlibVersion='1.8.72'} 'Untested TDLib version accepted.'
  Reject-Receipt {param($r) $r.tdlibRevision=('0'*40)} 'Untested TDLib revision accepted.'
  Reject-Receipt {param($r) $r.vcpkgRevision=('0'*40)} 'Untested native dependency resolution accepted.'
  Reject-Receipt {param($r) $r.nativeBuildExecuted=$false} 'Unbuilt native receipt accepted.'
  Reject-Receipt {param($r) $r.runtimePath='tools/other.dll'} 'Unrelated native runtime location accepted.'
  Reject-Receipt {param($r) $r.files[0].path='../escape.dll'} 'Traversal path accepted.'
  Reject-Receipt {param($r) $r.files[0].path='C:/private.dll'} 'Absolute native path accepted.'
  Reject-Receipt {param($r) $r.files[0].path='NUL.dll'} 'Reserved Windows device path accepted.'
  Reject-Receipt {param($r) $r.files += @($r.files[0])} 'Duplicate native manifest entry accepted.'
  Reject-Receipt {param($r) $r.files[0].sha256=('0'*64)} 'Changed native binary hash accepted.'
  Reject-Receipt {param($r) $r.files[0].bytes=1} 'Changed native binary size accepted.'
  $extra = Join-Path $fixture 'unexpected.dll'
  [IO.File]::WriteAllText($extra,'Not declared')
  Reject { Assert-TdlibPayload $fixture } 'Undeclared native file accepted.'
  Remove-Item -LiteralPath $extra
  $extraDirectory = Join-Path $fixture 'unexpected-empty'
  New-Item -ItemType Directory -Path $extraDirectory | Out-Null
  Reject { Assert-TdlibPayload $fixture } 'Undeclared empty native directory accepted.'
  Remove-Item -LiteralPath $extraDirectory
  $notice = Join-Path $fixture 'dependency-notices/zlib.txt'
  Move-Item -LiteralPath $notice -Destination (Join-Path $root 'saved-notice')
  Reject { Assert-TdlibPayload $fixture } 'Missing native dependency licence accepted.'
  Move-Item -LiteralPath (Join-Path $root 'saved-notice') -Destination $notice
  $link = Join-Path $fixture 'linked.txt'
  try { New-Item -ItemType SymbolicLink -Path $link -Target $notice -ErrorAction Stop | Out-Null }
  catch { $script:skipped++; Write-Output 'Skipped symbolic-link creation: this host does not grant the required capability.' }
  if (Test-Path -LiteralPath $link) {
    Reject { Assert-TdlibPayload $fixture } 'Linked native input accepted.'
    Remove-Item -LiteralPath $link
  }
  Reject { Assert-TdlibRuntime $fixture $root } 'Synthetic policy bytes were incorrectly qualified as an actual native runtime.'
  Write-Output "Passed $script:passed TDLib build/payload policy checks; skipped $script:skipped. Actual Windows DLL execution/signing/clean-machine dependencies remain unverified."
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
