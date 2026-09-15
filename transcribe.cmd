@echo off
rem Transcribes audio/video from .\import into .\export (see README.md).
rem Double-click it, drop files onto it, or pass parameters, for example:
rem   transcribe.cmd -Language ru -Formats txt,srt
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\transcribe.ps1" %*
set "EXITCODE=%ERRORLEVEL%"
pause
exit /b %EXITCODE%
