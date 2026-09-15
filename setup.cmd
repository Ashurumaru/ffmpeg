@echo off
rem Installs or updates ffmpeg, whisper.cpp and models inside this folder (see README.md).
rem Parameters are passed through, for example:   setup.cmd -Force -SkipModels
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\setup.ps1" %*
set "EXITCODE=%ERRORLEVEL%"
pause
exit /b %EXITCODE%
