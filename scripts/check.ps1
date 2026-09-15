<#
.SYNOPSIS
    Проверка окружения: FFmpeg, whisper.cpp, модели и рабочие папки.

.DESCRIPTION
    Ничего не скачивает и не изменяет.
    Код выхода: 0 — всё готово, 1 — чего-то не хватает (запустите setup.cmd).
#>
[CmdletBinding()]
param()

$Root = Split-Path -Parent $PSScriptRoot
$script:Problems = 0

function Write-Check([bool] $Ok, [string] $Name, [string] $Detail, [switch] $Optional) {
    if ($Ok)           { $mark = '[ OK ]'; $color = 'Green' }
    elseif ($Optional) { $mark = '[ -- ]'; $color = 'Yellow' }
    else               { $mark = '[FAIL]'; $color = 'Red'; $script:Problems++ }
    Write-Host ('  {0} {1,-15} {2}' -f $mark, $Name, $Detail) -ForegroundColor $color
}

# Запуск программы с перехватом stdout и stderr (без особенностей PowerShell 5.1 с stderr)
function Invoke-Capture([string] $Exe, [string] $Arguments) {
    $psi = New-Object Diagnostics.ProcessStartInfo $Exe, $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    try {
        $proc = [Diagnostics.Process]::Start($psi)
        $stderr = $proc.StandardError.ReadToEndAsync()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        [pscustomobject]@{ ExitCode = $proc.ExitCode; Text = $stdout + $stderr.Result }
    } catch {
        [pscustomobject]@{ ExitCode = -1; Text = $_.Exception.Message }
    }
}

function Get-StartFailure([int] $Code) {
    if ($Code -eq -1073741515) { return 'не хватает DLL: установите Microsoft Visual C++ Redistributable 2015-2022 (x64)' }
    "не запускается (код $Code)"
}

Write-Host "`nПроверка окружения: $Root" -ForegroundColor Cyan

$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
Write-Host ('  {0} {1,-15} {2}' -f '[info]', 'процессор', "$($cpu.Name.Trim()), ядер: $($cpu.NumberOfCores), потоков: $($cpu.NumberOfLogicalProcessors)")

# --- FFmpeg ---
$ffmpeg  = Join-Path $Root 'tools\ffmpeg\bin\ffmpeg.exe'
$ffprobe = Join-Path $Root 'tools\ffmpeg\bin\ffprobe.exe'
if (Test-Path -LiteralPath $ffmpeg) {
    $r = Invoke-Capture $ffmpeg '-hide_banner -version'
    $version = [regex]::Match($r.Text, 'ffmpeg version (\S+)').Groups[1].Value
    Write-Check ($r.ExitCode -eq 0 -and $version) 'ffmpeg' $(if ($version) { $version } else { Get-StartFailure $r.ExitCode })
    $filter = Invoke-Capture $ffmpeg '-hide_banner -h filter=whisper'
    $hasFilter = $filter.Text -match '(?m)^Filter whisper'
    Write-Check $hasFilter 'фильтр whisper' $(if ($hasFilter) { 'есть: ffmpeg -af whisper=...' } else { 'нет в этой сборке FFmpeg (необязательно)' }) -Optional
} else {
    Write-Check $false 'ffmpeg' 'не установлен'
}
Write-Check (Test-Path -LiteralPath $ffprobe) 'ffprobe' $(if (Test-Path -LiteralPath $ffprobe) { 'есть' } else { 'не установлен' })

# --- whisper.cpp ---
$cli = Join-Path $Root 'tools\whisper\whisper-cli.exe'
if (Test-Path -LiteralPath $cli) {
    $r = Invoke-Capture $cli '--version'
    $version  = [regex]::Match($r.Text, 'whisper\.cpp version: (\S+)').Groups[1].Value
    $backends = [regex]::Matches($r.Text, 'loaded (\S+) backend from .*\\([\w-]+)\.dll') | ForEach-Object { "$($_.Groups[1].Value) ($($_.Groups[2].Value))" }
    $detail = if ($version) { "$version, бэкенд: $($backends -join ', ')" } else { Get-StartFailure $r.ExitCode }
    Write-Check ($r.ExitCode -eq 0 -and $version) 'whisper-cli' $detail
    $versionFile = Join-Path $Root 'tools\whisper\VERSION.txt'
    if (Test-Path -LiteralPath $versionFile) {
        $info = Get-Content -LiteralPath $versionFile -Encoding UTF8 -TotalCount 2
        Write-Host ('  {0} {1,-15} {2}' -f '[info]', 'сборка', ($info -join '; '))
    }
} else {
    Write-Check $false 'whisper-cli' 'не установлен'
}

# --- Модели ---
$modelsDir = Join-Path $Root 'models'
$model = Join-Path $modelsDir 'ggml-large-v3.bin'
if (Test-Path -LiteralPath $model) {
    Write-Check $true 'модель' ('ggml-large-v3.bin ({0:N0} МБ)' -f ((Get-Item -LiteralPath $model).Length / 1MB))
} else {
    Write-Check $false 'модель' 'нет models\ggml-large-v3.bin'
}
$vad = Get-ChildItem -LiteralPath $modelsDir -Filter 'ggml-silero-*.bin' -ErrorAction SilentlyContinue |
    Sort-Object Name -Descending | Select-Object -First 1
Write-Check ([bool] $vad) 'VAD-модель' $(if ($vad) { $vad.Name } else { 'нет (необязательно, без неё VAD выключен)' }) -Optional

# --- Папки ---
foreach ($name in 'import', 'export') {
    $dir = Join-Path $Root $name
    if (Test-Path -LiteralPath $dir) {
        $count = @(Get-ChildItem -LiteralPath $dir -File -Recurse).Count
        Write-Check $true "папка $name" "$dir (файлов: $count)"
    } else {
        Write-Check $false "папка $name" 'не найдена'
    }
}

if ($script:Problems) {
    Write-Host "`nПроблем: $script:Problems. Запустите setup.cmd, чтобы доустановить недостающее." -ForegroundColor Red
    exit 1
}
Write-Host "`nВсё готово. Положите файлы в import и запустите transcribe.cmd" -ForegroundColor Green
exit 0
