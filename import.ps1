<#
.SYNOPSIS
    Wuthering Waves convene-history URL extractor.

.DESCRIPTION
    Finds the Wuthering Waves game log on this PC, extracts the most
    recent convene-history URL from it, and copies that URL to the
    clipboard so it can be pasted into a record page.

    This script only reads game log files. It makes no network calls
    and does not create, modify, or delete any file.

.EXAMPLE
    iwr -UseBasicParsing -Headers @{"User-Agent"="Mozilla/5.0"} https://raw.githubusercontent.com/<user>/<repo>/main/import.ps1 | iex

    Before running it, open the convene history inside the game once,
    so the game writes a fresh query URL into its log.
#>

$ErrorActionPreference = 'SilentlyContinue'

# Relative paths of the logs that may contain the convene URL,
# starting from the game folder (the one that contains "Client").
$script:LogRelativePaths = @(
    'Client\Saved\Logs\Client.log'
    'Client\Binaries\Win64\ThirdParty\KrPcSdk_Global\KRSDKRes\KRSDKWebView\debug.log'
)

# Matches a convene-history URL on either the global or oversea host.
$script:UrlPattern = 'https://aki-gm-resources(?:-oversea)?\.aki-game\.(?:net|com)/aki/gacha/index\.html#/record\?[^\s"''<>\\]+'

function Add-CandidateRoot {
    param(
        [System.Collections.Generic.List[string]] $List,
        [string] $Path
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $Path = $Path.Trim().Trim('"').TrimEnd('\')
    if (-not $Path) { return }

    # A registry InstallLocation or a common path may point at the
    # launcher folder, the game folder, or a parent of either, so
    # try the path itself plus the usual nested layouts.
    $variants = @(
        $Path
        (Join-Path $Path 'Wuthering Waves Game')
        (Join-Path $Path 'Wuthering Waves\Wuthering Waves Game')
    )
    foreach ($variant in $variants) {
        if (-not $List.Contains($variant)) { $List.Add($variant) }
    }
}

function Get-CandidateRoots {
    $roots = New-Object 'System.Collections.Generic.List[string]'

    # 1) Registry uninstall entries (64-bit and 32-bit views).
    $uninstallKeys = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($key in $uninstallKeys) {
        Get-ItemProperty $key -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -match 'Wuthering|鳴潮' } |
            ForEach-Object {
                Add-CandidateRoot $roots $_.InstallLocation
                if ($_.InstallLocation) {
                    Add-CandidateRoot $roots (Split-Path $_.InstallLocation -Parent)
                }
            }
    }

    # 2) Common install locations on every fixed drive.
    $relativeBases = @(
        'Wuthering Waves\Wuthering Waves Game'
        'Wuthering Waves'
        'Program Files\Wuthering Waves\Wuthering Waves Game'
        'Program Files (x86)\Wuthering Waves\Wuthering Waves Game'
        'Games\Wuthering Waves\Wuthering Waves Game'
        'Program Files\Steam\steamapps\common\Wuthering Waves'
        'Program Files (x86)\Steam\steamapps\common\Wuthering Waves'
        'SteamLibrary\steamapps\common\Wuthering Waves'
        'Steam\steamapps\common\Wuthering Waves'
    )
    $drives = [System.IO.DriveInfo]::GetDrives() |
        Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady }
    foreach ($drive in $drives) {
        $letter = $drive.RootDirectory.FullName
        foreach ($base in $relativeBases) {
            Add-CandidateRoot $roots (Join-Path $letter $base)
        }
    }

    return $roots
}

function Get-LogFiles {
    param([System.Collections.Generic.List[string]] $Roots)

    $found = @()
    foreach ($root in $Roots) {
        foreach ($relative in $script:LogRelativePaths) {
            $path = Join-Path $root $relative
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $found += Get-Item -LiteralPath $path
            }
        }
    }
    # De-duplicate (the same file can be reached via several roots)
    # and search the most recently written log first.
    $found |
        Sort-Object FullName -Unique |
        Sort-Object LastWriteTime -Descending
}

function Read-SharedBytes {
    param([string] $Path)

    # The game may still be running and holding the log open, so
    # open it with shared read/write access instead of ReadAllBytes.
    $stream = [System.IO.File]::Open(
        $Path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite
    )
    try {
        $memory = New-Object System.IO.MemoryStream
        try {
            $stream.CopyTo($memory)
            return $memory.ToArray()
        }
        finally { $memory.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Find-ConveneUrl {
    param([string] $Text)

    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $foundMatches = [regex]::Matches($Text, $script:UrlPattern)
    if ($foundMatches.Count -eq 0) { return $null }

    # The last match is the freshest query URL.
    $url = $foundMatches[$foundMatches.Count - 1].Value
    $url = $url -replace '&amp;', '&'
    return $url.TrimEnd('.', ',', ';', ')', ']')
}

function ConvertFrom-XorBytes {
    param([byte[]] $Bytes)

    # Some log copies are stored byte-wise XOR-obfuscated. Undo it:
    # odd bytes were XORed with 0xA5, even bytes with 0xEF.
    $decoded = [byte[]]::new($Bytes.Length)
    for ($i = 0; $i -lt $Bytes.Length; $i++) {
        $b = $Bytes[$i]
        if ($b -band 1) { $decoded[$i] = $b -bxor 0xA5 }
        else            { $decoded[$i] = $b -bxor 0xEF }
    }
    return [System.Text.Encoding]::UTF8.GetString($decoded)
}

function Get-ConveneUrlFromLog {
    param([string] $Path)

    $bytes = Read-SharedBytes $Path
    if (-not $bytes -or $bytes.Length -eq 0) { return $null }

    # First try the log as plain text.
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    $url = Find-ConveneUrl $text
    if ($url) { return $url }

    # Otherwise try the XOR-obfuscated form.
    return Find-ConveneUrl (ConvertFrom-XorBytes $bytes)
}

# ---------------------------------------------------------------- main

Write-Host ''
Write-Host '正在尋找《鳴潮》遊戲日誌…' -ForegroundColor Cyan

$logs = @(Get-LogFiles (Get-CandidateRoots))

if ($logs.Count -eq 0) {
    Write-Host ''
    Write-Host '找不到遊戲日誌。' -ForegroundColor Yellow
    Write-Host '請先確認：'
    Write-Host '1. 《鳴潮》已經安裝在這台電腦上，而且至少啟動過一次。'
    Write-Host '2. 啟動遊戲，打開遊戲內的「喚取歷史紀錄」看一眼。'
    Write-Host '3. 然後重新執行這段指令。'
    Write-Host ''
    return
}

$url = $null
foreach ($log in $logs) {
    try { $url = Get-ConveneUrlFromLog $log.FullName }
    catch { $url = $null }
    if ($url) { break }
}

if ($url) {
    Set-Clipboard $url
    Write-Host ''
    Write-Host '成功！喚取網址已複製到剪貼簿。' -ForegroundColor Green
    Write-Host '回到紀錄頁面，把網址貼到第 3 步的欄位，按「查詢並匯入」。'
    Write-Host '注意：這個網址約 1–2 小時後失效，請勿分享給任何人。'
    Write-Host ''
}
else {
    Write-Host ''
    Write-Host '找到日誌了，但裡面還沒有喚取網址。' -ForegroundColor Yellow
    Write-Host '1. 啟動《鳴潮》，打開遊戲內的「喚取歷史紀錄」看一眼。'
    Write-Host '2. 不要關閉遊戲，重新執行這段指令。'
    Write-Host ''
}
