@echo off
chcp 65001 >nul
title WinForge
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"

rem --- Нужны права администратора: если их нет, перезапускаем себя через UAC ---
net session >nul 2>&1
if %errorlevel%==0 goto :admin
echo Запрашиваю права администратора...
if "%~1"=="" goto :elevate_noargs
"%PS%" -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
exit /b
:elevate_noargs
"%PS%" -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
exit /b

:admin
cd /d "%~dp0"
if not exist "WinForge.ps1" goto :missing
if not exist "profiles\extreme.json" goto :missing_profiles

rem --- Снимаем метку "скачано из интернета" со всех файлов релиза (zip с GitHub) ---
"%PS%" -NoProfile -Command "Get-ChildItem -LiteralPath '%~dp0' -Recurse -File | Unblock-File" >nul 2>&1

rem --- Политика выполнения Bypass действует только на этот запуск (аналог Set-ExecutionPolicy -Scope Process) ---
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0WinForge.ps1" %*

echo.
pause
exit /b

:missing
echo Не найден WinForge.ps1 рядом с start.bat. Распакуй архив целиком, а не запускай bat из архива.
pause
exit /b 1

:missing_profiles
echo Не найдена папка profiles. Распакуй архив целиком.
pause
exit /b 1
