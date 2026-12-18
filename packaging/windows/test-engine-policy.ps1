Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\..\scripts\windows-engine-policy.ps1')
$script:passed = 0
function Check([bool]$Value,[string]$Message) { if (!$Value) { throw $Message }; $script:passed++ }
function Reject([scriptblock]$Action,[string]$Message) {
  $rejected=$false
  try { $null=& $Action } catch { $rejected=$true }
  Check $rejected $Message
}
$temporary=Join-Path ([IO.Path]::GetTempPath()) ('obs-ownership-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temporary | Out-Null
try {
  $file = Join-Path $temporary 'fixture.dpapi'
  $value = [guid]::NewGuid().ToString('N')
  $encoded = ConvertFrom-SecureString (ConvertTo-SecureString $value -AsPlainText -Force)
  foreach ($suffix in @("`r`n","`n","")) {
    [IO.File]::WriteAllText($file, $encoded + $suffix)
    $secure = Read-ManagedObsCredential $file
    try {
      $fixture = [PSCredential]::new('fixture',$secure)
      Check ($fixture.GetNetworkCredential().Password -ceq $value) 'OBS credential round-trip failed.'
    } finally { $secure.Dispose() }
  }
  [IO.File]::WriteAllText($file, $encoded + "`n00")
  Reject { Read-ManagedObsCredential $file } 'Multiline OBS credential accepted.'
  $root=Join-Path $temporary 'managed'
  Check ((Assert-ManagedEngineRoot $root -Installing) -eq $root) 'New managed install path rejected.'
  Reject { Assert-ManagedEngineRoot $root } 'Uninstalled root adopted during launch.'
  New-Item -ItemType Directory -Path $root | Out-Null
  Check ((Assert-ManagedEngineRoot $root -Installing) -eq $root) 'Empty managed install path rejected.'
  [IO.File]::WriteAllText((Join-Path $root 'personal.txt'),'User file fixture; never overwrite')
  Reject { Assert-ManagedEngineRoot $root -Installing } 'Nonempty unmanaged directory adopted.'
  $marker=Join-Path $root 'managed-engine.json'
  [IO.File]::WriteAllText($marker,'{"owner":"another-app","schemaVersion":1}')
  Reject { Assert-ManagedEngineRoot $root -Installing } 'Another owner marker adopted.'
  [IO.File]::WriteAllText($marker,'{"owner":"recording-workspace","schemaVersion":99}')
  Reject { Assert-ManagedEngineRoot $root } 'Unsupported engine marker adopted.'
  [IO.File]::WriteAllText($marker,'invalid json')
  Reject { Assert-ManagedEngineRoot $root } 'Malformed engine marker adopted.'
  [IO.File]::WriteAllText($marker,'{"owner":"recording-workspace","schemaVersion":1}')
  Check ((Assert-ManagedEngineRoot $root) -eq $root) 'Owned managed directory rejected.'
  Reject { Assert-ManagedEngineRoot ([IO.Path]::GetPathRoot($root)) -Installing } 'Drive root accepted for engine installation.'
  Reject { Assert-ManagedEngineRoot ($root + "`nother") -Installing } 'Control characters accepted in engine path.'
  Check ([IO.File]::ReadAllText((Join-Path $root 'personal.txt')) -eq 'User file fixture; never overwrite') 'Original unrelated bytes changed during rejection.'
  $runtimeSource=Join-Path $temporary 'runtime-source'
  $runtimeTarget=Join-Path $temporary 'runtime-target'
  New-Item -ItemType Directory -Path $runtimeSource,$runtimeTarget | Out-Null
  $trustedSignature={param($path) [pscustomobject]@{Status='Valid';SignerCertificate=[pscustomobject]@{Subject='O=Microsoft Corporation, CN=fixture'}}}
  Reject { Copy-ManagedObsRuntime $runtimeSource $runtimeTarget $trustedSignature } 'An incomplete portable OBS runtime was accepted.'
  foreach ($name in $script:ManagedObsRuntimeFiles) { [IO.File]::WriteAllText((Join-Path $runtimeSource $name),"Synthetic runtime-copy fixture $name") }
  $badSignature={param($path) [pscustomobject]@{Status='NotSigned';SignerCertificate=$null}}
  Reject { Copy-ManagedObsRuntime $runtimeSource $runtimeTarget $badSignature } 'An unsigned runtime was accepted.'
  Copy-ManagedObsRuntime $runtimeSource $runtimeTarget $trustedSignature
  Check (@(Get-ChildItem -LiteralPath $runtimeTarget -File).Count -eq 5 -and (Get-FileHash -LiteralPath (Join-Path $runtimeTarget 'msvcp140_2.dll')).Hash -eq (Get-FileHash -LiteralPath (Join-Path $runtimeSource 'msvcp140_2.dll')).Hash) 'The required portable child-process runtime was not copied intact.'
  Write-Output "Passed $script:passed managed OBS ownership/path policy checks. Native ACL/UAC and OBS execution remain target-host checks."
} finally { Remove-Item -LiteralPath $temporary -Recurse -Force }
