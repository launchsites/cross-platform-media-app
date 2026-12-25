Unicode true
!include "MUI2.nsh"
!include "x64.nsh"
Name "Studio"
OutFile "Studio-Setup-${VERSION}.exe"
InstallDir "$LOCALAPPDATA\Programs\MediaWorkspace"
RequestExecutionLevel user
SetCompressor zlib
SetOverwrite off
!define MUI_ICON "app.ico"
!define MUI_UNICON "app.ico"
!define KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\StudioPrivate"
!define PS '"$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File'
!define MUI_WELCOMEPAGE_TEXT "Install Studio for this Windows account.$\r$\n$\r$\nClose OBS and Studio first. Stay online while setup downloads and verifies the video tools."
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_LICENSE "payload/THIRD_PARTY_LICENSES/native/GPL-3.0.txt"
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\Studio.exe"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"
!macro Check command message
 nsExec::ExecToStack /OEM '${PS} ${command}'
 Pop $0
 Pop $1
 StrCmp $0 "0" +4
 MessageBox MB_OK|MB_ICONSTOP "${message}" /SD IDOK
 SetErrorLevel 1
 Abort
!macroend
Function .onInit
 SetRegView 64
 ReadRegStr $0 HKLM "SOFTWARE\Microsoft\Windows NT\CurrentVersion" "CurrentBuildNumber"
 IntCmp $0 22000 check64 unsupported check64
 check64:
 ${If} ${RunningX64}
  Return
 ${EndIf}
 unsupported:
 MessageBox MB_OK|MB_ICONSTOP "Studio needs 64-bit Windows 11." /SD IDOK
 SetErrorLevel 1
 Abort
FunctionEnd
Section "Studio"
 IfFileExists "$INSTDIR\media_workspace_launcher.exe" existing
 IfFileExists "$INSTDIR\current.version" existing
 IfFileExists "$INSTDIR\versions\${VERSION}\*.*" existing begin
 existing:
 MessageBox MB_OK|MB_ICONSTOP "An installation already exists. Uninstall Studio in Windows Settings first. Your recordings stay on this PC." /SD IDOK
 SetErrorLevel 1
 Abort
 begin:
 InitPluginsDir
 SetOutPath "$PLUGINSDIR\maintenance"
 File "maintenance/*.ps1"
 File "maintenance/publisher.modulus"
 !insertmacro Check '"$PLUGINSDIR\maintenance\install-guard.ps1" -InstallRoot "$INSTDIR"' "Close Studio and OBS, then try again."
 SetOutPath "$PLUGINSDIR\payload"
 File /r "payload/*"
 DetailPrint "Downloading and checking video tools..."
 !insertmacro Check '"$PLUGINSDIR\payload\tools\windows-media-tools.ps1" -Action Provision' "Studio couldn't download or verify the video tools. Check your connection and run setup again."
 DetailPrint "Checking the Studio installation..."
 !insertmacro Check '"$PLUGINSDIR\maintenance\update-apply.ps1" -PayloadDirectory "$PLUGINSDIR\payload" -InstallRoot "$INSTDIR" -AllowUnsignedDevelopment' "Studio couldn't verify or install its files. Check free space and close Studio and OBS."
 SetOutPath "$INSTDIR\maintenance"
 File "maintenance/*.ps1"
 File "maintenance/publisher.modulus"
 SetOutPath "$INSTDIR"
 File "payload/media_workspace_launcher.exe"
 File "Studio.exe"
 WriteUninstaller "$INSTDIR\Uninstall.exe"
 CreateShortCut "$SMPROGRAMS\Studio.lnk" "$INSTDIR\Studio.exe"
 CreateShortCut "$SMPROGRAMS\Check for Studio updates.lnk" "$INSTDIR\Studio.exe" "/check"
 WriteRegStr HKCU "${KEY}" "DisplayName" "Studio"
 WriteRegStr HKCU "${KEY}" "DisplayVersion" "${VERSION}"
 WriteRegStr HKCU "${KEY}" "DisplayIcon" "$INSTDIR\media_workspace_launcher.exe"
 WriteRegStr HKCU "${KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
SectionEnd
Section "Uninstall"
 SetRegView 64
 !insertmacro Check '"$INSTDIR\maintenance\install-guard.ps1" -InstallRoot "$INSTDIR"' "Close Studio and OBS, then try again."
 Delete "$SMPROGRAMS\Studio.lnk"
 Delete "$INSTDIR\media_workspace_launcher.exe"
 Delete "$SMPROGRAMS\Check for Studio updates.lnk"
 Delete "$INSTDIR\Studio.exe"
 Delete "$INSTDIR\checking.lock"
 Delete "$INSTDIR\previous.version"
 Delete "$INSTDIR\current.version"
 Delete "$INSTDIR\maintenance.lock"
 !include "remove.nsh"
 RMDir "$INSTDIR\versions\${VERSION}"
 RMDir "$INSTDIR\versions"
 RMDir "$INSTDIR\maintenance"
 Delete "$INSTDIR\Uninstall.exe"
 RMDir "$INSTDIR"
 DeleteRegKey HKCU "${KEY}"
SectionEnd
