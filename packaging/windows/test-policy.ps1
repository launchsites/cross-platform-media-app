# Portable checks of real manifest/filesystem logic, not Windows execution tests.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'update-common.ps1')
$script:passed = 0
function Check([bool]$Condition,[string]$Message) { if (!$Condition) { throw $Message }; $script:passed++ }
function Reject([scriptblock]$Action,[string]$Message) {
  $rejected = $false
  try { $null = & $Action } catch { $rejected = $true }
  Check $rejected $Message
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('distribution-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
  $payload = Join-Path $root 'payload'
  New-Item -ItemType Directory -Path (Join-Path $payload 'tools') -Force | Out-Null
  $required = @('studio_app.exe','media_workspace_launcher.exe','flutter_windows.dll','msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll','tools/ffmpeg.exe','tools/ffprobe.exe','tools/recording_engine_probe.exe','tools/engine-maintenance/bin/engine_maintenance.exe','tools/engine-maintenance/lib/synthetic-snapshot.dll','tools/windows-engine-policy.ps1','tools/windows-segment-watchdog.lua','LICENSE','THIRD_PARTY_NOTICES.md')
  $rows = @()
  foreach ($name in $required) {
    $path = Join-Path $payload $name
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    [IO.File]::WriteAllText($path,"Synthetic policy fixture: $name")
    $rows += "@{Path='$name';Size=$((Get-Item $path).Length);Sha256='$((Get-FileHash $path).Hash)'}"
  }
  $body = "@{SchemaVersion=1;ProductId='media.workspace.desktop';Version='0.1.0';MinimumDatabaseSchema=1;MaximumDatabaseSchema=2;Files=@(" + ($rows -join "`n") + ')}'
  $manifestPath = Join-Path $payload 'RELEASE.psd1'
  [IO.File]::WriteAllText($manifestPath,$body)
  $manifest = Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment
  Check ($manifest.Version -eq '0.1.0') 'A complete valid manifest must load.'
  $library = Join-Path $payload 'tools/engine-maintenance/lib/synthetic-snapshot.dll'
  $libraryText = [IO.File]::ReadAllText($library)
  $libraryInventory = @(Get-MaintenanceBundleLibraries $payload)
  Check ($libraryInventory.Count -eq 1) 'The maintenance library must enter qualification inventory.'
  $cli = Join-Path $payload 'tools/engine-maintenance/bin/engine_maintenance.exe'
  $cliReceipt = @{schemaVersion=1;runtimeProbePassed=$true;executableSha256=(Get-FileHash -LiteralPath $cli).Hash;libraries=$libraryInventory}
  $null = Assert-MaintenanceBuildReceipt $payload $cliReceipt
  Remove-Item -LiteralPath $library
  Reject { Assert-MaintenanceBuildReceipt $payload $cliReceipt } 'A qualified maintenance library could be removed.'
  $libraryRow = $rows | Where-Object { $_ -like '*synthetic-snapshot.dll*' }
  $withoutLibrary = $body.Replace($libraryRow,'')
  [IO.File]::WriteAllText($manifestPath,$withoutLibrary)
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'A legacy maintenance bundle without its snapshot was accepted.'
  $selfContained = $withoutLibrary.Replace('Files=@(', 'MaintenanceLibraries=@();Files=@(')
  [IO.File]::WriteAllText($manifestPath,$selfContained)
  $emptyReceipt = @{schemaVersion=1;runtimeProbePassed=$true;executableSha256=(Get-FileHash -LiteralPath $cli).Hash;libraries=@()}
  Check ((Assert-MaintenanceBuildReceipt $payload $emptyReceipt).LibraryPaths.Count -eq 0) 'A qualified standalone maintenance executable was rejected.'
  $null = Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment
  [IO.File]::WriteAllText($manifestPath,$selfContained.Replace('MaintenanceLibraries=@()', "MaintenanceLibraries=@('tools/engine-maintenance/lib/synthetic-snapshot.dll')"))
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'A missing declared maintenance library was accepted.'
  [IO.File]::WriteAllText($library,$libraryText)
  [IO.File]::WriteAllText($manifestPath,$body)
  Reject { Assert-ReleaseVersion '../escape' } 'Traversal version accepted.'
  Reject { Get-ReleaseFile $payload '../escape' } 'Traversal path accepted.'
  Reject { Get-ReleaseFile $payload 'tools/NUL.exe' } 'Reserved device accepted.'
  Reject { Get-ReleaseFile $payload 'tools/a:b.exe' } 'Alternate stream accepted.'
  [IO.File]::WriteAllText((Join-Path $payload 'unexpected'),'Not declared')
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'Undeclared file accepted.'
  Remove-Item -LiteralPath (Join-Path $payload 'unexpected')
  $file = Join-Path $payload 'studio_app.exe'
  $original = [IO.File]::ReadAllText($file)
  [IO.File]::WriteAllText($file,'Changed')
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'Changed payload accepted.'
  [IO.File]::WriteAllText($file,$original)
  [IO.File]::WriteAllText($manifestPath,$body.Replace('Version=''0.1.0''','Version=''../outside'''))
  Reject { Assert-ReleaseTree $payload '' -AllowUnsignedDevelopment } 'Malicious manifest version accepted.'
  [IO.File]::WriteAllText($manifestPath,$body)
  $data = Join-Path $root 'userdata'
  New-Item -ItemType Directory -Path $data | Out-Null
  $header = New-Object byte[] 100
  [Array]::Copy([Text.Encoding]::ASCII.GetBytes("SQLite format 3`0"),$header,16)
  $header[63] = 2
  [IO.File]::WriteAllBytes((Join-Path $data 'metadata.sqlite'),$header)
  Assert-DatabaseCompatible $manifest $data
  Check $true 'Supported schema failed.'
  $header[63] = 3
  [IO.File]::WriteAllBytes((Join-Path $data 'metadata.sqlite'),$header)
  Reject { Assert-DatabaseCompatible $manifest $data } 'Incompatible rollback accepted.'
  $header[63] = 2
  [IO.File]::WriteAllBytes((Join-Path $data 'metadata.sqlite'),$header)
  [IO.File]::WriteAllText((Join-Path $data 'metadata.sqlite-wal'),'pending')
  Reject { Assert-DatabaseCompatible $manifest $data } 'Uncheckpointed metadata accepted.'
  $install = Join-Path $root 'install'
  New-Item -ItemType Directory -Path $install | Out-Null
  Set-ReleasePointer $install '0.1.0'
  Set-ReleasePointer $install '0.2.0'
  Check ([IO.File]::ReadAllText((Join-Path $install 'current.version')) -eq '0.2.0') 'Current version pointer failed.'
  Check ([IO.File]::ReadAllText((Join-Path $install 'previous.version')) -eq '0.1.0') 'Rollback pointer was lost.'
  Check ([IO.File]::Exists((Join-Path $data 'metadata.sqlite'))) 'User metadata was removed.'
  Write-Output "Passed $script:passed portable distribution policy checks. Windows signatures/processes/installer/native launcher/Xcode remain unverified."
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
& (Join-Path $PSScriptRoot 'test-tdlib-policy.ps1')
& (Join-Path $PSScriptRoot 'test-engine-policy.ps1')
& (Join-Path $PSScriptRoot 'test-external-media-policy.ps1')
