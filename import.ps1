<#
.SYNOPSIS
    Wuthering Waves convene-history importer (v2).

.DESCRIPTION
    Finds the Wuthering Waves game log on this PC, extracts the most
    recent convene-history URL from it, then queries Kuro's official
    convene-record API directly from PowerShell and saves the records
    to a local JSON file (wuwa-gacha-records.json) that the record
    page can import with its "import from file" option.

    Querying from PowerShell avoids the browser CORS restriction that
    blocks the same query when the record page is opened as a local
    file. The only network calls this script makes are the record
    queries to the official API host (gmserver-api.aki-game2.net, or
    .com for the CN client). It only reads game log files, writes the
    one JSON file described above, and does not create, modify, or
    delete any game file.

.EXAMPLE
    iwr -UseBasicParsing -Headers @{"User-Agent"="Mozilla/5.0"} https://raw.githubusercontent.com/tutunyo/wuwa-gacha-tracker/main/import.ps1 | iex

    Before running it, open the convene history inside the game once,
    so the game writes a fresh query URL into its log.
#>

$ErrorActionPreference = "SilentlyContinue"

# Windows PowerShell 5.1 may default to old TLS versions that the
# official API rejects; force TLS 1.2 where available.
try {
    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.ServicePointManager]::SecurityProtocol -bor
        [System.Net.SecurityProtocolType]::Tls12
} catch { }

# Relative paths of the logs that may contain the convene URL,
# starting from the game folder (the one that contains "Client").
$script:LogRelativePaths = @(
    "Client\Saved\Logs\Client.log"
    "Client\Binaries\Win64\ThirdParty\KrPcSdk_Global\KRSDKRes\KRSDKWebView\debug.log"
)

# Matches a convene-history URL on either the global or oversea host.
$script:UrlPattern = "https://aki-gm-resources(?:-oversea)?\.aki-game\.(?:net|com)/aki/gacha/index\.html#/record\?[^\s" +
    [char]34 + [char]39 + "<>\\]+"

function Add-CandidateRoot {
    param(
        [System.Collections.Generic.List[string]] $List,
        [string] $Path
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $Path = $Path.Trim().Trim([char]34).TrimEnd([char]92)
    if (-not $Path) { return }

    # A registry InstallLocation or a common path may point at the
    # launcher folder, the game folder, or a parent of either, so
    # try the path itself plus the usual nested layouts.
    $variants = @(
        $Path
        (Join-Path $Path "Wuthering Waves Game")
        (Join-Path $Path "Wuthering Waves\Wuthering Waves Game")
    )
    foreach ($variant in $variants) {
        if (-not $List.Contains($variant)) { $List.Add($variant) }
    }
}

function Get-CandidateRoots {
    $roots = New-Object "System.Collections.Generic.List[string]"

    # 1) Registry uninstall entries (64-bit and 32-bit views).
    $uninstallKeys = @(
        "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*"
        "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    foreach ($key in $uninstallKeys) {
        Get-ItemProperty $key -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -match "Wuthering|鳴潮" } |
            ForEach-Object {
                Add-CandidateRoot $roots $_.InstallLocation
                if ($_.InstallLocation) {
                    Add-CandidateRoot $roots (Split-Path $_.InstallLocation -Parent)
                }
            }
    }

    # 2) Common install locations on every fixed drive.
    $relativeBases = @(
        "Wuthering Waves\Wuthering Waves Game"
        "Wuthering Waves"
        "Program Files\Wuthering Waves\Wuthering Waves Game"
        "Program Files (x86)\Wuthering Waves\Wuthering Waves Game"
        "Games\Wuthering Waves\Wuthering Waves Game"
        "Program Files\Steam\steamapps\common\Wuthering Waves"
        "Program Files (x86)\Steam\steamapps\common\Wuthering Waves"
        "SteamLibrary\steamapps\common\Wuthering Waves"
        "Steam\steamapps\common\Wuthering Waves"
    )
    $drives = [System.IO.DriveInfo]::GetDrives() |
        Where-Object { $_.DriveType -eq "Fixed" -and $_.IsReady }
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
    # Ampersand/semicolon are built from char codes, and the
    # trailing-punctuation set is a numeric char array, so no
    # quoted punctuation literal appears in the code. A copy or
    # upload step that mangles quotes around punctuation (smart
    # quotes) previously turned these lines into a ParserError
    # when the script was run through iex.
    $amp = [string][char]38
    $url = $url.Replace(($amp + "amp" + ([char]59)), $amp)
    return $url.TrimEnd([char[]]@(46, 44, 59, 41, 93))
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

function Get-ConveneParams {
    param([string] $Url)

    # The query parameters live after "#/record?" in the URL.
    $qIndex = $Url.IndexOf("?")
    if ($qIndex -lt 0) { return $null }
    $query = $Url.Substring($qIndex + 1)

    $map = @{}
    foreach ($pair in ($query -split ([string][char]38))) {
        if (-not $pair) { continue }
        $kv = $pair -split "=", 2
        $key = [System.Uri]::UnescapeDataString($kv[0])
        $value = ""
        if ($kv.Count -gt 1) {
            $value = [System.Uri]::UnescapeDataString($kv[1])
        }
        if ($key -and -not $map.ContainsKey($key)) { $map[$key] = $value }
    }

    $pick = {
        param([string[]] $Names)
        foreach ($name in $Names) {
            if ($map.ContainsKey($name) -and $map[$name]) { return $map[$name] }
        }
        return $null
    }

    $params = [pscustomobject]@{
        PlayerId    = & $pick @("player_id", "playerId")
        RecordId    = & $pick @("record_id", "recordId")
        ServerId    = & $pick @("svr_id", "serverId", "server_id")
        ResourcesId = & $pick @("resources_id", "resourcesId", "cardPoolId")
        Lang        = & $pick @("lang", "languageCode")
    }
    if (-not $params.Lang) { $params.Lang = "zh-Hant" }

    if (-not $params.PlayerId -or -not $params.RecordId -or
        -not $params.ServerId -or -not $params.ResourcesId) {
        return $null
    }
    return $params
}

function Get-ApiEndpoint {
    param([string] $Url)

    # CN client logs point at an aki-game.com host; everyone else
    # (global / oversea) uses the .net API host.
    if ($Url -match "aki-game\.com") {
        return "https://gmserver-api.aki-game2.com/gacha/record/query"
    }
    return "https://gmserver-api.aki-game2.net/gacha/record/query"
}

function Get-PoolRecords {
    param(
        [string] $Endpoint,
        $Params,
        [int] $CardPoolType
    )

    $body = [ordered]@{
        playerId     = [string] $Params.PlayerId
        cardPoolId   = [string] $Params.ResourcesId
        cardPoolType = $CardPoolType
        languageCode = [string] $Params.Lang
        recordId     = [string] $Params.RecordId
        serverId     = [string] $Params.ServerId
    } | ConvertTo-Json -Compress

    # -ErrorAction Stop so HTTP failures land in the caller's catch
    # block despite the script-wide SilentlyContinue preference.
    $response = Invoke-RestMethod -Uri $Endpoint -Method Post `
        -ContentType "application/json" -Body $body -TimeoutSec 30 `
        -ErrorAction Stop

    # The API wraps results as { code, message, data: [...] }.
    # A non-zero code (e.g. expired recordId) is a failure even
    # though the HTTP request itself succeeded.
    if ($null -ne $response -and $response.PSObject.Properties["code"] -and
        $null -ne $response.code -and [int] $response.code -ne 0) {
        $message = $response.message
        if (-not $message) { $message = "code $($response.code)" }
        throw $message
    }

    $items = @()
    if ($response -is [System.Array]) { $items = @($response) }
    elseif ($null -ne $response -and $null -ne $response.data) {
        $items = @($response.data)
    }

    $records = @()
    foreach ($item in $items) {
        if (-not $item -or -not $item.name) { continue }
        $count = 1
        if ($item.count) { $count = [int] $item.count }
        if ($count -lt 1) { $count = 1 }
        $records += [pscustomobject][ordered]@{
            name       = [string] $item.name
            rarity     = [int] $item.qualityLevel
            type       = [string] $item.resourceType
            pool       = $CardPoolType
            time       = [string] $item.time
            resourceId = $item.resourceId
            count      = $count
        }
    }
    return $records
}

function Get-SavePath {
    $candidates = @()
    if ($env:USERPROFILE) {
        $candidates += Join-Path $env:USERPROFILE "Downloads"
    }
    $desktop = [System.Environment]::GetFolderPath("Desktop")
    if ($desktop) { $candidates += $desktop }
    if ($env:USERPROFILE) {
        $candidates += Join-Path $env:USERPROFILE "Desktop"
    }

    foreach ($folder in $candidates) {
        if ($folder -and (Test-Path -LiteralPath $folder -PathType Container)) {
            return Join-Path $folder "wuwa-gacha-records.json"
        }
    }
    return Join-Path (Get-Location).Path "wuwa-gacha-records.json"
}

# ---------------------------------------------------------------- main

Write-Host ""
Write-Host "正在尋找《鳴潮》遊戲日誌…" -ForegroundColor Cyan

$logs = @(Get-LogFiles (Get-CandidateRoots))

if ($logs.Count -eq 0) {
    Write-Host ""
    Write-Host "找不到遊戲日誌。" -ForegroundColor Yellow
    Write-Host "請先確認："
    Write-Host "1. 《鳴潮》已經安裝在這台電腦上，而且至少啟動過一次。"
    Write-Host "2. 啟動遊戲，打開遊戲內的「喚取歷史紀錄」看一眼。"
    Write-Host "3. 然後重新執行這段指令。"
    Write-Host ""
    return
}

$url = $null
foreach ($log in $logs) {
    try { $url = Get-ConveneUrlFromLog $log.FullName }
    catch { $url = $null }
    if ($url) { break }
}

if (-not $url) {
    Write-Host ""
    Write-Host "找到日誌了，但裡面還沒有喚取網址。" -ForegroundColor Yellow
    Write-Host "1. 啟動《鳴潮》，打開遊戲內的「喚取歷史紀錄」看一眼。"
    Write-Host "2. 不要關閉遊戲，重新執行這段指令。"
    Write-Host ""
    return
}

$params = Get-ConveneParams $url
if (-not $params) {
    Write-Host ""
    Write-Host "喚取網址裡缺少必要的查詢參數，無法向官方伺服器查詢。" -ForegroundColor Yellow
    Write-Host "請重新打開遊戲內的「喚取歷史紀錄」，再重新執行這段指令。"
    Write-Host ""
    return
}

$endpoint = Get-ApiEndpoint $url
Write-Host "找到喚取網址了，正在向官方伺服器查詢紀錄（共 8 個卡池）…" -ForegroundColor Cyan

$allRecords = @()
$failedPools = @()
$lastError = $null
for ($poolType = 1; $poolType -le 8; $poolType++) {
    try {
        $poolRecords = @(Get-PoolRecords $endpoint $params $poolType)
        $allRecords += $poolRecords
        Write-Host ("  卡池 {0}：{1} 筆" -f $poolType, $poolRecords.Count)
    }
    catch {
        $failedPools += $poolType
        $lastError = $_.Exception.Message
        Write-Host ("  卡池 {0}：查詢失敗（{1}）" -f $poolType, $lastError) -ForegroundColor Yellow
    }
}

if ($allRecords.Count -eq 0) {
    Write-Host ""
    if ($failedPools.Count -eq 8) {
        Write-Host "向官方伺服器查詢失敗，8 個卡池都沒有回傳資料。" -ForegroundColor Red
        if ($lastError) { Write-Host ("最後一個錯誤：{0}" -f $lastError) }
    }
    else {
        Write-Host "查詢完成，但官方回傳的紀錄是空的（0 筆）。" -ForegroundColor Yellow
    }
    Write-Host "最常見的原因是查詢代碼已過期（約 1–2 小時失效）。"
    Write-Host "請重新打開遊戲內的「喚取歷史紀錄」看一眼，再重新執行這段指令。"
    Write-Host "（沒有覆寫任何舊檔案，你之前的紀錄檔還在。）"
    Write-Host ""
    return
}

# De-duplicate by pool|time|name|resourceId. Identical entries in a
# single query are usually real repeat pulls (e.g. the same 3-star
# weapon several times in one 10-pull), so fold them into count
# instead of dropping them; the record page expands count on import.
$seen = @{}
$deduped = @()
foreach ($record in $allRecords) {
    $key = "{0}|{1}|{2}|{3}" -f $record.pool, $record.time, $record.name, $record.resourceId
    if ($seen.ContainsKey($key)) {
        $seen[$key].count += $record.count
    }
    else {
        $seen[$key] = $record
        $deduped += $record
    }
}
$sorted = @($deduped | Sort-Object time, pool, name)
$totalPulls = ($sorted | Measure-Object -Property count -Sum).Sum

$output = [ordered]@{
    game       = "Wuthering Waves"
    exportedAt = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ssK")
    playerId   = [string] $params.PlayerId
    records    = $sorted
}
$json = $output | ConvertTo-Json -Depth 5

$savePath = Get-SavePath
try {
    # UTF-8 without BOM, so JSON parsers read it cleanly.
    [System.IO.File]::WriteAllText(
        $savePath, $json, (New-Object System.Text.UTF8Encoding($false)))
}
catch {
    Write-Host ""
    Write-Host ("紀錄查到了，但存檔失敗：{0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host ("原本要存到：{0}" -f $savePath)
    Write-Host ""
    return
}

Write-Host ""
Write-Host ("成功！共查到 {0} 筆喚取紀錄。" -f $totalPulls) -ForegroundColor Green
Write-Host ("已存到：{0}" -f $savePath)
if ($failedPools.Count -gt 0) {
    Write-Host ("注意：卡池 {0} 查詢失敗，這份檔案可能少了那些卡池的紀錄。" -f ($failedPools -join "、")) -ForegroundColor Yellow
    Write-Host "可以重新打開遊戲內的「喚取歷史紀錄」後，再執行一次這段指令補齊。"
}
Write-Host "下一步：回到紀錄頁面，用「從檔案匯入」選這個 JSON 檔案即可，資料會自動合併去重。"
Write-Host ""
