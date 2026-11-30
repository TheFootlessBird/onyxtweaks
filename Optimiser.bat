@echo off
setlocal EnableExtensions DisableDelayedExpansion
rem ONYX Optimiser launcher (Optimiser.exe does the same job).
rem Optimiser.ps1 asks for administrator rights (UAC) itself, so this file never loops when
rem the Server service is off or UAC is disabled, and paths with ' & ( ) or spaces work.

rem Always the 64-bit Windows PowerShell 5.1, even when this file is started from a 32-bit program.
set "ONYX_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "ONYX_PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%ONYX_PS%" set "ONYX_PS=powershell.exe"

if not exist "%~dp0Optimiser.ps1" goto nofiles

"%ONYX_PS%" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Optimiser.ps1" %*
set "ONYX_RC=%ERRORLEVEL%"
rem 0 = closed normally or handed over to the elevated window; 1223 = UAC refused;
rem 4 = PowerShell locked down; 5 = unusable host. ONYX already explained the last three.
if "%ONYX_RC%"=="0" exit /b 0
if "%ONYX_RC%"=="1223" exit /b 1223
if "%ONYX_RC%"=="4" exit /b 4
if "%ONYX_RC%"=="5" exit /b 5

echo.
echo  ONYX Optimiser stopped unexpectedly (exit code %ONYX_RC%).
echo.
echo  Common causes:
echo   - A group policy blocks PowerShell scripts. In the list below, a MachinePolicy or
echo     UserPolicy of AllSigned or Restricted overrides ONYX - ask your administrator.
echo   - Windows blocked the downloaded files: right-click the zip, Properties, tick
echo     Unblock, OK, then extract it again.
echo   - Antivirus quarantined part of ONYX: restore it and exclude the ONYX folder.
echo   - The folder is incomplete: extract the whole zip again.
echo.
"%ONYX_PS%" -NoProfile -Command "Get-ExecutionPolicy -List | Format-Table -AutoSize | Out-String | Write-Host; Write-Host ('  Language mode: ' + $ExecutionContext.SessionState.LanguageMode)"
echo.
echo  Error details, if any: data\onyx-errors.log in the ONYX folder, or
echo  %%LOCALAPPDATA%%\ONYX-Optimiser\data\onyx-errors.log
echo.
pause
exit /b %ONYX_RC%

:nofiles
echo.
echo  ONYX Optimiser cannot find Optimiser.ps1 next to this file.
echo  If you opened it from inside the zip, extract the whole zip first
echo  (right-click the zip, Extract All), then start Optimiser.exe or Optimiser.bat
echo  from the extracted folder.
echo.
pause
exit /b 2
