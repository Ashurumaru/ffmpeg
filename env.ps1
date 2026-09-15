# Портативное окружение FFmpeg + whisper.cpp для текущей сессии PowerShell.
# Системный PATH и переменные среды Windows не меняются — всё действует до закрытия окна.
#
# Активация (точка и пробел в начале обязательны):
#     . .\env.ps1
#
# Если PowerShell пишет «выполнение сценариев отключено», сначала выполните:
#     Set-ExecutionPolicy -Scope Process Bypass
# или просто запустите console.cmd — он откроет окно с уже активированным окружением.

$env:MEDIA_TOOLS_ROOT  = $PSScriptRoot
$env:MEDIA_IMPORT      = Join-Path $PSScriptRoot 'import'
$env:MEDIA_EXPORT      = Join-Path $PSScriptRoot 'export'
$env:WHISPER_MODEL     = Join-Path $PSScriptRoot 'models\ggml-large-v3.bin'
$env:WHISPER_VAD_MODEL = Join-Path $PSScriptRoot 'models\ggml-silero-v6.2.0.bin'

foreach ($dir in (Join-Path $PSScriptRoot 'tools\whisper'), (Join-Path $PSScriptRoot 'tools\ffmpeg\bin')) {
    if (($env:PATH -split ';') -notcontains $dir) { $env:PATH = "$dir;$env:PATH" }
}

# whisper-cli и ffmpeg выводят текст в UTF-8: без этого кириллица при захвате вывода превращается в «кракозябры»
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
$OutputEncoding = New-Object Text.UTF8Encoding $false

Set-Alias -Name transcribe -Value (Join-Path $PSScriptRoot 'scripts\transcribe.ps1') -Scope Global

Write-Host "Окружение активировано: $env:MEDIA_TOOLS_ROOT" -ForegroundColor Green
Write-Host '  команды : ffmpeg, ffprobe, ffplay, whisper-cli, transcribe'
Write-Host "  модель  : $env:WHISPER_MODEL"
Write-Host "  import  : $env:MEDIA_IMPORT"
Write-Host "  export  : $env:MEDIA_EXPORT"
if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'tools\whisper\whisper-cli.exe'))) {
    Write-Warning 'whisper.cpp не установлен — запустите setup.cmd'
}
