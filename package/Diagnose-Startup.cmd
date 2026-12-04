@echo off
setlocal
set "isaac_trace_ps=%SystemRoot%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%isaac_trace_ps%" set "isaac_trace_ps=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%isaac_trace_ps%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0startup-diagnostics\Capture.ps1"
set "isaac_trace_result=%errorlevel%"
if not "%isaac_trace_result%"=="0" pause
exit /b %isaac_trace_result%
