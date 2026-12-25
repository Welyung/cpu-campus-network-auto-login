@echo off
chcp 65001 >nul
rem ============================================================
rem  Campus Network Auto-Login Manager (p.cpu.edu.cn)
rem  Double-click to run. All Chinese UI lives in the .ps1 file.
rem ============================================================
powershell -ExecutionPolicy Bypass -NoProfile -File "%~dp0manage_autologin.ps1"
if errorlevel 1 (
    echo.
    echo [ERROR] Manager exited with code %errorlevel%
    pause
)
