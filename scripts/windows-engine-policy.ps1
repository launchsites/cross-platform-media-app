# Portable filesystem ownership checks; never start or stop OBS here.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:ManagedObsRuntimeFiles = @('msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll')
function Assert-ManagedEnginePath([string]$Path) {
  $current = [IO.Path]::GetFullPath($Path)
  while (!(Test-Path -LiteralPath $current)) {
    $parent = [IO.Path]::GetDirectoryName($current)
    if (!$parent -or $parent -eq $current) { throw 'The managed engine path is unavailable.' }
    $current = $parent
  }
  $item = Get-Item -LiteralPath $current -Force
  while ($null -ne $item) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Managed engine paths cannot contain links or junctions.' }
    $item = if ($item -is [IO.DirectoryInfo]) { $item.Parent } else { $item.Directory }
  }
}
function Assert-ManagedEngineRoot([string]$Root,[switch]$Installing) {
  if (!$Root -or $Root -match '[\x00-\x1f]') { throw 'Invalid managed engine path.' }
  $absolute = [IO.Path]::GetFullPath($Root)
  $trimmed = $absolute.TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
  $driveRoot = ([IO.Path]::GetPathRoot($absolute)).TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
  if ($trimmed -eq $driveRoot) { throw 'A drive root cannot be used as a managed engine folder.' }
  Assert-ManagedEnginePath $absolute
  if ((Test-Path -LiteralPath $absolute) -and !(Test-Path -LiteralPath $absolute -PathType Container)) { throw 'The managed engine path is not a folder.' }
  $marker = Join-Path $absolute 'managed-engine.json'
  if (Test-Path -LiteralPath $marker) {
    Assert-ManagedEnginePath $marker
    if (!(Test-Path -LiteralPath $marker -PathType Leaf) -or (Get-Item -LiteralPath $marker).Length -gt 4096) { throw 'The managed engine ownership marker is invalid.' }
    try { $owner = Get-Content -Raw -LiteralPath $marker | ConvertFrom-Json -ErrorAction Stop }
    catch { throw 'The managed engine ownership marker is invalid.' }
    if ($owner.PSObject.Properties.Name -notcontains 'owner' -or
        $owner.PSObject.Properties.Name -notcontains 'schemaVersion' -or
        $owner.owner -cne 'recording-workspace' -or $owner.schemaVersion -ne 1) {
      throw 'This folder is not owned by the recording application.'
    }
  } elseif (!$Installing -or ((Test-Path -LiteralPath $absolute) -and @(Get-ChildItem -LiteralPath $absolute -Force).Count -gt 0)) {
    throw 'Refusing to change an existing unmanaged directory.'
  }
  return $absolute
}
function Copy-ManagedObsRuntime([string]$SourceDirectory,[string]$ObsBinDirectory,
  [scriptblock]$ReadSignature = {param($path) Get-AuthenticodeSignature -LiteralPath $path}) {
  Assert-ManagedEnginePath $SourceDirectory
  Assert-ManagedEnginePath $ObsBinDirectory
  if (!(Test-Path -LiteralPath $ObsBinDirectory -PathType Container)) { throw 'The managed OBS runtime directory is missing.' }
  foreach ($name in $script:ManagedObsRuntimeFiles) {
    $source=Join-Path $SourceDirectory $name
    Assert-ManagedEnginePath $source
    if (!(Test-Path -LiteralPath $source -PathType Leaf)) { throw 'The application is missing a required OBS C++ runtime file. Repair its installation.' }
    $signature=& $ReadSignature $source
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') { throw 'An OBS C++ runtime file lacks its valid Microsoft signature.' }
    $target=Join-Path $ObsBinDirectory $name
    Assert-ManagedEnginePath $target
    Copy-Item -LiteralPath $source -Destination $target -Force
    $copiedSignature=& $ReadSignature $target
    if ($copiedSignature.Status -ne 'Valid' -or $copiedSignature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)' -or
        (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash) {
      throw 'The OBS C++ runtime copy could not be verified.'
    }
  }
}

function Read-ManagedObsCredential([string]$Path) {
  # Older installations used Set-Content, which appends a line ending.
  $encoded = [IO.File]::ReadAllText($Path).TrimEnd([char[]]"`r`n")
  if (!$encoded -or $encoded -match '[^0-9A-Fa-f]') { throw 'Invalid recording engine credential format.' }
  ConvertTo-SecureString -String $encoded -ErrorAction Stop
}
