@echo off
setlocal
set "isaac_trace_ps=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "isaac_trace_ps=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
if "%~1"=="" goto latest
"%isaac_trace_ps%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0startup-diagnostics\Capture.ps1" -ReplayPml "%~f1"
goto finish
:latest
"%isaac_trace_ps%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0startup-diagnostics\Capture.ps1" -ReplayLatest
:finish
set "isaac_trace_result=%errorlevel%"
if not "%isaac_trace_result%"=="0" pause
exit /b %isaac_trace_result%
