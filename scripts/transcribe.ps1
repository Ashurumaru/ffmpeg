<#
.SYNOPSIS
    Распознавание речи: аудио и видео из папки import -> текст и субтитры в папке export.

.DESCRIPTION
    Для каждого файла:
      1. ffprobe проверяет, что в файле есть звуковая дорожка;
      2. ffmpeg извлекает первую звуковую дорожку во временный WAV 16 кГц моно (папка temp);
      3. whisper-cli распознаёт речь без контекста предыдущего текста (защита от зацикливания);
         VAD-фильтр тишины включается сам, если есть VAD-модель;
      4. результаты сохраняются под именем исходного файла: интервью.mp4 -> интервью.txt, интервью.srt.
    Уже распознанные файлы пропускаются, перезапись — ключ -Force.

.EXAMPLE
    .\transcribe.cmd
    Распознать всё из папки import с настройками по умолчанию.

.EXAMPLE
    transcribe -Language ru -Formats txt,srt,vtt
    В консоли с активированным окружением: русский язык, три формата.

.EXAMPLE
    transcribe 'D:\Видео\лекция.mp4' -OutputDir 'D:\Субтитры' -Prompt 'Лекция по линейной алгебре.'
#>
[CmdletBinding()]
param(
    # Файлы и/или папки. По умолчанию — папка import.
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]] $Path,

    # Папка для результатов. По умолчанию — export.
    [string] $OutputDir,

    # Язык речи: auto — определить автоматически, либо код языка: ru, en, uk, de, fr, ...
    [string] $Language = 'auto',

    # Форматы результата через запятую: txt, srt, vtt, json, lrc, csv
    [string[]] $Formats = @('txt', 'srt'),

    # Перевести речь на английский вместо транскрипции на языке оригинала
    [switch] $Translate,

    # Подсказка для модели: имена, термины, стиль пунктуации
    [string] $Prompt,

    # Модель: имя файла из папки models или полный путь к файлу
    [string] $Model = 'ggml-large-v3.bin',

    # Потоки CPU (0 — все логические процессоры)
    [int] $Threads = 0,

    # Не использовать VAD (пропуск тишины и шума)
    [switch] $NoVad,

    # Передавать модели уже распознанный текст как контекст. По умолчанию выключено:
    # с контекстом Whisper на длинных записях может зациклиться и повторять одни и те же фразы
    [switch] $UseContext,

    # Искать файлы и во вложенных папках (структура папок повторится в export)
    [switch] $Recurse,

    # Перезаписывать уже существующие результаты
    [switch] $Force,

    # Сохранить подготовленный WAV (16 кГц, моно) рядом с результатами
    [switch] $KeepWav,

    # Дополнительные параметры whisper-cli одной строкой, например: "-ml 60 -sow"
    [string] $WhisperArgs
)

$ErrorActionPreference = 'Stop'

$Root      = Split-Path -Parent $PSScriptRoot
$ImportDir = Join-Path $Root 'import'
$ModelsDir = Join-Path $Root 'models'
$TempDir   = Join-Path $Root 'temp'
$FFmpeg    = Join-Path $Root 'tools\ffmpeg\bin\ffmpeg.exe'
$FFprobe   = Join-Path $Root 'tools\ffmpeg\bin\ffprobe.exe'
$Whisper   = Join-Path $Root 'tools\whisper\whisper-cli.exe'

$MediaExtensions = @(
    '.wav', '.mp3', '.m4a', '.aac', '.flac', '.ogg', '.oga', '.opus', '.wma', '.amr', '.aif', '.aiff', '.ac3', '.mka', '.caf',
    '.mp4', '.m4v', '.mkv', '.mov', '.avi', '.webm', '.wmv', '.flv', '.mpg', '.mpeg', '.ts', '.mts', '.m2ts', '.3gp', '.ogv', '.vob'
)
$FormatFlags = [ordered]@{ txt = '-otxt'; srt = '-osrt'; vtt = '-ovtt'; json = '-oj'; lrc = '-olrc'; csv = '-ocsv' }

# Аргумент командной строки по правилам Windows (кавычки и обратные слэши)
function ConvertTo-CommandLineArg([string] $Value) {
    if ($Value -and $Value -notmatch '[\s"]') { return $Value }
    '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

# Запуск программы из корня проекта. stdout читается построчно (с -ShowOutput — печатается),
# stderr собирается целиком: он нужен для текста ошибок и определённого языка.
function Invoke-Tool([string] $Exe, [string[]] $Arguments, [switch] $ShowOutput) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ($Arguments | ForEach-Object { ConvertTo-CommandLineArg $_ }) -join ' '
    $psi.WorkingDirectory = $Root
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $proc = [Diagnostics.Process]::Start($psi)
    try {
        $stderr = $proc.StandardError.ReadToEndAsync()
        $stdout = New-Object Text.StringBuilder
        while ($null -ne ($line = $proc.StandardOutput.ReadLine())) {
            [void] $stdout.AppendLine($line)
            if ($ShowOutput -and $line.Trim()) { Write-Host "    $($line.Trim())" -ForegroundColor Gray }
        }
        $proc.WaitForExit()
        [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = $stdout.ToString(); Errors = $stderr.Result }
    } finally {
        if (-not $proc.HasExited) { $proc.Kill() }   # прерывание по Ctrl+C
        $proc.Dispose()
    }
}

function Format-Duration([double] $Seconds) {
    $t = [TimeSpan]::FromSeconds([Math]::Round($Seconds))
    if ($t.TotalHours -ge 1) { return '{0}:{1:mm\:ss}' -f [int][Math]::Floor($t.TotalHours), $t }
    $t.ToString('m\:ss')
}

# Путь для whisper-cli: относительно корня проекта (кириллица в родительских папках не попадёт в аргументы)
function Get-ToolPath([string] $FullPath) {
    $prefix = $Root.TrimEnd('\') + '\'
    if ($FullPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $FullPath.Substring($prefix.Length) }
    $FullPath
}

# whisper-cli читает аргументы в ANSI-кодировке Windows (здесь cp1251), а текст подсказки ждёт в UTF-8.
# Записываем байты UTF-8 символами ANSI-кодировки: после обратного преобразования Windows
# программа получит ровно эти байты, и кириллица в подсказке работает.
function ConvertTo-AnsiArgument([string] $Text) {
    $acp = [int] (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage').ACP
    if ($acp -eq 65001) { return $Text }
    $encoding = [Text.Encoding]::GetEncoding($acp)
    if (-not $encoding.IsSingleByte) { return $Text }
    $encoding.GetString([Text.Encoding]::UTF8.GetBytes($Text))
}

$exitCode = 0
$jobName  = "job-$PID"
$jobRel   = "temp\$jobName"
try {
    foreach ($tool in $FFmpeg, $FFprobe, $Whisper) {
        if (-not (Test-Path -LiteralPath $tool)) { throw "Не найден $tool. Запустите setup.cmd" }
    }
    $unknown = @($Path | Where-Object { $_ -like '-*' })
    if ($unknown.Count) { throw "Неизвестный параметр: $($unknown -join ' '). Справка: Get-Help .\scripts\transcribe.ps1 -Detailed" }

    $Formats = @($Formats -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
    $badFormats = @($Formats | Where-Object { -not $FormatFlags.Contains($_) })
    if ($badFormats.Count -or -not $Formats.Count) {
        throw "Неизвестный формат: '$($badFormats -join ', ')'. Доступны: $($FormatFlags.Keys -join ', ')"
    }

    $modelPath = @($Model, (Join-Path $ModelsDir $Model)) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $modelPath) { throw "Модель не найдена: $Model (ищется по указанному пути и в папке models)" }
    $modelPath = (Resolve-Path -LiteralPath $modelPath).ProviderPath

    $vadPath = $null
    if (-not $NoVad) {
        $vadPath = Get-ChildItem -LiteralPath $ModelsDir -Filter 'ggml-silero-*.bin' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty FullName
    }

    if ($Threads -le 0) { $Threads = [Environment]::ProcessorCount }

    if (-not $OutputDir) { $OutputDir = Join-Path $Root 'export' }
    New-Item -ItemType Directory -Force -Path $OutputDir, $TempDir | Out-Null
    $OutputDir = (Resolve-Path -LiteralPath $OutputDir).ProviderPath

    # --- Список файлов ---
    if (-not $Path) { $Path = @($ImportDir) }
    $jobs = New-Object Collections.Generic.List[object]
    $targets = @{}
    foreach ($p in $Path) {
        $items = if (Test-Path -LiteralPath $p) { Get-Item -LiteralPath $p } else { Get-Item -Path $p -ErrorAction SilentlyContinue }
        if (-not $items) { Write-Warning "Не найдено: $p"; continue }
        foreach ($item in $items) {
            if ($item.PSIsContainer) {
                $base = $item.FullName
                $found = Get-ChildItem -LiteralPath $base -File -Recurse:$Recurse |
                    Where-Object { $MediaExtensions -contains $_.Extension.ToLowerInvariant() } | Sort-Object FullName
            } else {
                $base = $item.DirectoryName
                $found = @($item)
            }
            foreach ($file in $found) {
                $sub = $file.DirectoryName.Substring($base.Length).TrimStart('\')
                $dir = if ($sub) { Join-Path $OutputDir $sub } else { $OutputDir }
                $target = Join-Path $dir $file.BaseName
                # видео.mp4 и видео.mkv в одной папке не должны перезаписать друг друга
                if ($targets.ContainsKey($target)) { $target += '_' + $file.Extension.TrimStart('.') }
                $targets[$target] = $true
                $jobs.Add([pscustomobject]@{ File = $file; Target = $target })
            }
        }
    }

    if ($jobs.Count -eq 0) {
        Write-Host "Нет файлов для распознавания. Положите аудио или видео в папку:`n  $ImportDir" -ForegroundColor Yellow
    } else {
        Write-Host "Модель   : $(Split-Path -Leaf $modelPath)"
        Write-Host "Язык     : $Language$(if ($Translate) { ' (с переводом на английский)' })"
        Write-Host "Форматы  : $($Formats -join ', ')"
        Write-Host "VAD      : $(if ($vadPath) { Split-Path -Leaf $vadPath } else { 'выключен' })"
        Write-Host "Контекст : $(if ($UseContext -or $Prompt) { 'включён (на длинных записях возможны повторы)' } else { 'выключен (защита от зацикливания)' })"
        Write-Host "Потоки   : $Threads"
        Write-Host "Файлов   : $($jobs.Count) -> $OutputDir"

        $cliArgs = @('-m', (Get-ToolPath $modelPath), '-f', "$jobRel.wav", '-of', $jobRel, '-l', $Language, '-t', "$Threads")
        if ($Translate)   { $cliArgs += '-tr' }
        if ($Prompt)      { $cliArgs += @('--prompt', (ConvertTo-AnsiArgument $Prompt)) }
        # Без контекста (-mc 0) Whisper не зацикливается, но whisper.cpp тогда игнорирует и подсказку
        if (-not ($UseContext -or $Prompt)) { $cliArgs += @('-mc', '0') }
        if ($vadPath)     { $cliArgs += @('--vad', '-vm', (Get-ToolPath $vadPath)) }
        foreach ($f in $Formats) { $cliArgs += $FormatFlags[$f] }
        if ($WhisperArgs) { $cliArgs += @($WhisperArgs -split '\s+' | Where-Object { $_ }) }

        $done = 0; $skipped = 0; $failed = 0; $n = 0
        foreach ($job in $jobs) {
            $n++
            $src = $job.File
            Write-Host "`n[$n/$($jobs.Count)] $($src.FullName)" -ForegroundColor Cyan
            $existing = @($Formats | Where-Object { Test-Path -LiteralPath "$($job.Target).$_" })
            if (-not $Force -and $existing.Count -eq $Formats.Count) {
                Write-Host '    уже распознан, пропуск (перезаписать: -Force)' -ForegroundColor DarkGray
                $skipped++
                continue
            }
            try {
                $probe = Invoke-Tool $FFprobe @('-v', 'error', '-select_streams', 'a', '-show_entries', 'format=duration:stream=index', '-of', 'json', $src.FullName)
                if ($probe.ExitCode -ne 0) { throw "ffprobe не смог прочитать файл: $($probe.Errors.Trim())" }
                $info = $probe.Output | ConvertFrom-Json
                if (-not $info.streams) {
                    Write-Host '    нет звуковой дорожки, пропуск' -ForegroundColor Yellow
                    $skipped++
                    continue
                }
                $duration = 0.0
                [void] [double]::TryParse([string] $info.format.duration, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref] $duration)

                $timer = [Diagnostics.Stopwatch]::StartNew()
                Write-Host "    длительность $(Format-Duration $duration), подготовка звука..."
                $conv = Invoke-Tool $FFmpeg @('-hide_banner', '-nostdin', '-loglevel', 'error', '-y', '-i', $src.FullName,
                    '-map', '0:a:0', '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', "$jobRel.wav")
                if ($conv.ExitCode -ne 0) { throw "ffmpeg не смог извлечь звук: $($conv.Errors.Trim())" }

                Write-Host '    распознавание...'
                $result = Invoke-Tool $Whisper $cliArgs -ShowOutput
                if ($result.ExitCode -ne 0) {
                    $tail = ($result.Errors.Trim() -split "`r?`n" | Select-Object -Last 15) -join "`n"
                    throw "whisper-cli завершился с кодом $($result.ExitCode):`n$tail"
                }

                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $job.Target) | Out-Null
                $saved = foreach ($f in $Formats) {
                    $tmp = Join-Path $Root "$jobRel.$f"
                    if (Test-Path -LiteralPath $tmp) {
                        Move-Item -LiteralPath $tmp -Destination "$($job.Target).$f" -Force
                        Split-Path -Leaf "$($job.Target).$f"
                    }
                }
                if ($KeepWav) { Move-Item -LiteralPath (Join-Path $Root "$jobRel.wav") -Destination "$($job.Target).wav" -Force }
                $timer.Stop()

                $speed = if ($timer.Elapsed.TotalSeconds -gt 0) { $duration / $timer.Elapsed.TotalSeconds } else { 0 }
                $detected = [regex]::Match($result.Errors, 'auto-detected language: (\w+) \(p = ([\d.]+)\)')
                $langText = ''
                if ($detected.Success) {
                    $p = [double]::Parse($detected.Groups[2].Value, [Globalization.CultureInfo]::InvariantCulture)
                    $langText = ', язык: {0} ({1:P0})' -f $detected.Groups[1].Value, $p
                }
                Write-Host ('    готово за {0} (скорость {1:N1}x от реального времени{2})' -f (Format-Duration $timer.Elapsed.TotalSeconds), $speed, $langText) -ForegroundColor Green
                Write-Host "    сохранено: $($saved -join ', ')" -ForegroundColor Green
                $done++
            } catch {
                Write-Host "    ОШИБКА: $($_.Exception.Message)" -ForegroundColor Red
                $failed++
            } finally {
                Get-ChildItem -LiteralPath $TempDir -Filter "$jobName.*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            }
        }
        $color = if ($failed) { 'Yellow' } else { 'Green' }
        Write-Host "`nИтого: распознано $done, пропущено $skipped, с ошибками $failed. Результаты: $OutputDir" -ForegroundColor $color
        if ($failed) { $exitCode = 1 }
    }
} catch {
    Write-Host "ОШИБКА: $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
}
exit $exitCode
