# The installed bootstrap owns the trust anchor. Never use a key from a download.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'update-common.ps1')

function Read-StudioOffer([string]$Json,[string]$Modulus) {
  $item = ConvertFrom-Json -InputObject $Json
  if ($item -isnot [PSCustomObject] -or $item.version -isnot [string] -or
      $item.version -cnotmatch '\A(?:0|[1-9][0-9]{0,3})(?:\.(?:0|[1-9][0-9]{0,3})){3}\z' -or
      ($item.size -isnot [int] -and $item.size -isnot [long]) -or
      $item.size -lt 1 -or $item.size -gt 536870912 -or
      $item.sha256 -isnot [string] -or $item.sha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
      $item.signature -isnot [string]) { throw 'Invalid update.' }
  $key = [Security.Cryptography.RSAParameters]::new()
  $key.Modulus = [Convert]::FromBase64String($Modulus)
  $key.Exponent = [byte[]]@(1,0,1)
  $bytes = [Text.Encoding]::ASCII.GetBytes("studio.windows.x64.v1|$($item.version)|$($item.size)|$($item.sha256)")
  $rsa = [Security.Cryptography.RSA]::Create()
  try {
    $rsa.ImportParameters($key)
    if ($rsa.KeySize -ne 3072 -or !$rsa.VerifyData($bytes,[Convert]::FromBase64String($item.signature),
        [Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1)) {
      throw 'Invalid update signature.'
    }
  } finally { $rsa.Dispose() }
  return $item
}

function Read-CurrentVersion([string]$Root) {
  $path = Join-Path $Root 'current.version'
  Assert-NoReparsePath $path
  $version = [IO.File]::ReadAllText($path).Trim()
  Assert-ReleaseVersion $version
  return $version
}

function Receive-StudioAsset([string]$Asset,[IO.Stream]$Output,[long]$Limit,[int]$Seconds,[scriptblock]$Progress) {
  Add-Type -AssemblyName System.Net.Http
  $uri = [Uri]("https://github.com/launchsites/cross-platform-media-app/releases/latest/download/" + $Asset)
  $handler = [Net.Http.HttpClientHandler]::new()
  $handler.AllowAutoRedirect = $false
  $client = [Net.Http.HttpClient]::new($handler)
  $client.DefaultRequestHeaders.UserAgent.ParseAdd('Studio-Windows/1.0')
  $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($Seconds))
  try {
    for ($i=0; $i -lt 5; $i++) {
      if ($uri.Scheme -ne 'https' -or !$uri.IsDefaultPort -or $uri.UserInfo -or
          $uri.Host -notin @('github.com','release-assets.githubusercontent.com','objects.githubusercontent.com')) {
        throw 'Unexpected release host.'
      }
      $response = $client.GetAsync($uri,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$deadline.Token).GetAwaiter().GetResult()
      try {
        if ([int]$response.StatusCode -in @(301,302,303,307,308)) {
          $uri = [Uri]::new($uri,$response.Headers.Location)
          continue
        }
        if ([int]$response.StatusCode -eq 404) { throw 'No published asset.' }
        if ([int]$response.StatusCode -ne 200 -or $response.Content.Headers.ContentLength -gt $Limit) { throw 'Unavailable release.' }
        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $buffer = [byte[]]::new(131072)
        while ($true) {
          $deadline.Token.ThrowIfCancellationRequested()
          $read = $stream.ReadAsync($buffer,0,$buffer.Length,$deadline.Token).GetAwaiter().GetResult()
          if (!$read) { return }
          if ($Output.Length + $read -gt $Limit) { throw 'Oversized asset.' }
          $Output.Write($buffer,0,$read)
          if ($Progress) { & $Progress $Output.Length $Limit }
        }
      } finally { $response.Dispose() }
    }
    throw 'Too many redirects.'
  } finally { $deadline.Dispose(); $client.Dispose() }
}

function Expand-StudioUpdate($Offer,[string]$Zip,[string]$Dest,[string]$Root,[string]$Current) {
  if ([version]$Offer.version -le [version]$Current -or (Read-CurrentVersion $Root) -cne $Current) { throw 'Version changed.' }
  if ((Get-Item -LiteralPath $Zip).Length -ne $Offer.size -or
      (Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash -ne $Offer.sha256) { throw 'Update download damaged.' }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $registration = 'tools/tdlib/studio-registration.json'
  $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
  try {
    $seen = @{}
    [long]$total = 0
    foreach ($file in $archive.Entries) {
      $name = $file.FullName
      $total += $file.Length
      if ($name -eq $registration -or $seen.ContainsKey($name) -or $total -gt 2147483648 -or
          $seen.Count -ge 20000 -or $name.Length -gt 450 -or $name -notmatch '\A[a-zA-Z0-9_. ()+/-]+\z') {
        throw 'Unexpected release entry.'
      }
      foreach ($part in $name.Split('/')) {
        if (!$part -or $part.EndsWith('.') -or $part.EndsWith(' ') -or
            $part -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])([.]|$)') { throw 'Unsafe release path.' }
      }
      $seen[$name] = $true
    }
  } finally { $archive.Dispose() }
  if (Test-Path -LiteralPath $Dest) { throw 'Staging directory exists.' }
  [IO.Compression.ZipFile]::ExtractToDirectory($Zip,$Dest)
  $old = Join-Path (Join-Path $Root 'versions') $Current
  $local = Get-ReleaseFile $old $registration
  [IO.File]::Copy($local,(Join-Path $Dest $registration),$false)
  # The detached RSA signature covers the entire ZIP. The manifest still
  # authenticates the local registration bytes and every extracted file.
  $manifest = Assert-ReleaseTree $Dest '' -AllowUnsignedDevelopment
  if ($manifest.Version -cne $Offer.version) { throw 'Wrong release version.' }
  return $manifest
}
