<#
.SYNOPSIS
    Установка и обновление локального окружения: FFmpeg + whisper.cpp + модели.

.DESCRIPTION
    Скачивает компоненты только из официальных источников и раскладывает их внутри папки проекта:
        tools\ffmpeg   FFmpeg — сборка gyan.dev (на неё ссылается ffmpeg.org)
        tools\whisper  whisper.cpp — GitHub Releases ggml-org/whisper.cpp
        models\        модель распознавания и VAD-модель — Hugging Face
    Каждый файл сверяется с SHA256. Системный PATH и переменные среды не изменяются.
    Повторный запуск безопасен: то, что уже установлено и проверено, пропускается.

.EXAMPLE
    .\setup.cmd
    Установить всё, чего не хватает.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\setup.ps1 -Force -SkipModels
    Переустановить FFmpeg и whisper.cpp последних версий, модели не трогать.
#>
[CmdletBinding()]
param(
    # Сборка whisper.cpp: blas (OpenBLAS — быстрее всего на CPU), cpu (без BLAS), cuda12 / cuda11 (видеокарты NVIDIA)
    [ValidateSet('cpu', 'blas', 'cuda12', 'cuda11')]
    [string] $WhisperVariant = 'blas',

    # 'latest' — последняя стабильная версия, либо конкретный тег: v1.9.4, b5130
    [string] $WhisperRelease = 'latest',

    # full — полная сборка (со встроенным фильтром whisper), essentials — облегчённая
    [ValidateSet('full', 'essentials')]
    [string] $FFmpegBuild = 'full',

    # Модель распознавания из репозитория ggerganov/whisper.cpp на Hugging Face
    [string] $Model = 'ggml-large-v3.bin',

    # VAD-модель Silero из репозитория ggml-org/whisper-vad ('' — не скачивать)
    [string] $VadModel = 'ggml-silero-v6.2.0.bin',

    [switch] $SkipFFmpeg,
    [switch] $SkipWhisper,
    [switch] $SkipModels,

    # Переустановить FFmpeg и whisper.cpp, даже если они уже установлены
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem

$Root      = Split-Path -Parent $PSScriptRoot
$ToolsDir  = Join-Path $Root 'tools'
$ModelsDir = Join-Path $Root 'models'
$Downloads = Join-Path $Root 'temp\downloads'
$Headers   = @{ 'User-Agent' = 'local-ffmpeg-whisper-setup' }

function Write-Step([string] $Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Write-Ok([string] $Text)   { Write-Host "    $Text" -ForegroundColor Green }
function Write-Info([string] $Text) { Write-Host "    $Text" }

function Test-Sha256([string] $Path, [string] $Expected) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -eq $Expected
}

# Запускает внешнюю программу из папки $WorkDir. Программе передаются только
# относительные пути, поэтому кириллица в пути к проекту ей не мешает.
function Invoke-Native([string] $WorkDir, [string] $Exe, [string[]] $Arguments) {
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # curl и tar пишут прогресс в stderr
    Push-Location -LiteralPath $WorkDir
    try { & $Exe @Arguments | Out-Host; $code = $LASTEXITCODE }
    finally { Pop-Location; $ErrorActionPreference = $eap }
    if ($code -ne 0) { throw "$Exe завершился с кодом $code" }
}

# Скачивание с докачкой и проверкой SHA256: сначала во временный .part, затем переименование.
function Get-RemoteFile([string] $Url, [string] $Destination, [string] $Sha256, [long] $Size = 0) {
    $name = Split-Path -Leaf $Destination
    $dir  = Split-Path -Parent $Destination
    if (Test-Path -LiteralPath $Destination) {
        if (-not $Sha256 -or (Test-Sha256 $Destination $Sha256)) { Write-Ok "уже есть, SHA256 совпадает: $name"; return }
        Write-Info "SHA256 не совпадает, файл будет скачан заново: $name"
        Remove-Item -LiteralPath $Destination -Force
    }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $part = "$Destination.part"
    $complete = $Size -gt 0 -and (Test-Path -LiteralPath $part) -and (Get-Item -LiteralPath $part).Length -eq $Size
    if (-not $complete) {
        Write-Info "скачивание $Url"
        $progress = if ([Console]::IsErrorRedirected) { '-sS' } else { '--progress-bar' }
        Invoke-Native $dir 'curl.exe' @('-L', '--fail', '--retry', '5', '--retry-delay', '3', '-C', '-', $progress, '-o', "$name.part", $Url)
    }
    if ($Sha256 -and -not (Test-Sha256 $part $Sha256)) {
        Remove-Item -LiteralPath $part -Force
        throw "SHA256 не совпал для $name. Файл удалён — запустите установку ещё раз."
    }
    Move-Item -LiteralPath $part -Destination $Destination -Force
    Write-Ok "скачан, SHA256 совпадает: $name"
}

# Распаковывает архив в соседнюю папку с тем же именем и возвращает путь к ней.
function Expand-Download([string] $Archive) {
    $dir  = Split-Path -Parent $Archive
    $leaf = Split-Path -Leaf $Archive
    $out  = Join-Path $dir ([IO.Path]::GetFileNameWithoutExtension($leaf))
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
    New-Item -ItemType Directory -Path $out | Out-Null
    if ($leaf -like '*.zip') {
        [IO.Compression.ZipFile]::ExtractToDirectory($Archive, $out)
    } else {
        # .7z распаковывает встроенный в Windows 10/11 tar.exe (libarchive)
        Invoke-Native $dir 'tar.exe' @('-xf', $leaf, '-C', (Split-Path -Leaf $out))
    }
    $out
}

function Install-FFmpeg {
    Write-Step "FFmpeg (сборка $FFmpegBuild, gyan.dev)"
    $dest = Join-Path $ToolsDir 'ffmpeg'
    if ((Test-Path -LiteralPath (Join-Path $dest 'bin\ffmpeg.exe')) -and -not $Force) {
        Write-Ok 'уже установлен (переустановка: -Force)'; return
    }
    $file = @{ full = 'ffmpeg-release-full.7z'; essentials = 'ffmpeg-release-essentials.zip' }[$FFmpegBuild]
    $url  = "https://www.gyan.dev/ffmpeg/builds/$file"
    $shaFile = Invoke-WebRequest -Uri "$url.sha256" -Headers $Headers -UseBasicParsing
    $sha = [regex]::Match([Text.Encoding]::ASCII.GetString($shaFile.RawContentStream.ToArray()), '[0-9a-fA-F]{64}').Value
    if (-not $sha) { throw "Не удалось получить SHA256 для $file" }

    $archive = Join-Path $Downloads $file
    Get-RemoteFile $url $archive $sha
    $unpacked = Expand-Download $archive
    $build = Get-ChildItem -LiteralPath $unpacked -Directory | Select-Object -First 1   # ffmpeg-X.Y.Z-full_build
    if (-not $build -or -not (Test-Path -LiteralPath (Join-Path $build.FullName 'bin\ffmpeg.exe'))) {
        throw 'В архиве FFmpeg не найден bin\ffmpeg.exe'
    }
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    Move-Item -LiteralPath $build.FullName -Destination $dest
    Remove-Item -LiteralPath $unpacked, $archive -Recurse -Force
    Write-Ok "установлен: $($build.Name)"
}

function Install-Whisper {
    Write-Step "whisper.cpp (вариант $WhisperVariant, github.com/ggml-org/whisper.cpp)"
    $dest = Join-Path $ToolsDir 'whisper'
    if ((Test-Path -LiteralPath (Join-Path $dest 'whisper-cli.exe')) -and -not $Force) {
        Write-Ok 'уже установлен (переустановка: -Force)'; return
    }
    $pattern = @{
        cpu    = '^whisper-bin-x64\.zip$'
        blas   = '^whisper-blas-bin-x64\.zip$'
        cuda12 = '^whisper-cublas-12[\d.]*-bin-x64\.zip$'
        cuda11 = '^whisper-cublas-11[\d.]*-bin-x64\.zip$'
    }[$WhisperVariant]

    $api = 'https://api.github.com/repos/ggml-org/whisper.cpp'
    $tag = if ($WhisperRelease -eq 'latest') { 'latest' } else { "tags/$WhisperRelease" }
    $release = Invoke-RestMethod -Uri "$api/releases/$tag" -Headers $Headers
    $build = $release
    $asset = $release.assets | Where-Object { $_.name -match $pattern } | Select-Object -First 1
    if (-not $asset) {
        # Бинарники стабильной версии публикуются в сборке bNNNN, собранной из того же коммита
        $commit = $release.target_commitish
        if ($commit -notmatch '^[0-9a-f]{40}$') {
            $commit = (Invoke-RestMethod -Uri "$api/commits/$($release.tag_name)" -Headers $Headers).sha
        }
        $candidates = Invoke-RestMethod -Uri "$api/releases?per_page=50" -Headers $Headers
        foreach ($r in $candidates) {
            if ($r.target_commitish -ne $commit) { continue }
            $asset = $r.assets | Where-Object { $_.name -match $pattern } | Select-Object -First 1
            if ($asset) { $build = $r; break }
        }
    }
    if (-not $asset) {
        throw "Не найдена сборка '$WhisperVariant' для whisper.cpp $($release.tag_name). Укажите её явно: -WhisperRelease bNNNN"
    }

    $sha = if ($asset.digest) { $asset.digest -replace '^sha256:', '' } else { $null }
    if (-not $sha) { Write-Info 'GitHub не сообщил SHA256 для этого файла — проверка пропущена' }
    $archive = Join-Path $Downloads $asset.name
    Get-RemoteFile $asset.browser_download_url $archive $sha $asset.size
    $unpacked = Expand-Download $archive
    $cli = Get-ChildItem -LiteralPath $unpacked -Recurse -Filter 'whisper-cli.exe' | Select-Object -First 1
    if (-not $cli) { throw 'В архиве whisper.cpp не найден whisper-cli.exe' }
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    Move-Item -LiteralPath $cli.DirectoryName -Destination $dest
    if (Test-Path -LiteralPath $unpacked) { Remove-Item -LiteralPath $unpacked -Recurse -Force }
    Remove-Item -LiteralPath $archive -Force

    $version = if ($build.tag_name -ne $release.tag_name) { "$($release.tag_name) (сборка $($build.tag_name))" } else { $release.tag_name }
    @(
        "whisper.cpp $version"
        "вариант: $WhisperVariant ($($asset.name))"
        "sha256: $sha"
        "источник: $($build.html_url)"
        "установлено: $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
    ) | Set-Content -LiteralPath (Join-Path $dest 'VERSION.txt') -Encoding UTF8
    Write-Ok "установлен: whisper.cpp $version"
}

function Install-HuggingFaceFile([string] $Repo, [string] $File) {
    $tree = Invoke-RestMethod -Uri "https://huggingface.co/api/models/$Repo/tree/main" -Headers $Headers
    $info = $tree | Where-Object { $_.path -eq $File } | Select-Object -First 1
    if (-not $info) { throw "Файл $File не найден в репозитории huggingface.co/$Repo" }
    Get-RemoteFile "https://huggingface.co/$Repo/resolve/main/$File" (Join-Path $ModelsDir $File) $info.lfs.oid $info.size
}

try {
    Write-Host "Папка проекта: $Root"
    foreach ($d in 'tools', 'models', 'import', 'export', 'temp') {
        New-Item -ItemType Directory -Force -Path (Join-Path $Root $d) | Out-Null
    }
    if (-not $SkipFFmpeg)  { Install-FFmpeg }
    if (-not $SkipWhisper) { Install-Whisper }
    if (-not $SkipModels) {
        Write-Step 'Модели (Hugging Face)'
        Install-HuggingFaceFile 'ggerganov/whisper.cpp' $Model
        if ($VadModel) { Install-HuggingFaceFile 'ggml-org/whisper-vad' $VadModel }
    }
    if ((Test-Path -LiteralPath $Downloads) -and -not (Get-ChildItem -LiteralPath $Downloads -Force)) {
        Remove-Item -LiteralPath $Downloads
    }
} catch {
    Write-Host "`nОШИБКА УСТАНОВКИ: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

& (Join-Path $PSScriptRoot 'check.ps1')
exit $LASTEXITCODE
