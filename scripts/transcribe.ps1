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

    Файлы с двумя и более звуковыми дорожками (записи OBS: звук рабочего стола и микрофон) распознаются
    в режиме диалога:
      1. дорожки собеседника (-TrackThem) и микрофона (-TrackMe) извлекаются отдельно, с выравниванием громкости;
      2. whisper-cli распознаёт их по очереди, язык ru (если -Language не указан), с подсказкой из scripts\glossary.txt;
      3. фраза, попавшая в микрофон из колонок и распознанная на обеих дорожках, остаётся один раз (-LeakThreshold);
      4. результаты: имя.dialogue.txt (реплики по времени), имя.dialogue.srt, имя.them.srt, имя.me.srt.

.EXAMPLE
    .\transcribe.cmd
    Распознать всё из папки import с настройками по умолчанию.

.EXAMPLE
    transcribe 'import\звонок.mkv' -NameThem 'Лена' -NameMe 'Сергей'
    Запись OBS с двумя дорожками: диалог с именами участников вместо «Собеседник» и «Я».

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
    [string] $WhisperArgs,

    # Режим диалога (файлы с 2+ звуковыми дорожками): номер дорожки собеседника, звуковые дорожки считаются с нуля
    [ValidateRange(0, 99)]
    [int] $TrackThem = 0,

    # Режим диалога: номер дорожки микрофона (свой голос)
    [ValidateRange(0, 99)]
    [int] $TrackMe = 1,

    # Режим диалога: подпись реплик собеседника
    [string] $NameThem = 'Собеседник',

    # Режим диалога: подпись своих реплик
    [string] $NameMe = 'Я',

    # Режим диалога: порог сходства текстов (0..1), выше которого одна и та же фраза на обеих дорожках считается протечкой
    [ValidateRange(0.0, 1.0)]
    [double] $LeakThreshold = 0.8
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

# Режим диалога
$GlossaryFile    = Join-Path $PSScriptRoot 'glossary.txt'
$DialogueOutputs = @('dialogue.txt', 'dialogue.srt', 'them.srt', 'me.srt')
$MaxReplicaGapMs = 1500   # фразы одного участника с паузой короче этой склеиваются в одну реплику
$Utf8NoBom       = New-Object Text.UTF8Encoding $false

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

# --- Режим диалога ---

# Время реплики: ЧЧ:ММ:СС
function Format-Clock([long] $Ms) {
    $t = [TimeSpan]::FromMilliseconds($Ms)
    '{0:00}:{1:mm\:ss}' -f [int][Math]::Floor($t.TotalHours), $t
}

# Время субтитра: ЧЧ:ММ:СС,мс
function Format-SrtTime([long] $Ms) {
    $t = [TimeSpan]::FromMilliseconds($Ms)
    '{0:00}:{1:mm\:ss\,fff}' -f [int][Math]::Floor($t.TotalHours), $t
}

# Фразы из JSON whisper-cli (-ojf): время в мс от начала записи, текст и средняя вероятность токенов.
# При VAD whisper-cli пересчитывает на время записи только сегменты, время токенов не используется.
function Read-WhisperSegments([string] $JsonPath, $Track) {
    $json = [IO.File]::ReadAllText($JsonPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    foreach ($seg in @($json.transcription)) {
        $text = ([string] $seg.text).Trim()
        # для сравнения с другой дорожкой: нижний регистр, ё = е, без пунктуации
        $norm = ($text.ToLowerInvariant().Replace('ё', 'е') -replace '[^\p{L}\p{Nd}]+', ' ').Trim()
        if (-not $norm) { continue }
        $sum = 0.0; $count = 0
        foreach ($token in @($seg.tokens)) {
            if (([string] $token.text).StartsWith('[_')) { continue }   # служебные токены: [_BEG_], [_TT_...]
            $sum += [double] $token.p; $count++
        }
        [pscustomobject]@{
            Role = $Track.Role; Name = $Track.Name; Start = [long] $seg.offsets.from; End = [long] $seg.offsets.to
            Text = $text; Norm = $norm; P = $(if ($count) { $sum / $count } else { 0.0 }); Dropped = $false
        }
    }
}

# Протечка каналов: микрофон слышит собеседника из колонок, и одна фраза распознаётся на обеих дорожках.
# Из пары перекрывающихся по времени фраз разных ролей со сходством текста не ниже порога
# остаётся фраза с большей средней вероятностью (при равенстве — собеседника), вторая помечается Dropped.
# Возвращает список выброшенных пар.
function Remove-Leaks([object[]] $Segments, [double] $Threshold) {
    if (-not ('TranscribeTextSimilarity' -as [type])) {
        # Левенштейн на чистом PowerShell на часовой записи считался бы минутами
        Add-Type -TypeDefinition @'
public static class TranscribeTextSimilarity {
    // 1 - Levenshtein distance / length of the longer string
    public static double Ratio(string a, string b) {
        if (a.Length < b.Length) { string s = a; a = b; b = s; }
        if (a.Length == 0) return 1.0;
        int[] prev = new int[b.Length + 1], cur = new int[b.Length + 1];
        for (int j = 0; j <= b.Length; j++) prev[j] = j;
        for (int i = 1; i <= a.Length; i++) {
            cur[0] = i;
            for (int j = 1; j <= b.Length; j++) {
                int cost = a[i - 1] == b[j - 1] ? 0 : 1;
                cur[j] = System.Math.Min(System.Math.Min(prev[j] + 1, cur[j - 1] + 1), prev[j - 1] + cost);
            }
            int[] swap = prev; prev = cur; cur = swap;
        }
        return 1.0 - (double) prev[b.Length] / a.Length;
    }
}
'@
    }
    $them = @($Segments | Where-Object { $_.Role -eq 'them' } | Sort-Object Start)
    $me   = @($Segments | Where-Object { $_.Role -eq 'me' } | Sort-Object Start)
    $lo = 0
    foreach ($t in $them) {
        # фразы микрофона, закончившиеся до начала этой, не пересекутся и со следующими
        while ($lo -lt $me.Count -and $me[$lo].End -le $t.Start) { $lo++ }
        for ($j = $lo; $j -lt $me.Count -and $me[$j].Start -lt $t.End; $j++) {
            $m = $me[$j]
            if ($m.Dropped -or $m.End -le $t.Start) { continue }
            # при такой разнице длин нужное сходство недостижимо
            if ([Math]::Min($t.Norm.Length, $m.Norm.Length) / [Math]::Max($t.Norm.Length, $m.Norm.Length) -lt $Threshold) { continue }
            $similarity = [TranscribeTextSimilarity]::Ratio($t.Norm, $m.Norm)
            if ($similarity -lt $Threshold) { continue }
            $kept, $lost = if ($t.P -ge $m.P) { $t, $m } else { $m, $t }
            $lost.Dropped = $true
            [pscustomobject]@{ Dropped = $lost; Kept = $kept; Similarity = $similarity }
            if ($t.Dropped) { break }
        }
    }
}

# Подряд идущие фразы одного участника с короткой паузой между ними — одна реплика
function Merge-Replicas([object[]] $Segments) {
    $last = $null
    foreach ($seg in $Segments) {
        if ($last -and $last.Role -eq $seg.Role -and ($seg.Start - $last.End) -lt $MaxReplicaGapMs) {
            $last.Text += ' ' + $seg.Text
            $last.End = [Math]::Max($last.End, $seg.End)
            continue
        }
        if ($last) { $last }
        $last = [pscustomobject]@{ Role = $seg.Role; Name = $seg.Name; Start = $seg.Start; End = $seg.End; Text = $seg.Text }
    }
    if ($last) { $last }
}

# Файл с двумя и более звуковыми дорожками: дорожки распознаются по очереди и собираются в диалог
function Invoke-DialogueJob($Job, [double] $Duration, [int] $TrackCount) {
    foreach ($t in $Tracks) {
        if ($t.Index -ge $TrackCount) {
            throw "в файле звуковых дорожек: $TrackCount (номера 0..$($TrackCount - 1)), а для роли «$($t.Name)» указана дорожка $($t.Index). Проверьте -TrackThem и -TrackMe"
        }
    }
    if (-not $vadPath -and -not $NoVad) {
        throw "нет VAD-модели $ModelsDir\ggml-silero-*.bin, она нужна режиму диалога. Запустите setup.cmd или отключите VAD ключом -NoVad"
    }

    $timer = [Diagnostics.Stopwatch]::StartNew()
    Write-Host "    длительность $(Format-Duration $Duration), звуковых дорожек: $TrackCount — режим диалога, подготовка звука..."
    $ffArgs = @('-hide_banner', '-nostdin', '-loglevel', 'error', '-y', '-i', $Job.File.FullName)
    foreach ($t in $Tracks) {   # один проход по файлу, по выходу на дорожку
        $ffArgs += @('-map', "0:a:$($t.Index)", '-ac', '1', '-ar', '16000', '-af', 'loudnorm', '-c:a', 'pcm_s16le', "$jobRel.$($t.Role).wav")
    }
    $conv = Invoke-Tool $FFmpeg $ffArgs
    if ($conv.ExitCode -ne 0) { throw "ffmpeg не смог извлечь звук: $($conv.Errors.Trim())" }

    $segments = New-Object Collections.Generic.List[object]
    $k = 0
    foreach ($t in $Tracks) {
        $k++
        Write-Host "    [дорожка $k/$($Tracks.Count)] $($t.Name) (0:a:$($t.Index)): распознавание..." -ForegroundColor Cyan
        $result = Invoke-Tool $Whisper ($dialogueArgs + @('-f', "$jobRel.$($t.Role).wav", '-of', "$jobRel.$($t.Role)")) -ShowOutput
        if ($result.ExitCode -ne 0) {
            $tail = ($result.Errors.Trim() -split "`r?`n" | Select-Object -Last 15) -join "`n"
            throw "whisper-cli (дорожка «$($t.Name)») завершился с кодом $($result.ExitCode):`n$tail"
        }
        $json = Join-Path $Root "$jobRel.$($t.Role).json"
        if (-not (Test-Path -LiteralPath $json)) { throw "whisper-cli не сохранил JSON для дорожки «$($t.Name)»" }
        $before = $segments.Count
        foreach ($seg in @(Read-WhisperSegments $json $t)) { $segments.Add($seg) }
        Write-Host "    [дорожка $k/$($Tracks.Count)] $($t.Name): фраз $($segments.Count - $before)"
    }

    $leaks    = @(Remove-Leaks $segments $LeakThreshold)
    $kept     = @($segments | Where-Object { -not $_.Dropped } | Sort-Object Start, @{ Expression = { if ($_.Role -eq 'them') { 0 } else { 1 } } })
    $replicas = @(Merge-Replicas $kept)

    $target = $Job.Target
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    $saved = New-Object Collections.Generic.List[string]
    foreach ($t in $Tracks) {
        $tmp = Join-Path $Root "$jobRel.$($t.Role).srt"
        if (Test-Path -LiteralPath $tmp) {
            Move-Item -LiteralPath $tmp -Destination "$target.$($t.Role).srt" -Force
            $saved.Add((Split-Path -Leaf "$target.$($t.Role).srt"))
        }
    }

    $text = ($replicas | ForEach-Object { '[{0}] {1}: {2}' -f (Format-Clock $_.Start), $_.Name, $_.Text }) -join "`n`n"
    [IO.File]::WriteAllText("$target.dialogue.txt", $(if ($text) { "$text`n" } else { '' }), $Utf8NoBom)
    $saved.Add((Split-Path -Leaf "$target.dialogue.txt"))

    $i = 0
    $srt = foreach ($seg in $kept) { $i++; "$i`n$(Format-SrtTime $seg.Start) --> $(Format-SrtTime $seg.End)`n$($seg.Name): $($seg.Text)`n" }
    [IO.File]::WriteAllText("$target.dialogue.srt", ($srt -join "`n"), $Utf8NoBom)
    $saved.Add((Split-Path -Leaf "$target.dialogue.srt"))

    $logPath = "$target.dialogue.log"
    if ($leaks.Count) {
        $log = @("Протечка каналов: выброшено фраз $($leaks.Count), порог сходства $LeakThreshold", '')
        foreach ($leak in $leaks | Sort-Object { $_.Dropped.Start }) {
            $log += '[{0}] сходство {1:N2}' -f (Format-Clock $leak.Dropped.Start), $leak.Similarity
            foreach ($pair in @('выброшено', $leak.Dropped), @('оставлено', $leak.Kept)) {
                $s = $pair[1]
                $log += '  {0}: {1}, {2} --> {3}, вероятность {4:N2}: {5}' -f $pair[0], $s.Name, (Format-SrtTime $s.Start), (Format-SrtTime $s.End), $s.P, $s.Text
            }
            $log += ''
        }
        [IO.File]::WriteAllText($logPath, ($log -join "`n"), $Utf8NoBom)
        $saved.Add((Split-Path -Leaf $logPath))
    } elseif (Test-Path -LiteralPath $logPath) {
        Remove-Item -LiteralPath $logPath -Force   # лог прошлого распознавания этого файла
    }

    if ($KeepWav) {
        foreach ($t in $Tracks) { Move-Item -LiteralPath (Join-Path $Root "$jobRel.$($t.Role).wav") -Destination "$target.$($t.Role).wav" -Force }
    }
    $timer.Stop()

    $speed = if ($timer.Elapsed.TotalSeconds -gt 0) { $Duration / $timer.Elapsed.TotalSeconds } else { 0 }
    Write-Host ('    готово за {0} (скорость {1:N1}x от реального времени)' -f (Format-Duration $timer.Elapsed.TotalSeconds), $speed) -ForegroundColor Green
    if ($leaks.Count) {
        Write-Host "    протечка каналов: выброшено фраз $($leaks.Count), подробно — в $(Split-Path -Leaf $logPath)" -ForegroundColor Yellow
    } else {
        Write-Host '    протечка каналов: не найдена'
    }
    Write-Host "    реплик: $($replicas.Count), фраз: $($kept.Count)" -ForegroundColor Green
    Write-Host "    сохранено: $($saved -join ', ')" -ForegroundColor Green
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

    # Режим диалога: роли дорожек, язык и подсказка из глоссария
    if ($TrackThem -eq $TrackMe) { throw "-TrackThem и -TrackMe указывают на одну и ту же дорожку: $TrackMe" }
    $Tracks = @(
        [pscustomobject]@{ Role = 'them'; Name = $NameThem; Index = $TrackThem }
        [pscustomobject]@{ Role = 'me';   Name = $NameMe;   Index = $TrackMe }
    )
    $dialogueLanguage = if ($PSBoundParameters.ContainsKey('Language')) { $Language } else { 'ru' }
    $glossaryTerms = @()
    if (Test-Path -LiteralPath $GlossaryFile) {
        $glossaryTerms = @(Get-Content -LiteralPath $GlossaryFile -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
    }
    $dialoguePrompt = (@($Prompt, ($glossaryTerms -join ', ')) | Where-Object { $_ }) -join ' '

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

        # --carry-initial-prompt есть не во всех сборках whisper.cpp
        $carryPrompt = $false
        if ($dialoguePrompt) {
            $help = Invoke-Tool $Whisper @('-h')
            $carryPrompt = "$($help.Output)$($help.Errors)" -match '--carry-initial-prompt'
        }
        $glossaryInfo = "$(Get-ToolPath $GlossaryFile) — " + $(if ($glossaryTerms.Count) { "терминов: $($glossaryTerms.Count)" } else { 'пуст' })
        if ($Prompt) { $glossaryInfo += ', перед ним -Prompt' }
        if ($dialoguePrompt -and -not $carryPrompt) { $glossaryInfo += ', --carry-initial-prompt не поддерживается этой сборкой whisper-cli' }
        $glossaryInfo += if ($dialoguePrompt -or $UseContext) { ', контекст включён (на длинных записях возможны повторы)' } else { ', контекст выключен' }
        Write-Host "Диалог   : $NameThem = дорожка $TrackThem, $NameMe = дорожка $TrackMe, язык $dialogueLanguage (файлы с 2+ звуковыми дорожками)"
        Write-Host "Глоссарий: $glossaryInfo"
        Write-Host "Протечка : порог сходства $LeakThreshold"
        if ($dialoguePrompt.Length -gt 500) {
            Write-Warning "Подсказка режима диалога длинная ($($dialoguePrompt.Length) символов): whisper.cpp берёт не больше 224 токенов, часть терминов может не учитываться"
        }
        Write-Host "Файлов   : $($jobs.Count) -> $OutputDir"

        $cliArgs = @('-m', (Get-ToolPath $modelPath), '-f', "$jobRel.wav", '-of', $jobRel, '-l', $Language, '-t', "$Threads")
        if ($Translate)   { $cliArgs += '-tr' }
        if ($Prompt)      { $cliArgs += @('--prompt', (ConvertTo-AnsiArgument $Prompt)) }
        # Без контекста (-mc 0) Whisper не зацикливается, но whisper.cpp тогда игнорирует и подсказку
        if (-not ($UseContext -or $Prompt)) { $cliArgs += @('-mc', '0') }
        if ($vadPath)     { $cliArgs += @('--vad', '-vm', (Get-ToolPath $vadPath)) }
        foreach ($f in $Formats) { $cliArgs += $FormatFlags[$f] }
        if ($WhisperArgs) { $cliArgs += @($WhisperArgs -split '\s+' | Where-Object { $_ }) }

        # Режим диалога: -f и -of добавляются для каждой дорожки
        $dialogueArgs = @('-m', (Get-ToolPath $modelPath), '-l', $dialogueLanguage, '-t', "$Threads",
            '-ojf', '-osrt', '-ml', '180', '-sow', '-bo', '5', '-bs', '5')
        if ($Translate)      { $dialogueArgs += '-tr' }
        if ($dialoguePrompt) { $dialogueArgs += @('--prompt', (ConvertTo-AnsiArgument $dialoguePrompt)) }
        if ($carryPrompt)    { $dialogueArgs += '--carry-initial-prompt' }
        if (-not ($UseContext -or $dialoguePrompt)) { $dialogueArgs += @('-mc', '0') }
        if ($vadPath)        { $dialogueArgs += @('--vad', '-vm', (Get-ToolPath $vadPath), '--vad-max-speech-duration-s', '20') }
        if ($WhisperArgs)    { $dialogueArgs += @($WhisperArgs -split '\s+' | Where-Object { $_ }) }

        $done = 0; $skipped = 0; $failed = 0; $n = 0
        foreach ($job in $jobs) {
            $n++
            $src = $job.File
            Write-Host "`n[$n/$($jobs.Count)] $($src.FullName)" -ForegroundColor Cyan
            try {
                # Число звуковых дорожек определяет режим, а от режима зависит набор файлов результата
                $probe = Invoke-Tool $FFprobe @('-v', 'error', '-select_streams', 'a', '-show_entries', 'format=duration:stream=index', '-of', 'json', $src.FullName)
                if ($probe.ExitCode -ne 0) { throw "ffprobe не смог прочитать файл: $($probe.Errors.Trim())" }
                $info = $probe.Output | ConvertFrom-Json
                if (-not $info.streams) {
                    Write-Host '    нет звуковой дорожки, пропуск' -ForegroundColor Yellow
                    $skipped++
                    continue
                }
                $trackCount = @($info.streams).Count
                $outputs = if ($trackCount -ge 2) { $DialogueOutputs } else { $Formats }
                $existing = @($outputs | Where-Object { Test-Path -LiteralPath "$($job.Target).$_" })
                if (-not $Force -and $existing.Count -eq @($outputs).Count) {
                    Write-Host '    уже распознан, пропуск (перезаписать: -Force)' -ForegroundColor DarkGray
                    $skipped++
                    continue
                }
                $duration = 0.0
                [void] [double]::TryParse([string] $info.format.duration, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref] $duration)

                if ($trackCount -ge 2) {
                    Invoke-DialogueJob $job $duration $trackCount
                    $done++
                    continue
                }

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
