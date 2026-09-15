@echo off
rem Portable ffmpeg + whisper.cpp environment for cmd.exe (see README.md).
rem Usage inside an open console:   call env.cmd
rem Nothing is written to the system: variables live only in this console session.

set "MEDIA_TOOLS_ROOT=%~dp0"
set "MEDIA_TOOLS_ROOT=%MEDIA_TOOLS_ROOT:~0,-1%"
set "MEDIA_IMPORT=%MEDIA_TOOLS_ROOT%\import"
set "MEDIA_EXPORT=%MEDIA_TOOLS_ROOT%\export"
set "WHISPER_MODEL=%MEDIA_TOOLS_ROOT%\models\ggml-large-v3.bin"
set "WHISPER_VAD_MODEL=%MEDIA_TOOLS_ROOT%\models\ggml-silero-v6.2.0.bin"
set "PATH=%MEDIA_TOOLS_ROOT%\tools\ffmpeg\bin;%MEDIA_TOOLS_ROOT%\tools\whisper;%PATH%"

echo Environment ready: ffmpeg, ffprobe, ffplay, whisper-cli
echo   model : %WHISPER_MODEL%
echo   import: %MEDIA_IMPORT%
echo   export: %MEDIA_EXPORT%
