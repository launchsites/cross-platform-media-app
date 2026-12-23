# OBS's config necessarily holds a plaintext WebSocket secret. Protect its parent
# ACL; keep the canonical app credential DPAPI-protected. Never log returned JSON.
[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$Root,
  [ValidateSet('Install','Launch','CloseIdle')][string]$Action = 'Launch',
  [string]$RecordingDirectory = (Join-Path ([Environment]::GetFolderPath('MyVideos')) 'Recordings'),
  [ValidateRange(1024,65535)][int]$Port = 4457
)
$ErrorActionPreference = 'Stop'
# A launcher may inherit PowerShell 7's module search path. Load the matching
# Windows PowerShell hash and manifest commands from this host's own directory.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
  Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
  Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
}

$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'windows-engine-policy.ps1')
$version = '33.0.3'
$sha256 = '18a68c325adbda6f6082d5281021a8d1e35a6432842800618e8690b71925c107'
$Root = Assert-ManagedEngineRoot $Root -Installing:($Action -eq 'Install')
if ($Root.Contains("`n") -or $RecordingDirectory.Contains("`n") -or $RecordingDirectory.Contains("`r")) { throw 'Invalid path.' }
$install = Join-Path $Root "obs-$version"
$exe = Join-Path $install 'bin\64bit\obs64.exe'
$config = Join-Path $install 'config\obs-studio'
$credentialFile = Join-Path $Root 'engine-credential.dpapi'
$marker = Join-Path $Root 'managed-engine.json'
$ruleName = 'recording-workspace-obs-loopback-only'
foreach ($ownedPath in @($install,$config,$credentialFile,$marker)) { Assert-ManagedEnginePath $ownedPath }

function Protect-Directory([string]$directory) {
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
  $acl = New-Object Security.AccessControl.DirectorySecurity
  $acl.SetAccessRuleProtection($true, $false)
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
  $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
  foreach ($sid in @($identity, (New-Object Security.Principal.SecurityIdentifier('S-1-5-18')))) {
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inherit, 'None', 'Allow')))
  }
  Set-Acl -LiteralPath $directory -AclObject $acl
}

function Register-NativeWatchdog {
  $nativeJournalRoot = Join-Path $Root 'native-recordings'
  New-Item -ItemType Directory -Force -Path $nativeJournalRoot | Out-Null
  $policyPath = Join-Path $Root 'segment-policy.json'
  if (!(Test-Path -LiteralPath $policyPath)) { @{schemaVersion=1; durationSeconds=300; targetBytes=1700000000} | ConvertTo-Json -Compress | Set-Content -Encoding UTF8 -LiteralPath $policyPath }
  $watchdogSource = Join-Path $PSScriptRoot 'windows-segment-watchdog.lua'
  if (!(Test-Path -LiteralPath $watchdogSource)) { throw 'The managed native segment watchdog is missing from the application package.' }
  $watchdog = Join-Path $Root 'segment-watchdog.lua'
  Copy-Item -LiteralPath $watchdogSource -Destination $watchdog -Force
  $sceneRoot = Join-Path $config 'basic\scenes'
  New-Item -ItemType Directory -Force -Path $sceneRoot | Out-Null
  $sceneFile = Join-Path $sceneRoot 'capture.json'
  if (Test-Path -LiteralPath $sceneFile) {
    $collection = Get-Content -Raw -LiteralPath $sceneFile | ConvertFrom-Json
  } else {
    $collection = [PSCustomObject]@{name='capture'; current_scene='recording-workspace'; current_program_scene='recording-workspace';
      scene_order=@(@{name='recording-workspace'}); sources=@(@{name='recording-workspace'; uuid=[Guid]::NewGuid().ToString(); id='scene'; versioned_id='scene'; settings=@{items=@()}})}
  }
  if (!$collection.PSObject.Properties['modules'] -or $null -eq $collection.modules) { $collection | Add-Member -NotePropertyName modules -NotePropertyValue ([PSCustomObject]@{}) }
  $scripts = @()
  if ($collection.modules.PSObject.Properties['scripts-tool']) { $scripts = @($collection.modules.'scripts-tool' | Where-Object { $_.path -ne $watchdog }) }
  $scripts += @{path=$watchdog; settings=@{policy_path=$policyPath; journal_root=$nativeJournalRoot}}
  $collection.modules | Add-Member -Force -NotePropertyName 'scripts-tool' -NotePropertyValue $scripts
  $collection | ConvertTo-Json -Depth 100 | Set-Content -Encoding UTF8 -LiteralPath $sceneFile
}

if ($Action -eq 'Install') {
  # Refuse before changing any ACL/profile while a native output might be active.
  $active = @(Get-Process obs64 -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
  if ($active.Count -gt 0) { throw 'The managed engine is running. Close its idle instance before preparing new profiles.' }
  Protect-Directory $Root
  '{"owner":"recording-workspace","schemaVersion":1}' | Set-Content -Encoding UTF8 -LiteralPath $marker
  if (!(Test-Path -LiteralPath $exe)) {
    $archive = Join-Path $Root "obs-$version.download.zip"
    $staging = Join-Path $Root "obs-$version.staging"
    if (Test-Path -LiteralPath $staging) { throw 'Previous installation staging exists. Review it before retrying.' }
    Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/obsproject/obs-studio/releases/download/$version/OBS-Studio-$version-Windows-x64.zip" -OutFile $archive
    if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha256) { throw 'OBS download integrity check failed.' }
    Expand-Archive -LiteralPath $archive -DestinationPath $staging
    if (!(Test-Path -LiteralPath (Join-Path $staging 'bin\64bit\obs64.exe'))) { throw 'Unexpected OBS archive layout.' }
    Move-Item -LiteralPath $staging -Destination $install
    # This removes only our verified installer archive, never footage.
    Remove-Item -LiteralPath $archive
  }
  # OBS's pinned portable ZIP contains no Visual C++ runtime. Its child process
  # cannot use DLLs beside the Flutter app; provide its verified local copies.
  Copy-ManagedObsRuntime $PSScriptRoot (Split-Path -Parent $exe)
  Protect-Directory $config
  if (!(Test-Path -LiteralPath $credentialFile)) {
    $random = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($random); $rng.Dispose()
    $secret = [Convert]::ToBase64String($random)
    ConvertFrom-SecureString (ConvertTo-SecureString $secret -AsPlainText -Force) | Set-Content -NoNewline -LiteralPath $credentialFile
  }
  $appConfig = Join-Path $config 'global.ini'
  if (!(Test-Path -LiteralPath $appConfig)) { "[General]`nEnableAutoUpdates=false" | Set-Content -Encoding UTF8 -LiteralPath $appConfig }
  $userConfig = Join-Path $config 'user.ini'
  if (!(Test-Path -LiteralPath $userConfig)) { "[General]`nConfirmOnExit=true`nFirstRun=true" | Set-Content -Encoding UTF8 -LiteralPath $userConfig }
  $profile = Join-Path $config 'basic\profiles\capture'
  New-Item -ItemType Directory -Force -Path $profile | Out-Null
  New-Item -ItemType Directory -Force -Path $RecordingDirectory | Out-Null
  if (!(Test-Path -LiteralPath (Join-Path $profile 'basic.ini'))) {
    # Native size rotation stays active if the Flutter process exits. Duration
    # rotation runs independently in the native watchdog as well.
    @"
[General]
Name=capture
[Output]
Mode=Advanced
FilenameFormatting=%CCYY-%MM-%DD_%hh-%mm-%ss
OverwriteIfExists=false
[Video]
BaseCX=1920
BaseCY=1080
OutputCX=1920
OutputCY=1080
FPSType=0
FPSCommon=60
[Audio]
SampleRate=48000
ChannelSetup=Stereo
[AdvOut]
RecType=Standard
RecFilePath=$RecordingDirectory
RecFormat2=mkv
RecEncoder=obs_x264
RecTracks=1
RecSplitFile=true
RecSplitFileType=Size
RecSplitFileSize=1600
Track1Name=Complete mix
Track2Name=Gameplay
Track3Name=Microphone
Track4Name=Voice chat
Track1Bitrate=192
Track2Bitrate=192
Track3Bitrate=192
Track4Bitrate=192
"@ | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $profile 'basic.ini')
    '{"rate_control":"CRF","crf":20,"preset":"veryfast","keyint_sec":2}' | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $profile 'recordEncoder.json')
  }
  # Probe actual registered encoders in a separate process before OBS starts.
  # A missing/failed probe is disclosed as software fallback, never guessed GPU support.
  $encoder = 'obs_x264'
  $capabilities = @{schemaVersion=1; obsVersion=$version; performanceVerified=$false; encoders=@(); probeStatus='unavailable'}
  $probe = Join-Path $PSScriptRoot 'recording_engine_probe.exe'
  $active = @(Get-Process obs64 -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
  if ($active.Count -gt 0) { throw 'The managed engine is already running. Close the application and its idle managed engine before provisioning new profiles.' }
  if (Test-Path -LiteralPath $probe) {
    $probeProcess = [Diagnostics.Process]::new()
    try {
      $probeProcess.StartInfo = [Diagnostics.ProcessStartInfo]::new()
      $probeProcess.StartInfo.FileName = $probe
      $probeProcess.StartInfo.Arguments = '"' + $install + '"'
      $probeProcess.StartInfo.UseShellExecute = $false
      $probeProcess.StartInfo.CreateNoWindow = $true
      $probeProcess.StartInfo.RedirectStandardOutput = $true
      $probeProcess.StartInfo.RedirectStandardError = $true
      if (!$probeProcess.Start()) { throw 'Encoder probe did not start.' }
      $probeOutput = $probeProcess.StandardOutput.ReadToEndAsync()
      $probeError = $probeProcess.StandardError.ReadToEndAsync()
      if (!$probeProcess.WaitForExit(20000)) {
        # Only this capability-only helper is terminated, never OBS or output.
        $probeProcess.Kill()
        $null = $probeProcess.WaitForExit(5000)
        throw 'Encoder probe timed out.'
      }
      $raw = $probeOutput.GetAwaiter().GetResult()
      if ($raw.Length -gt 65536) { throw 'Encoder probe returned excessive output.' }
      if ($probeProcess.ExitCode -eq 0) {
        $candidate = $raw | ConvertFrom-Json
        if ($candidate.schemaVersion -eq 1 -and $candidate.obsVersion -eq $version) {
          $capabilities = $candidate
          $ids = @($candidate.encoders | ForEach-Object { $_.id })
          foreach ($preferred in @('obs_nvenc_h264_tex','obs_qsv11_v2','h264_texture_amf','obs_x264')) {
            if ($ids -contains $preferred) { $encoder = $preferred; break }
          }
        }
      }
    } catch { Write-Warning 'Hardware encoder detection was unavailable; using the software compatibility preset.' }
    finally { $probeProcess.Dispose() }
  }
  $capabilities | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $Root 'encoder-capabilities.json')
  $base = Get-Content -Raw -LiteralPath (Join-Path $profile 'basic.ini')
  foreach ($quality in @('standard','high','best')) {
    $qualityProfile = Join-Path $config "basic\profiles\capture-$quality"
    New-Item -ItemType Directory -Force -Path $qualityProfile | Out-Null
    if (Test-Path -LiteralPath (Join-Path $qualityProfile 'basic.ini')) { continue }
    $quantizer = @{standard=22; high=20; best=18}[$quality]
    $record = @{rate_control='CRF'; crf=$quantizer; preset='veryfast'; keyint_sec=2}
    if ($encoder -eq 'obs_nvenc_h264_tex') { $record = @{rate_control='CQP'; cqp=$quantizer; preset='p4'; tune='hq'; multipass='disabled'; keyint_sec=2; lookahead=$false} }
    if ($encoder -eq 'obs_qsv11_v2') { $record = @{rate_control='ICQ'; icq_quality=$quantizer; target_usage='TU4'; keyint_sec=2} }
    if ($encoder -eq 'h264_texture_amf') { $record = @{rate_control='CQP'; cqp=$quantizer; preset='balanced'; keyint_sec=2} }
    $stream = @{} + $record
    $stream.rate_control = 'CBR'; $stream.bitrate = 6000
    $ini = [regex]::Replace($base, '(?m)^Name=capture\r?$', "Name=capture-$quality")
    $ini = [regex]::Replace($ini, '(?m)^RecEncoder=.*\r?$', "RecEncoder=$encoder`nEncoder=$encoder`nTrackIndex=1`nApplyServiceSettings=true")
    $ini = $ini.Replace('OverwriteIfExists=false', "OverwriteIfExists=false`nReconnect=true`nRetryDelay=2`nMaxRetries=20")
    $ini | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $qualityProfile 'basic.ini')
    $record | ConvertTo-Json -Compress | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $qualityProfile 'recordEncoder.json')
    $stream | ConvertTo-Json -Compress | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $qualityProfile 'streamEncoder.json')
  }
  Register-NativeWatchdog
  'OBS installed. Local firewall protection is required before launch.' | Write-Output
  exit 0
}

if (!(Test-Path -LiteralPath $marker) -or !(Test-Path -LiteralPath $exe) -or !(Test-Path -LiteralPath $credentialFile)) { throw 'Recording engine is not installed.' }
if ($Action -eq 'CloseIdle') {
  $closeConfig = Join-Path $config 'user.ini'
  if ((Test-Path -LiteralPath $closeConfig) -and (Get-Content -Raw -LiteralPath $closeConfig) -match '(?im)^\s*ConfirmOnExit\s*=\s*(false|0)\s*$') { throw 'Re-enable managed OBS active-output close confirmation before requesting an automatic shutdown.' }
  # Caller already checked authenticated record/stream state. OBS's own close
  # confirmation remains enabled as a final guard against an active-output race.
  # Hidden tray windows are omitted by Process.MainWindowHandle, so enumerate
  # only the exact owned PID's unowned Qt main window with the OBS title.
  $owned = @(Get-Process obs64 -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
  if ($owned.Count -eq 0) { @{closed=$true} | ConvertTo-Json -Compress; exit 0 }
  if ($owned.Count -ne 1) { throw 'Multiple managed engine processes require diagnostic review.' }
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class RecordingOwnedWindow {
  delegate bool EnumProc(IntPtr window, IntPtr parameter);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr parameter);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder title, int maximum);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder name, int maximum);
  [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr window, uint command);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
  public static bool Close(uint pid) {
    var candidates = new List<IntPtr>();
    EnumWindows((window, ignored) => {
      uint owner; GetWindowThreadProcessId(window, out owner);
      if (owner != pid || GetWindow(window, 4) != IntPtr.Zero) return true;
      var title = new StringBuilder(2048); var name = new StringBuilder(256);
      GetWindowText(window, title, title.Capacity); GetClassName(window, name, name.Capacity);
      if (title.ToString().StartsWith("OBS ", StringComparison.Ordinal) && name.ToString().StartsWith("Qt", StringComparison.Ordinal)) candidates.Add(window);
      return true;
    }, IntPtr.Zero);
    return candidates.Count == 1 && PostMessage(candidates[0], 0x0010, IntPtr.Zero, IntPtr.Zero);
  }
}
'@
  $process = $owned[0]
  if ($process.HasExited) { @{closed=$true} | ConvertTo-Json -Compress; exit 0 }
  if (![RecordingOwnedWindow]::Close([uint32]$process.Id)) { throw 'The managed engine main window could not be identified safely.' }
  $closed = $process.WaitForExit(15000)
  @{closed=$closed} | ConvertTo-Json -Compress
  exit 0
}

# OBS upstream has no loopback-only binding. Fail closed until firewall policy
# blocks non-loopback IPv4 clients, and disable IPv6 binding at launch.
$profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
if ($profiles.Count -ne 3 -or @($profiles | Where-Object { $_.Enabled -ne 'True' }).Count -ne 0) { throw 'Windows Firewall must be enabled for recording engine isolation.' }
$rule = Get-NetFirewallRule -PolicyStore ActiveStore -Name $ruleName -ErrorAction SilentlyContinue
if (!$rule -or $rule.Enabled -ne 'True' -or $rule.Direction -ne 'Inbound' -or $rule.Action -ne 'Block' -or $rule.Profile -ne 'Any') { throw 'Required recording engine firewall isolation is missing.' }
$application = $rule | Get-NetFirewallApplicationFilter
$addresses = $rule | Get-NetFirewallAddressFilter
$ports = $rule | Get-NetFirewallPortFilter
if ($application.Program -ne $exe -or $ports.Protocol -ne 'TCP' -or $ports.LocalPort -ne 'Any') { throw 'Recording engine firewall rule does not match this engine.' }
$expected = @('0.0.0.0-126.255.255.255','128.0.0.0-255.255.255.255')
if (@(Compare-Object @($addresses.RemoteAddress) $expected).Count -ne 0) { throw 'Recording engine firewall addresses are unsafe.' }
$secure = Read-ManagedObsCredential $credentialFile
$credential = New-Object PSCredential('engine', $secure)
$password = $credential.GetNetworkCredential().Password
$running = @(Get-Process obs64 -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
if ($running.Count -eq 0) {
  Copy-ManagedObsRuntime $PSScriptRoot (Split-Path -Parent $exe)
  Register-NativeWatchdog
  $pluginConfig = Join-Path $config 'plugin_config\obs-websocket'
  New-Item -ItemType Directory -Force -Path $pluginConfig | Out-Null
  @{first_load=$false; server_enabled=$true; server_port=$Port; alerts_enabled=$false; auth_required=$true; server_password=$password} |
    ConvertTo-Json -Compress | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $pluginConfig 'config.json')
  Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe) -WindowStyle Minimized -ArgumentList @('--portable','--multi','--minimize-to-tray','--profile','capture-standard','--collection','capture','--websocket_ipv4_only') | Out-Null
}
@{port=$Port; password=$password} | ConvertTo-Json -Compress
