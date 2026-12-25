param([switch]$Manual)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$work = $null
$window = $null
$accepted = $false
$checkLock = $null
function Notice([string]$Text) {
  Add-Type -AssemblyName System.Windows.Forms
  [void][Windows.Forms.MessageBox]::Show($Text,'Studio','OK','Information')
}
try {
  . (Join-Path $PSScriptRoot 'online-update.ps1')
  $checkLock = [IO.File]::Open((Join-Path $root 'checking.lock'),'OpenOrCreate','ReadWrite','None')
  $current = Read-CurrentVersion $root
  $modulus = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'publisher.modulus')).Trim()
  $body = [IO.MemoryStream]::new()
  $timeout = if ($Manual) { 15 } else { 3 }
  try {
    Receive-StudioAsset 'studio-windows.json' $body 8192 $timeout $null
  } catch {
    if ($_.Exception.Message -eq 'No published asset.') {
      if ($Manual) { Notice 'No Windows update has been published.' }
      exit 0
    }
    throw
  }
  $offer = Read-StudioOffer ([Text.Encoding]::UTF8.GetString($body.ToArray())) $modulus
  if ([version]$offer.version -le [version]$current) {
    if ($Manual) { Notice "Studio $current is up to date." }
    exit 0
  }
  if (Get-Process -Name studio_app,obs64,recording_engine_probe -ErrorAction SilentlyContinue) {
    if ($Manual) { Notice 'Finish recording and close Studio and OBS before updating.' }
    exit 0
  }
  Add-Type -AssemblyName System.Windows.Forms
  [Windows.Forms.Application]::EnableVisualStyles()
  $box = [Windows.Forms.Form]::new()
  $box.Text = 'Studio update'
  $box.StartPosition = 'CenterScreen'
  $box.FormBorderStyle = 'FixedDialog'
  $box.MaximizeBox = $false
  $box.MinimizeBox = $false
  $box.ClientSize = [Drawing.Size]::new(430,154)
  $label = [Windows.Forms.Label]::new()
  $label.SetBounds(22,22,390,65)
  $label.Text = "Studio $($offer.version) is available ($([Math]::Ceiling($offer.size / 1MB)) MB).$([Environment]::NewLine)$([Environment]::NewLine)Your recordings and sign-ins stay on this PC."
  $box.Controls.Add($label)
  $yes = [Windows.Forms.Button]::new()
  $yes.SetBounds(265,100,140,34)
  $yes.Text = 'Update now'
  $yes.DialogResult = 'OK'
  $box.Controls.Add($yes)
  $later = [Windows.Forms.Button]::new()
  $later.SetBounds(150,100,105,34)
  $later.Text = 'Later'
  $later.DialogResult = 'Cancel'
  $box.CancelButton = $later
  $box.Controls.Add($later)
  try { $decision = $box.ShowDialog() } finally { $box.Dispose() }
  if ($decision -ne 'OK') { exit 0 }
  $accepted = $true
  Assert-DesktopQuiescent
  $work = Join-Path $root ('.online-' + [Guid]::NewGuid().ToString('N'))
  [void][IO.Directory]::CreateDirectory($work)
  Assert-NoReparsePath $work
  $zip = Join-Path $work 'update.zip'
  $staging = Join-Path $work 'app'
  $window = [Windows.Forms.Form]::new()
  $window.StartPosition = 'CenterScreen'
  $window.FormBorderStyle = 'FixedDialog'
  $window.ControlBox = $false
  $window.Text = 'Downloading Studio'
  $window.ClientSize = [Drawing.Size]::new(420,70)
  $bar = [Windows.Forms.ProgressBar]::new()
  $bar.SetBounds(20,22,380,24)
  $window.Controls.Add($bar)
  $window.Show()
  [Windows.Forms.Application]::DoEvents()
  $output = [IO.File]::Open($zip,'CreateNew','Write','None')
  try {
    Receive-StudioAsset "studio-windows-$($offer.version).zip" $output $offer.size 1200 {
      param($bytes,$limit)
      $bar.Value = [Math]::Floor(100*$bytes/$limit)
      $window.Text = "Downloading Studio - $($bar.Value)%"
      [Windows.Forms.Application]::DoEvents()
    }
  } finally { $output.Dispose() }
  $window.Text = 'Verifying and installing Studio'
  $bar.Style = 'Marquee'
  [Windows.Forms.Application]::DoEvents()
  $manifest = Expand-StudioUpdate $offer $zip $staging $root $current
  $data = Join-Path $env:LOCALAPPDATA 'MediaWorkspace\Capture'
  Assert-DatabaseCompatible $manifest $data
  if ($manifest.ContainsKey('MediaDelivery')) {
    & (Get-ReleaseFile $staging 'tools/windows-media-tools.ps1') -Action Provision -DataRoot $data | Out-Null
  }
  & (Join-Path $PSScriptRoot 'update-apply.ps1') -InstallRoot $root -PayloadDirectory $staging -AllowUnsignedDevelopment -RequiredCurrentVersion $current
  exit 10
} catch {
  if ($window) { $window.Hide() }
  if ($accepted) { Notice 'Studio could not finish the update. Your recordings are safe. Close OBS, check your connection and free space, then try again.' }
  elseif ($Manual) { Notice 'Studio could not check for a verified update. Please try again later.' }
  exit 1
} finally {
  if ($window) { $window.Dispose() }
  if ($work -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
  if ($checkLock) { $checkLock.Dispose() }
}
