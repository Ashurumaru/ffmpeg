@echo off
rem Opens PowerShell with the portable ffmpeg + whisper.cpp environment already activated (env.ps1).
cd /d "%~dp0"
powershell.exe -NoExit -ExecutionPolicy Bypass -Command ". '.\env.ps1'"
