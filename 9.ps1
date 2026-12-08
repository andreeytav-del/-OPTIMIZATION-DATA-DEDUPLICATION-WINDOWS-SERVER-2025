[CmdletBinding()]
param(
    [double]$TotalGB = 10.0,
    [int]$FileCount = 100,
    [int]$RedundancyPct = 80,
    [int]$BlockSizeKB = 32,
    [string]$RunID = '',
    [string]$SnapshotID = '',
    [string]$CsvPath = '',
    [int]$MaxJobHours = 3,
    [switch]$AllowDirtyChunkStore,
    [switch]$SkipShutdown
)

$ErrorActionPreference = 'Stop'
$SchemaVersion = '5.1'
$Vol = 'E:'
$Folder = 'E:\TestData'
$Log = 'C:\DedupLogs'

if ([string]::IsNullOrWhiteSpace($CsvPath)) {
    $CsvPath = Join-Path $Log 'Results.csv'
}

$inv = [System.Globalization.CultureInfo]::InvariantCulture

if ([string]::IsNullOrWhiteSpace($RunID)) {
    $RunID = '{0}GB_{1}f_{2}' -f ([double]$TotalGB).ToString('0.###', $inv), $FileCount, (Get-Date -Format 'yyyyMMdd_HHmmss')
}

function Format-Num {
    param($Value, [string]$Format = '0.####')
    if ($null -eq $Value) {
        return ''
    }
    if ($Value -is [string]) {
        return $Value
    }
    try {
        return ([double]$Value).ToString($Format, $inv)
    }
    catch {
        return ''
    }
}

function Get-Prop {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) {
        return $null
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) {
        return $null
    }
    return $p.Value
}

function ConvertTo-Double {
    param($Value)
    if ($null -eq $Value) {
        return $null
    }
    try {
        return [double]$Value
    }
    catch {
        return $null
    }
}

function Get-CsvColumnNames {
    param([Parameter(Mandatory)][string]$Path)
    $first = Get-Content -LiteralPath $Path -TotalCount 1
    if ([string]::IsNullOrWhiteSpace($first)) {
        return @()
    }
    $names = @()
    foreach ($part in ($first -split ',')) {
        $t = $part.Trim()
        if ($t.Length -ge 2 -and $t.StartsWith('"') -and $t.EndsWith('"')) {
            $t = $t.Substring(1, $t.Length - 2).Replace('""', '"')
        }
        $names += $t
    }
    return $names
}

function Write-ResultRow {
    param(
        [Parameter(Mandatory)][psobject]$Row,
        [Parameter(Mandatory)][string]$Path
    )
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $csv = @($Row | ConvertTo-Csv -NoTypeInformation)
    $header = [string]$csv[0]
    $line = [string]$csv[1]
    $names = @($Row.PSObject.Properties.Name)
    $exists = Test-Path -LiteralPath $Path
    
    if ($exists -and (Get-Item -LiteralPath $Path).Length -gt 0) {
        $have = @(Get-CsvColumnNames -Path $Path)
        $same = ($have.Count -eq $names.Count)
        if ($same) {
            for ($i = 0; $i -lt $names.Count; $i++) {
                if ([string]$have[$i] -ne [string]$names[$i]) {
                    $same = $false
                    break
                }
            }
        }
        if (-not $same) {
            $base = [System.IO.Path]::GetFileNameWithoutExtension($Path)
            $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
            $legacy = Join-Path $dir ('{0}_legacy_{1}.csv' -f $base, $stamp)
            Move-Item -LiteralPath $Path -Destination $legacy -Force
            Write-Warning ('Archived: {0}' -f $legacy)
            Write-Warning ('Old: {0}' -f ($have -join ', '))
            Write-Warning ('New: {0}' -f ($names -join ', '))
            $exists = $false
        }
    }
    
    $noBom = New-Object System.Text.UTF8Encoding($false)
    $withBom = New-Object System.Text.UTF8Encoding($true)
    
    if (-not $exists -or (Get-Item -LiteralPath $Path).Length -eq 0) {
        [System.IO.File]::WriteAllText($Path, $header + "`r`n" + $line + "`r`n", $withBom)
    }
    else {
        [System.IO.File]::AppendAllText($Path, $line + "`r`n", $noBom)
    }
    
    $tail = Get-Content -LiteralPath $Path -Tail 1
    if ([string]$tail -ne $line) {
        throw ('Row not verified: {0}' -f $Path)
    }
    Write-Host ('[csv] row verified: {0}' -f $Path) -ForegroundColor Green
}

function Get-ActiveDedupJobs {
    param([string]$Volume)
    try {
        $jobs = Get-DedupJob -Volume $Volume -ErrorAction Stop
    }
    catch {
        return @()
    }
    return @($jobs | Where-Object { $_.State -in @('Running', 'Queued') })
}

function Get-OptJobList {
    param([string]$Volume)
    try {
        return @(Get-DedupJob -Volume $Volume -Type Optimization -ErrorAction Stop)
    }
    catch {
        return @()
    }
}

function Find-OptJob {
    param([string]$Volume, [string]$JobId, [datetime]$Since)
    $jobs = Get-OptJobList -Volume $Volume
    if ($jobs.Count -eq 0) {
        return $null
    }
    if (-not [string]::IsNullOrWhiteSpace($JobId)) {
        foreach ($j in $jobs) {
            if ([string](Get-Prop $j 'JobId') -eq $JobId) {
                return $j
            }
        }
    }
    $best = $null
    $bestStart = $null
    foreach ($j in $jobs) {
        $stRaw = Get-Prop $j 'StartTime'
        $st = $null
        if ($null -ne $stRaw) {
            $st = [datetime]$stRaw
        }
        if ($null -ne $st -and $st -lt $Since.AddSeconds(-30)) {
            continue
        }
        if ($null -eq $best) {
            $best = $j
            $bestStart = $st
            continue
        }
        if ($null -ne $st -and $null -ne $bestStart -and $st -gt $bestStart) {
            $best = $j
            $bestStart = $st
        }
    }
    return $best
}

function New-ExactDataSet {
    param(
        [Parameter(Mandatory)][string]$Dir,
        [Parameter(Mandatory)][long[]]$Sizes,
        [Parameter(Mandatory)][int]$BlockSize,
        [Parameter(Mandatory)][int]$RedundancyPct,
        [Parameter(Mandatory)][int]$Seed
    )
    $dupBlock = New-Object byte[] $BlockSize
    (New-Object System.Random 12345).NextBytes($dupBlock)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rand = New-Object System.Random $Seed
    $uniqueBuf = New-Object byte[] $BlockSize
    $bufBlocks = 32
    $bufSize = $bufBlocks * $BlockSize
    $buffer = New-Object byte[] $bufSize
    $uniqueBlocks = [long]0
    
    for ($f = 0; $f -lt $Sizes.Length; $f++) {
        $path = Join-Path $Dir ('file_{0}.dat' -f ($f + 1))
        $fs = [System.IO.File]::Create($path)
        try {
            $target = [long]$Sizes[$f]
            $written = [long]0
            while ($written -lt $target) {
                $fill = [int][math]::Min([long]$bufSize, [long]($target - $written))
                $pos = 0
                while ($pos -lt $fill) {
                    $blk = [int][math]::Min([long]$BlockSize, [long]($fill - $pos))
                    if ($rand.Next(100) -lt $RedundancyPct) {
                        [Array]::Copy($dupBlock, 0, $buffer, $pos, $blk)
                    }
                    else {
                        $rng.GetBytes($uniqueBuf)
                        [Array]::Copy($uniqueBuf, 0, $buffer, $pos, $blk)
                        $uniqueBlocks++
                    }
                    $pos += $blk
                }
                $fs.Write($buffer, 0, $fill)
                $written += $fill
            }
            $fs.Flush()
        }
        finally {
            $fs.Close()
        }
        if ((($f + 1) % 50) -eq 0 -or ($f + 1) -eq $Sizes.Length) {
            Write-Host ('   gen {0}/{1}' -f ($f + 1), $Sizes.Length)
        }
    }
    Write-Host ('   unique blocks: {0}' -f $uniqueBlocks)
}

function Read-FullBlock {
    param([System.IO.FileStream]$Stream, [byte[]]$Buffer, [int]$Count)
    $readTotal = 0
    while ($readTotal -lt $Count) {
        $n = $Stream.Read($Buffer, $readTotal, $Count - $readTotal)
        if ($n -le 0) {
            break
        }
        $readTotal += $n
    }
    return $readTotal
}

if ($TotalGB -le 0) { throw 'TotalGB > 0' }
if ($FileCount -lt 1) { throw 'FileCount >= 1' }
if ($BlockSizeKB -lt 4) { throw 'BlockSizeKB >= 4' }
if ($RedundancyPct -lt 0 -or $RedundancyPct -gt 100) { throw 'RedundancyPct 0..100' }
if ($MaxJobHours -lt 1) { throw 'MaxJobHours >= 1' }

New-Item -ItemType Directory -Force -Path $Log | Out-Null
$active = @(Get-ActiveDedupJobs -Volume $Vol)
if ($active.Count -gt 0) {
    throw ('Active job on {0} ({1}). Restore snapshot.' -f $Vol, (($active | ForEach-Object { [string](Get-Prop $_ 'Type') }) -join ', '))
}

$dedupVol = $null
try {
    $dedupVol = Get-DedupVolume -Volume $Vol -ErrorAction Stop
}
catch {
    $dedupVol = $null
}
if ($null -eq $dedupVol -or -not (Get-Prop $dedupVol 'Enabled')) {
    throw ('Dedup not enabled on {0}.' -f $Vol)
}

$preStatus = $null
try {
    $preStatus = Get-DedupStatus -Volume $Vol -ErrorAction Stop
}
catch {
    if (-not $AllowDirtyChunkStore) {
        throw ('Cannot read status: {0}' -f $_.Exception.Message)
    }
}

if ($null -ne $preStatus -and -not $AllowDirtyChunkStore) {
    $preSavings = ConvertTo-Double (Get-Prop $preStatus 'SavingsRate')
    if ($null -ne $preSavings) {
        if ($preSavings -gt 0 -and $preSavings -le 1) {
            $preSavings = $preSavings * 100
        }
        if ($preSavings -gt 0.5) {
            throw ('Chunk Store not clean: {0}%' -f [math]::Round($preSavings, 2))
        }
    }
}

New-Item -ItemType Directory -Force -Path $Folder | Out-Null
Get-ChildItem -LiteralPath $Folder -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

$letter = $Vol.Substring(0, 1)
$freeGB = (Get-Volume -DriveLetter $letter).SizeRemaining / 1GB
if ($freeGB -lt ($TotalGB * 1.35)) {
    throw ('Free space {0} GiB, need {1} GiB' -f [math]::Round($freeGB, 2), [math]::Round($TotalGB * 1.35, 2))
}

$TotalBytes = [long][math]::Floor($TotalGB * 1GB)
$BlockSizeBytes = [int]($BlockSizeKB * 1KB)
$baseBlocks = [long][math]::Floor($TotalBytes / $FileCount / $BlockSizeBytes)
$baseSize = [long]($baseBlocks * $BlockSizeBytes)
$remainder = [long]($TotalBytes - $baseSize * $FileCount)
$extraBlocks = [long][math]::Floor($remainder / $BlockSizeBytes)
$tailBytes = [long]($remainder - $extraBlocks * $BlockSizeBytes)

if ($baseBlocks -lt 1) {
    throw 'Files smaller than block'
}

$sizes = New-Object 'long[]' $FileCount
for ($i = 0; $i -lt $FileCount; $i++) {
    $sizes[$i] = $baseSize
    if (($i + 1) -le $extraBlocks) {
        $sizes[$i] += $BlockSizeBytes
    }
}
if ($tailBytes -gt 0) {
    $sizes[$FileCount - 1] += $tailBytes
}

$plannedSum = [long]0
for ($i = 0; $i -lt $FileCount; $i++) {
    $plannedSum += $sizes[$i]
}
if ($plannedSum -ne $TotalBytes) {
    throw ('Sizing mismatch: {0} vs {1}' -f $plannedSum, $TotalBytes)
}

Write-Host ('[1/7] Plan: {0} GiB, {1} files, baseSize {2} B, +1 block {3}, tail {4} B' -f ([double]$TotalGB).ToString('0.###', $inv), $FileCount, $baseSize, $extraBlocks, $tailBytes)
Write-Host '[2/7] Generating data...'
New-ExactDataSet -Dir $Folder -Sizes $sizes -BlockSize $BlockSizeBytes -RedundancyPct $RedundancyPct -Seed ([int]((Get-Date).Ticks % 2000000000))

$files = @(Get-ChildItem -LiteralPath $Folder -File)
$total = [long](($files | Measure-Object -Property Length -Sum).Sum)

if ($files.Count -ne $FileCount) {
    throw ('Files: {0} vs {1}' -f $files.Count, $FileCount)
}
if ($total -ne $TotalBytes) {
    throw ('Vol: {0} vs {1}' -f $total, $TotalBytes)
}
$actualGB = [math]::Round($total / 1GB, 4)
Write-Host ('[3/7] Check OK: {0} files, {1} GiB' -f $files.Count, ([double]$actualGB).ToString('0.####', $inv)) -ForegroundColor Green

$sample = @($files | Sort-Object Name | Select-Object -First ([int][math]::Min(10, $files.Count)))
$maxBlocks = 256
$sha = [System.Security.Cryptography.SHA256]::Create()
$seen = New-Object 'System.Collections.Generic.HashSet[string]'
$blocks = [long]0
$dups = [long]0
$buf = New-Object byte[] $BlockSizeBytes

foreach ($sf in $sample) {
    $st = [System.IO.File]::OpenRead($sf.FullName)
    try {
        $n = 0
        while ($n -lt $maxBlocks) {
            $read = Read-FullBlock -Stream $st -Buffer $buf -Count $BlockSizeBytes
            if ($read -ne $BlockSizeBytes) {
                break
            }
            $hash = [BitConverter]::ToString($sha.ComputeHash($buf))
            $blocks++
            if (-not $seen.Add($hash)) {
                $dups++
            }
            $n++
        }
    }
    finally {
        $st.Close()
    }
}

$observedDupPct = 0.0
if ($blocks -gt 0) {
    $observedDupPct = [math]::Round(100.0 * $dups / $blocks, 1)
}
$pProb = $RedundancyPct / 100.0
$sd = 100.0 * [math]::Sqrt([math]::Max($pProb * (1.0 - $pProb), 0) / [math]::Max([double]$blocks, 1))
$tol = [math]::Max(3.0, 4.0 * $sd)

if ([math]::Abs($observedDupPct - $RedundancyPct) -gt $tol) {
    throw ('[4/7] check failed: obs {0}% vs tgt {1}% (tol {2}%)' -f ([double]$observedDupPct).ToString('0.0', $inv), $RedundancyPct, ([double]$tol).ToString('0.00', $inv))
}
Write-Host ('[4/7] Structure: {0}% (target {1}%, tol {2}%)' -f ([double]$observedDupPct).ToString('0.0', $inv), $RedundancyPct, ([double]$tol).ToString('0.00', $inv)) -ForegroundColor Yellow

Set-DedupVolume -Volume $Vol -MinimumFileAgeDays 0 | Out-Null
Write-Host '[5/7] Starting Job...'
$startTime = Get-Date
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$startedJob = $null

for ($attempt = 1; $attempt -le 10; $attempt++) {
    try {
        $startedJob = Start-DedupJob -Volume $Vol -Type Optimization -Memory 100 -Cores 100 -Priority Normal -ErrorAction Stop
        break
    }
    catch {
        if ($attempt -eq 10) {
            throw
        }
        Write-Host ('   Retry {0}: {1}' -f $attempt, $_.Exception.Message) -ForegroundColor DarkYellow
        Start-Sleep -Seconds 20
    }
}

$jobId = ''
if ($null -ne $startedJob) {
    $jobId = [string](Get-Prop $startedJob 'JobId')
}
if ($jobId) {
    Write-Host ('   id: {0}' -f $jobId)
}
else {
    Write-Host '   id: unknown'
}

$jobState = 'Unknown'
$evidence = 'none'
$jobStart = $null
$jobEnd = $null
$jobSec = $null
$jobSeen = $false
$seenRunning = $false
$lastResult = ''
$missCount = 0
$missSince = $null
$deadline = $startTime.AddHours($MaxJobHours)

while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 10
    $job = Find-OptJob -Volume $Vol -JobId $jobId -Since $startTime
    
    if ($null -ne $job) {
        $jobSeen = $true
        $missCount = 0
        $missSince = $null
        $stateStr = [string](Get-Prop $job 'State')
        if ($stateStr -eq '') {
            $stateStr = 'Unknown'
        }
        if ($null -ne (Get-Prop $job 'StartTime')) {
            $jobStart = [datetime](Get-Prop $job 'StartTime')
        }
        if ($null -ne (Get-Prop $job 'EndTime')) {
            $jobEnd = [datetime](Get-Prop $job 'EndTime')
        }
        $pRaw = ConvertTo-Double (Get-Prop $job 'Progress')
        $p = 0
        if ($null -ne $pRaw) {
            $p = [int][math]::Round($pRaw, 0)
        }
        Write-Host ('   [{0}: {1}%]' -f $stateStr, $p)
        if ($stateStr -match 'Running') {
            $seenRunning = $true
        }
        if ($stateStr -match '^(Completed|Failed|Stopped|Aborted)$') {
            $jobState = $stateStr
            $evidence = 'Get-DedupJob'
            break
        }
        continue
    }
    
    $missCount++
    if ($null -eq $missSince) {
        $missSince = Get-Date
    }
    $ds = $null
    try {
        $ds = Get-DedupStatus -Volume $Vol -ErrorAction Stop
    }
    catch {
        $ds = $null
    }
    $lastTime = $null
    $savingsNow = $null
    
    if ($null -ne $ds) {
        $ltRaw = Get-Prop $ds 'LastOptimizationTime'
        if ($null -ne $ltRaw) {
            $lastTime = [datetime]$ltRaw
        }
        $lrRaw = Get-Prop $ds 'LastOptimizationResult'
        if ($null -ne $lrRaw) {
            $lastResult = [string]$lrRaw
        }
        $savingsNow = ConvertTo-Double (Get-Prop $ds 'SavingsRate')
    }
    
    Write-Host ('   [miss {0}; opt={1}; res={2}; sav={3}%]' -f $missCount, $(if ($null -ne $lastTime) { $lastTime.ToString('s', $inv) } else { '' }), $lastResult, $(if ($null -ne $savingsNow) { ([double]$savingsNow).ToString('0.00', $inv) } else { '' })) -ForegroundColor DarkYellow
    
    $fresh = ($null -ne $lastTime -and $lastTime -ge $startTime.AddSeconds(-30))
    
    if (($jobSeen -or -not [string]::IsNullOrWhiteSpace($jobId)) -and $fresh -and $missCount -ge 2) {
        $sav = 0.0
        if ($null -ne $savingsNow) {
            $sav = [double]$savingsNow
        }
        if ($sav -gt 0) {
            $jobState = 'Completed'
            $evidence = 'InferredFromDedupStatus'
        }
        else {
            $jobState = 'Unknown'
            $evidence = 'InferredNoSavings'
        }
        if ($null -eq $jobEnd) {
            $jobEnd = $lastTime
        }
        break
    }
    
    if (((Get-Date) - $missSince).TotalMinutes -ge 10) {
        $jobState = 'Unknown'
        $evidence = 'JobRecordLost'
        break
    }
}

if ((Get-Date) -ge $deadline -and $jobState -eq 'Unknown') {
    $jobState = 'Timeout'
    $evidence = 'DeadlineExceeded'
}

$sw.Stop()
$stopwatchSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)

if ($null -ne $jobStart -and $null -ne $jobEnd -and $jobEnd -gt $jobStart) {
    $jobSec = [math]::Round(($jobEnd - $jobStart).TotalSeconds, 2)
}
$sec = $stopwatchSec
$timeSource = 'Stopwatch'
if ($null -ne $jobSec) {
    $sec = $jobSec
    $timeSource = 'JobRecord'
}

Write-Host ('[5/7] state={0} ev={1} time={2}s (src {3})' -f $jobState, $evidence, ([double]$sec).ToString('0.00', $inv), $timeSource)

$savings = $null
$savedGB = $null
$dsFinal = $null

if ($jobState -eq 'Completed') {
    for ($s = 0; $s -lt 30; $s++) {
        Start-Sleep -Seconds 2
        try {
            $dsFinal = Get-DedupStatus -Volume $Vol -ErrorAction Stop
        }
        catch {
            $dsFinal = $null
        }
        $r = ConvertTo-Double (Get-Prop $dsFinal 'SavingsRate')
        if ($null -ne $r -and $r -gt 0) {
            break
        }
    }
    $rateRaw = Get-Prop $dsFinal 'SavingsRate'
    $spaceRaw = Get-Prop $dsFinal 'SavedSpace'
    if ($null -ne $rateRaw) {
        try {
            $savings = [math]::Round([double]$rateRaw, 2)
        }
        catch {
            $savings = $null
        }
    }
    if ($null -ne $spaceRaw) {
        try {
            $savedGB = [math]::Round([double]$spaceRaw / 1GB, 2)
        }
        catch {
            $savedGB = $null
        }
    }
}

$optFiles = ''
if ($null -ne $dsFinal) {
    $ofRaw = Get-Prop $dsFinal 'OptimizedFilesCount'
    if ($null -ne $ofRaw) {
        $optFiles = [string]$ofRaw
    }
}

$valid = 'NO'
if ($jobState -eq 'Completed' -and $null -ne $savings -and $savings -gt 0) {
    $valid = 'YES'
}
if ($valid -eq 'YES' -and $optFiles -ne '') {
    try {
        if ([int]$optFiles -ne $FileCount) {
            Write-Warning ('OptFiles={0} != Count={1}' -f $optFiles, $FileCount)
        }
    }
    catch {}
}

$jobStartStr = ''
if ($null -ne $jobStart) {
    $jobStartStr = $jobStart.ToString('s', $inv)
}
$jobEndStr = ''
if ($null -ne $jobEnd) {
    $jobEndStr = $jobEnd.ToString('s', $inv)
}

$row = [PSCustomObject]@{
    SchemaVersion       = $SchemaVersion
    RunID               = $RunID
    SnapshotID          = $SnapshotID
    JobId               = $jobId
    Timestamp           = (Get-Date).ToString('s', $inv)
    Host                = $env:COMPUTERNAME
    PSCulture           = (Get-Culture).Name
    TotalGB             = (Format-Num $TotalGB '0.###')
    ActualGB            = (Format-Num $actualGB '0.###')
    TotalBytes          = [string]$total
    FileCount           = [string]$FileCount
    BlockSizeKB         = [string]$BlockSizeKB
    RedundancyPct       = [string]$RedundancyPct
    ObservedDupPct      = (Format-Num $observedDupPct '0.0')
    TimeSec             = (Format-Num $sec '0.00')
    StopwatchSec        = (Format-Num $stopwatchSec '0.00')
    TimeSource          = $timeSource
    JobStartTime        = $jobStartStr
    JobEndTime          = $jobEndStr
    JobState            = $jobState
    Evidence            = $evidence
    OptimizedFilesCount = $optFiles
    LastOptResult       = $lastResult
    SavingsRatePct      = (Format-Num $savings '0.00')
    SavedSpaceGB        = (Format-Num $savedGB '0.00')
    Valid               = $valid
}

Write-ResultRow -Row $row -Path $CsvPath
Write-Host ''
Write-Host '--- RESULT ---'
$row | Format-List

if ($valid -ne 'YES') {
    Write-Host ('Run rejected (state={0}, ev={1})' -f $jobState, $evidence) -ForegroundColor Red
}

if (-not $SkipShutdown) {
    Write-Host 'Shutting down...'
    Stop-Computer -Force
}
else {
    Write-Host 'Shutdown skipped.'
}
