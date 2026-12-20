@echo off
chcp 65001 >nul
setlocal

rem ============================================================
rem  WorkBuddy network watch launcher
rem  Usage : double-click it
rem          or:  启动蹲守.cmd [minutes] [extra powershell args]
rem  Duration defaults to 480 minutes (8 hours). 0 = until Ctrl+C
rem ============================================================

set "SCRIPT=%~dp0Watch-WorkBuddyNet.ps1"
set "MINUTES=%~1"
set "EXTRA=%~2"
if "%MINUTES%"=="" set "MINUTES=480"

if not exist "%SCRIPT%" (
    echo [ERROR] Watch-WorkBuddyNet.ps1 not found next to this launcher.
    echo         Expected: %SCRIPT%
    pause
    exit /b 1
)

echo.
echo  WorkBuddy network watch
echo  Duration : %MINUTES% minutes  ^(Ctrl+C to stop early^)
echo  Targets  : WorkBuddy, workbuddy-*, qm-helper
echo  Reports  : %~dp0logs
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -DurationMinutes %MINUTES% -ProcessName "WorkBuddy,workbuddy-*,qm-helper" %EXTRA%

echo.
echo  Watch finished. Reports saved in: %~dp0logs
echo.

rem keep the window open only for interactive double-click runs
if "%~2"=="" pause
