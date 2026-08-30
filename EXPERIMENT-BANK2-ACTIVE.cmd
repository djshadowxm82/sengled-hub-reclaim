@echo off
setlocal
cd /d "%~dp0"

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator privileges...
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

echo.
echo ============================================================
echo  EXPERIMENTAL: Bank2-active Sengled hub normalization
echo ============================================================
echo.
echo This path is for testing hubs that currently report
echo /proc/bootbank=2. It backs up all flash before writing Bank1,
echo normalizes to Bank1, then continues to the normal Bank2 reclaim.
echo.

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Normalize-Bank2Active.ps1"
set "rc=%errorlevel%"
echo.
if not "%rc%"=="0" (
    echo Experiment stopped with exit code %rc%.
) else (
    echo Experiment completed successfully.
)
pause
exit /b %rc%
