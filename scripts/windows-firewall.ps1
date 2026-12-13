# One-time privileged installer step, necessary because upstream OBS binds to all
# interfaces. Self-elevates through ordinary Windows UAC; the app stays unelevated.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Root)
$ErrorActionPreference = 'Stop'
$Root = [IO.Path]::GetFullPath($Root).TrimEnd('\')
# -File receives quoted argument strings (never -Command/evaluated user text).
# Quotes/newlines are invalid paths here and are rejected before elevation.
if ($Root.Contains('"') -or $Root.Contains("`n") -or $Root.Contains("`r") -or $PSCommandPath.Contains('"')) { throw 'Invalid setup path.' }
$exe = Join-Path $Root 'obs-33.0.3\bin\64bit\obs64.exe'
if (!(Test-Path -LiteralPath $exe)) { throw 'Install the pinned engine first.' }
$name = 'recording-workspace-obs-loopback-only'
$existing = Get-NetFirewallRule -PolicyStore ActiveStore -Name $name -ErrorAction SilentlyContinue
if ($existing) {
  $application = $existing | Get-NetFirewallApplicationFilter
  $addresses = $existing | Get-NetFirewallAddressFilter
  $ports = $existing | Get-NetFirewallPortFilter
  $expected = @('0.0.0.0-126.255.255.255','128.0.0.0-255.255.255.255')
  if ($existing.Enabled -ne 'True' -or $existing.Direction -ne 'Inbound' -or $existing.Action -ne 'Block' -or $existing.Profile -ne 'Any' -or $application.Program -ne $exe -or $ports.Protocol -ne 'TCP' -or $ports.LocalPort -ne 'Any' -or @(Compare-Object @($addresses.RemoteAddress) $expected).Count -ne 0) { throw 'An existing firewall rule differs from the required policy. Review it rather than silently replacing it.' }
  exit 0
}
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-Root', ('"' + $Root + '"'))
  $hostExecutable = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
  $child = Start-Process -FilePath $hostExecutable -ArgumentList $arguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru
  exit $child.ExitCode
}
New-NetFirewallRule -Name $name -DisplayName 'Recording engine: block network control' -Direction Inbound -Action Block -Profile Any -Program $exe -Protocol TCP -RemoteAddress @('0.0.0.0-126.255.255.255','128.0.0.0-255.255.255.255') | Out-Null
