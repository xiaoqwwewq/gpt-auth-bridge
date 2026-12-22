@echo off
setlocal
chcp 65001 >nul
cd /d "%~dp0" || exit /b 1
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\install-project.ps1" %*
set "INSTALL_EXIT=%ERRORLEVEL%"
if not "%INSTALL_EXIT%"=="0" (
  echo.
  echo Installation failed with exit code %INSTALL_EXIT%.
  pause
)
exit /b %INSTALL_EXIT%
