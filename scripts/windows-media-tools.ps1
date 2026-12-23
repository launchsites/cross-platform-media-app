# Download the original publisher archive only for online installed setups.
# The same reviewed archive supplies qualification locally without redistribution.
[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][ValidateSet('Qualify','Provision','Verify')][string]$Action,
  [string]$ArchivePath,
  [string]$DestinationDirectory,
  [string]$DataRoot = (Join-Path $env:LOCALAPPDATA 'MediaWorkspace\Capture')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$pin = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'windows-media-tools.json') | ConvertFrom-Json

function Assert-MediaPath([string]$Path) {
  $pathToCheck = [IO.Path]::GetFullPath($Path)
  while ($pathToCheck) {
    $item = Get-Item -LiteralPath $pathToCheck -Force -ErrorAction SilentlyContinue
    if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw 'Links and junctions are not allowed in media tool paths.'
    }
    $pathToCheck = [IO.Path]::GetDirectoryName($pathToCheck)
  }
}

function Assert-MediaFile([string]$Path,[long]$Length,[string]$Sha256) {
  Assert-MediaPath $Path
  if (!(Test-Path -LiteralPath $Path -PathType Leaf) -or
      (Get-Item -LiteralPath $Path).Length -ne $Length -or
      (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Sha256) {
    throw 'The media tools do not match the reviewed publisher build.'
  }
}

function Assert-InstalledMedia([string]$Path) {
  Assert-MediaPath $Path
  if (!(Test-Path -LiteralPath $Path -PathType Container)) { throw 'Verified media tools are missing. Rerun Studio setup.' }
  if (@(Get-ChildItem -LiteralPath $Path -Force).Count -ne @($pin.files).Count) {
    throw 'Unexpected files exist in the media tools folder.'
  }
  foreach ($file in $pin.files) { Assert-MediaFile (Join-Path $Path $file.name) $file.bytes $file.sha256 }
}

function Receive-MediaArchive([string]$Target) {
  Add-Type -AssemblyName System.Net.Http
  $handler = [Net.Http.HttpClientHandler]::new()
  $handler.AllowAutoRedirect = $false
  # Setup runs Windows PowerShell 5.1. Older .NET defaults can exclude
  # TLS 1.2 even on a modern OS. Restore the caller's choice on exit.
  $client = [Net.Http.HttpClient]::new($handler)
  $client.DefaultRequestHeaders.UserAgent.ParseAdd('Studio-Setup/1.0')
  $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromMinutes(5))
  try {
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
      $previousProtocol = [Net.ServicePointManager]::SecurityProtocol
      [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    }
    $response = $client.GetAsync($pin.url, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
    if ([int]$response.StatusCode -eq 302) {
      $redirect = $response.Headers.Location
      $response.Dispose()
      if ($null -eq $redirect -or !$redirect.IsAbsoluteUri -or $redirect.Scheme -ne 'https' -or
          $redirect.Host -ne 'release-assets.githubusercontent.com' -or !$redirect.IsDefaultPort -or $redirect.UserInfo) {
        throw 'The media publisher redirected to an unexpected download location.'
      }
      $response = $client.GetAsync($redirect, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
    }
    try {
      $length = $response.Content.Headers.ContentLength
      if (!$response.IsSuccessStatusCode -or ($null -ne $length -and $length -ne $pin.archiveBytes)) {
        throw 'The reviewed media tools archive is unavailable from its publisher.'
      }
      $inputStream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
      try {
        $outputStream = [IO.File]::Open($Target,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try {
          $buffer = New-Object byte[] 65536
          $written = 0L
          while (($read = $inputStream.ReadAsync($buffer,0,$buffer.Length,$deadline.Token).GetAwaiter().GetResult()) -gt 0) {
            $written += $read
            if ($written -gt $pin.archiveBytes) { throw 'The media tools download exceeded the expected size.' }
            $outputStream.Write($buffer,0,$read)
          }
        } finally { $outputStream.Dispose() }
      } finally { $inputStream.Dispose() }
    } finally { $response.Dispose() }
  } finally {
    $deadline.Dispose()
    $client.Dispose()
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
      [Net.ServicePointManager]::SecurityProtocol = $previousProtocol
    }
  }
}

if ($Action -eq 'Qualify') {
  if (!$ArchivePath -or !$DestinationDirectory) { throw 'Qualification requires the reviewed archive and a new working directory.' }
  $target = [IO.Path]::GetFullPath($DestinationDirectory)
} else {
  if ($DestinationDirectory) { throw 'Installed media tools use the application data root.' }
  $target = Join-Path (Join-Path ([IO.Path]::GetFullPath($DataRoot)) 'media-tools') $pin.directory
}
Assert-MediaPath $target
if ($Action -eq 'Verify' -or ($Action -eq 'Provision' -and (Test-Path -LiteralPath $target))) {
  Assert-InstalledMedia $target
  return $target
}
if (Test-Path -LiteralPath $target) { throw 'The requested media tools directory already exists.' }
if ($ArchivePath) {
  $ArchivePath = [IO.Path]::GetFullPath($ArchivePath)
  Assert-MediaFile $ArchivePath $pin.archiveBytes $pin.archiveSha256
}
$parent = Split-Path -Parent $target
New-Item -ItemType Directory -Force -Path $parent | Out-Null
Assert-MediaPath $parent
$stage = Join-Path $parent ('.media-tools-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
try {
  if (!$ArchivePath) {
    $ArchivePath = Join-Path $stage 'publisher.zip'
    Receive-MediaArchive $ArchivePath
    Assert-MediaFile $ArchivePath $pin.archiveBytes $pin.archiveSha256
  }
  $content = Join-Path $stage 'media'
  New-Item -ItemType Directory -Path $content | Out-Null
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
  try {
    foreach ($file in $pin.files) {
      $entries = @($zip.Entries | Where-Object { $_.FullName -ceq $file.entry })
      if ($entries.Count -ne 1 -or $entries[0].Length -ne $file.bytes) { throw 'The media archive layout does not match the reviewed build.' }
      [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0],(Join-Path $content $file.name))
    }
  } finally { $zip.Dispose() }
  Assert-InstalledMedia $content
  try { [IO.Directory]::Move($content,$target) }
  catch [IO.IOException] {
    if ($Action -ne 'Provision') { throw }
    Assert-InstalledMedia $target
  }
  return $target
} finally {
  # Remove only this invocation's temporary archive and extraction staging.
  Remove-Item -LiteralPath $stage -Recurse -Force
}
