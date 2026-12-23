; Compiler candidate pinned by package-windows.ps1 to Inno Setup 7.1.1.
#ifndef PayloadRoot
  #error PayloadRoot is required
#endif
#ifndef ReleaseVersion
  #error ReleaseVersion is required
#endif
#ifndef BrandName
  #error BrandName is required
#endif
#ifndef Publisher
  #error Publisher is required
#endif
#ifndef OutputRoot
  #error OutputRoot is required
#endif
#ifndef SigningThumbprint
  #define SigningThumbprint ""
#endif
#ifndef DevelopmentUnsigned
  #define DevelopmentUnsigned ""
#endif
#ifndef ExternalMedia
  #define ExternalMedia ""
#endif

[Setup]
SetupIconFile={#InstallerIcon}
AppId={{9CC71498-6164-4B22-A2D4-C5A0A20A2D29}
AppName={#BrandName}
AppVersion={#ReleaseVersion}
AppPublisher={#Publisher}
DefaultDirName={localappdata}\Programs\MediaWorkspace
DisableDirPage=yes
DefaultGroupName={#BrandName}
PrivilegesRequired=lowest
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
MinVersion=10.0.22000
OutputDir={#OutputRoot}
OutputBaseFilename=media-workspace-{#ReleaseVersion}-windows-x64
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
LicenseFile={#PayloadRoot}\THIRD_PARTY_LICENSES\native\GPL-3.0.txt
UninstallDisplayIcon={app}\media_workspace_launcher.exe
CloseApplications=no
RestartApplications=no
AppMutex=Local\MediaWorkspaceLifecycle
SetupMutex=Local\MediaWorkspaceInstaller
DisableProgramGroupPage=yes

[Files]
Source: "maintenance\install-guard.ps1"; Flags: dontcopy noencryption
Source: "maintenance\update-common.ps1"; Flags: dontcopy noencryption
#if ExternalMedia == "yes"
Source: "{#PayloadRoot}\tools\windows-media-tools.ps1"; Flags: dontcopy noencryption
Source: "{#PayloadRoot}\tools\windows-media-tools.json"; Flags: dontcopy noencryption
#endif
Source: "{#PayloadRoot}\*"; DestDir: "{app}\versions\{#ReleaseVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#PayloadRoot}\media_workspace_launcher.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "maintenance\*"; DestDir: "{app}\maintenance"; Flags: ignoreversion

[Icons]
Name: "{group}\{#BrandName}"; Filename: "{app}\media_workspace_launcher.exe"

[Run]
Filename: "{app}\media_workspace_launcher.exe"; Description: "Open {#BrandName}"; Flags: nowait postinstall skipifsilent

[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
var ResultCode: Integer;
begin
  Result := '';
  if DirExists(ExpandConstant('{app}\versions\{#ReleaseVersion}')) then begin
    Result := 'This application version is already installed. It was not overwritten.';
    exit;
  end;
  ExtractTemporaryFile('install-guard.ps1');
  ExtractTemporaryFile('update-common.ps1');
  if not Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\install-guard.ps1') + '" -InstallRoot "' + ExpandConstant('{app}') + '"',
    '', SW_HIDE, ewWaitUntilTerminated, ResultCode) or (ResultCode <> 0) then begin
    Result := 'Close the recording application and OBS before installing. Active footage has not been stopped.';
    exit;
  end;
#if ExternalMedia == "yes"
  ExtractTemporaryFile('windows-media-tools.ps1');
  ExtractTemporaryFile('windows-media-tools.json');
  WizardForm.PreparingLabel.Caption := 'Checking media tools. First setup may download about 115 MB from their publisher.';
  if not ExecAndLogOutput(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\windows-media-tools.ps1') + '" -Action Provision',
    '', SW_HIDE, ewWaitUntilTerminated, ResultCode, nil) or (ResultCode <> 0) then
    Result := 'The verified media tools could not be prepared. Check internet access and available disk space, then retry. No Studio release or recordings were replaced.';
#endif
end;

procedure CurStepChanged(CurStep: TSetupStep);
var ResultCode: Integer; Args: String;
begin
  if CurStep = ssPostInstall then begin
    Args := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\maintenance\update-apply.ps1') +
      '" -AlreadyInstalled -PayloadDirectory "' + ExpandConstant('{app}\versions\{#ReleaseVersion}') +
      '" -InstallRoot "' + ExpandConstant('{app}') + '"';
    if '{#SigningThumbprint}' <> '' then Args := Args + ' -ExpectedThumbprint {#SigningThumbprint}';
    if '{#DevelopmentUnsigned}' = 'yes' then Args := Args + ' -AllowUnsignedDevelopment';
    if not ExecAndLogOutput(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'), Args,
       '', SW_HIDE, ewWaitUntilTerminated, ResultCode, nil) or (ResultCode <> 0) then
      RaiseException('The new release could not be activated. Previous release and user data were preserved.');
  end;
end;

function InitializeUninstall(): Boolean;
var ResultCode: Integer;
begin
  Result := Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\maintenance\install-guard.ps1') + '" -InstallRoot "' + ExpandConstant('{app}') + '"',
    '', SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
  if not Result then MsgBox('Close the recording application and OBS first. No recording was stopped.', mbInformation, MB_OK);
end;
