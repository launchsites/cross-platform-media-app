Unicode true
SilentInstall silent
RequestExecutionLevel user
Icon "app.ico"
Name "Studio"
OutFile "Studio.exe"
!include "FileFunc.nsh"
Section
  ${GetParameters} $0
  StrCmp $0 "/check" 0 auto
    StrCpy $0 "-Manual"
    Goto check
  auto:
    StrCpy $0 ""
  check:
    ExecWait '"$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File "$EXEDIR\maintenance\check-update.ps1" $0' $1
    StrCmp $0 "-Manual" 0 launch
    StrCmp $1 "10" launch done
  launch:
    Exec '"$EXEDIR\media_workspace_launcher.exe"'
  done:
SectionEnd
