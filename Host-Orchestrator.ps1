[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$VmName,
    [Parameter(Mandatory)][string]$Snapshot,
    [Parameter(Mandatory)][string]$GuestPassword,

    [string]$VBoxManage      = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe',
    [string]$VmFolder        = 'E:\WinServer2025',
    [string]$MatrixFile      = 'C:\DedupExperiment\matrix.csv',
    [string]$ResultsDir      = 'C:\DedupExperiment\results',
    [string]$LogFile         = 'C:\DedupExperiment\orchestrator.log',
    [string]$HostCsv         = 'C:\DedupExperiment\HostResults.csv',
    [string]$GuestScriptHost = 'C:\DedupExperiment\9.ps1',

    [string]$GuestUser      = 'Administrator',
    [int]   $BootTimeoutSec = 900,
    [int]   $Runs           = 5,
    [int]   $RedundancyPct  = 80,
    [int]   $BlockSizeKB    = 32,

    [switch]$RandomizeOrder,
    [switch]$SkipExisting,
    [switch]$PlanOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$inv = [System.Globalization.CultureInfo]::InvariantCulture

if ($Runs -lt 1)            { throw 'Runs must be >= 1' }
if ($BootTimeoutSec -lt 60) { throw 'BootTimeoutSec must be >= 60' }

foreach ($dir in @($ResultsDir, (Split-Path -Parent $LogFile))) {
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
}

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Invoke-VBox {
    param([Parameter(ValueFromRemainingArguments)][string[]]$VBoxArgs)

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw  = & $VBoxManage @VBoxArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prevEap }

    $clean = @(
        $raw |
        ForEach-Object { ("$_" -replace "`r", "`n") -split "`n" } |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_.Length -gt 0 } |
        Where-Object { $_ -notmatch '^(?:\d+%\s*\.*\s*)+$' }
    )
    if ($code -ne 0) {
        $detail = if ($clean.Count -gt 0) { $clean -join ' | ' } else { '(no error text)' }
        throw ('VBoxManage {0} -> exit {1}: {2}' -f ($VBoxArgs -join ' '), $code, $detail)
    }
    return $clean
}

function Get-VmState {
    $line = (Invoke-VBox showvminfo $VmName --machinereadable) |
            Where-Object { $_ -match '^VMState=' } | Select-Object -First 1
    if (-not $line) { throw 'VMState not found in showvminfo output' }
    return (($line -split '=', 2)[1]).Trim('"')
}

function Wait-VmState {
    param([string[]]$Target, [int]$TimeoutSec = 180)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        $s = Get-VmState
        if ($Target -contains $s) { return $s }
        Start-Sleep -Seconds 3
    }
    return $null
}

function Set-VmPoweredOff {
    $state = Get-VmState
    Write-Log ('VM state: {0}' -f $state)
    switch -Regex ($state) {
        '^poweroff$' { return }
        '^aborted$'  { Write-Log 'VM aborted: treated as powered off'; return }
        '^saved$'    { Write-Log 'Discarding saved state'
                       Invoke-VBox discardstate $VmName | Out-Null }
        '^paused$'   { try { Invoke-VBox controlvm $VmName resume   | Out-Null } catch { }
                       Start-Sleep -Seconds 2
                       try { Invoke-VBox controlvm $VmName poweroff | Out-Null } catch { } }
        '^(running|starting|restoring|stopping|gurumeditation)$' {
                       try { Invoke-VBox controlvm $VmName poweroff | Out-Null } catch { } }
        default      { Write-Log ('Unexpected state {0}; trying poweroff' -f $state)
                       try { Invoke-VBox controlvm $VmName poweroff | Out-Null } catch { } }
    }
    $final = Wait-VmState -Target @('poweroff', 'aborted') -TimeoutSec 180
    if (-not $final) {
        throw ('VM did not reach poweroff; current state: {0}' -f (Get-VmState))
    }
    Write-Log ('VM is off (state: {0})' -f $final)
}

function Assert-Preflight {
    $vboxFile = Join-Path $VmFolder ('{0}.vbox' -f $VmName)
    if (-not (Test-Path $vboxFile)) {
        throw ('VM config not accessible: {0} (external drive detached?)' -f $vboxFile)
    }
    $letter = $VmFolder.Substring(0, 1)
    $vol = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
    if (-not $vol) { throw ('Volume {0}: not found' -f $letter) }
    if ($vol.HealthStatus -ne 'Healthy') {
        throw ('Volume {0}: HealthStatus={1}. Run: chkdsk {0}: /f /x' -f $letter, $vol.HealthStatus)
    }
    $vms = (Invoke-VBox list vms) -join "`n"
    if ($vms -notmatch [regex]::Escape('"' + $VmName + '"')) {
        throw ('VM {0} not registered' -f $VmName)
    }
    $snaps = (Invoke-VBox snapshot $VmName list) -join "`n"
    if ($snaps -notmatch [regex]::Escape($Snapshot)) {
        throw ('Snapshot {0} not found' -f $Snapshot)
    }
    if (-not (Test-Path $GuestScriptHost)) {
        throw ('Guest script not found on host: {0}' -f $GuestScriptHost)
    }
}

function Test-GuestStat {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $VBoxManage guestcontrol $VmName stat `
            --username $GuestUser --password $GuestPassword 'C:\' *> $null
        return $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prevEap }
}

function Wait-GuestReady {
    param([int]$TimeoutSec)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        if ((Test-GuestStat) -eq 0) { return [double]$sw.Elapsed.TotalSeconds }
        $state = Get-VmState
        if ($state -notin @('running', 'starting', 'restoring')) {
            throw ('VM left running state during boot: {0}' -f $state)
        }
        Start-Sleep -Seconds 10
    }
    throw ('Guest not ready within {0} s (check Guest Additions)' -f $TimeoutSec)
}

function Copy-ToGuest {
    param([string]$LocalFile, [string]$GuestPath)
    Invoke-VBox guestcontrol $VmName copyto `
        --username $GuestUser --password $GuestPassword `
        $LocalFile $GuestPath | Out-Null
}

function Invoke-GuestRun {
    param([double]$Gb, [int]$Files, [string]$RunId, [string]$SnapId)
    $gbText = ([double]$Gb).ToString('0.###', $inv)
    $vbArgs = @(
        'guestcontrol', $VmName, 'run',
        '--exe', 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
        '--username', $GuestUser, '--password', $GuestPassword,
        '--wait-stdout', '--wait-stderr', '--',
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', 'C:\9.ps1',
        '-TotalGB',       $gbText,
        '-FileCount',     ([string]$Files),
        '-RedundancyPct', ([string]$RedundancyPct),
        '-BlockSizeKB',   ([string]$BlockSizeKB),
        '-RunID',         $RunId,
        '-SnapshotID',    $SnapId,
        '-SkipShutdown'
    )
    return ((Invoke-VBox @vbArgs) -join "`n")
}

function Receive-Result {
    param([double]$Gb, [int]$Files, [int]$Run, [string]$ExpectedRunId)
    $gbText   = ([double]$Gb).ToString('0.###', $inv)
    $hostFile = Join-Path $ResultsDir ('Results_{0}GB_{1}f_Run{2}.csv' -f $gbText, $Files, $Run)
    if (Test-Path $hostFile) { Remove-Item $hostFile -Force }

    Invoke-VBox guestcontrol $VmName copyfrom `
        --username $GuestUser --password $GuestPassword `
        'C:\DedupLogs\Results.csv' $hostFile | Out-Null

    if (-not (Test-Path $hostFile)) { throw ('Result CSV not retrieved: {0}' -f $hostFile) }
    $rows = @(Import-Csv -Path $hostFile -Encoding UTF8)
    if ($rows.Count -eq 0) { throw ('Result CSV is empty: {0}' -f $hostFile) }

    $last = $rows[-1]
    if ($last.PSObject.Properties['RunID'] -and [string]$last.RunID -ne $ExpectedRunId) {
        throw ('RunID mismatch: expected {0}, got {1}' -f $ExpectedRunId, $last.RunID)
    }
    if (-not $last.PSObject.Properties['Valid']) { throw 'Result CSV has no Valid column' }

    Write-Log ('Run result: RunID={0} TimeSec={1} TimeSource={2} JobState={3} Evidence={4} Valid={5}' -f `
               $last.RunID, $last.TimeSec, $last.TimeSource, $last.JobState, $last.Evidence, $last.Valid)
    return $last
}

$HostColumns = @(
    'RunID','SnapshotID','SchemaVersion','JobId','Timestamp',
    'TotalGB','FileCount','RedundancyPct','ObservedDupPct',
    'TimeSec','StopwatchSec','TimeSource',
    'JobStartTime','JobEndTime','JobState','Evidence',
    'LastOptResult','OptimizedFilesCount',
    'SavingsRatePct','SavedSpaceGB','Valid'
)

function Add-HostResult {
    param([psobject]$Row)
    if (-not (Test-Path $HostCsv)) {
        [System.IO.File]::WriteAllText(
            $HostCsv, (($HostColumns -join ',') + "`r`n"),
            (New-Object System.Text.UTF8Encoding($true)))
    }
    $vals = foreach ($name in $HostColumns) {
        $p = $Row.PSObject.Properties[$name]
        $s = if ($null -ne $p) { [string]$p.Value } else { '' }
        if ($s -match '[,"]') { '"' + ($s -replace '"', '""') + '"' } else { $s }
    }
    [System.IO.File]::AppendAllText(
        $HostCsv, (($vals -join ',') + "`r`n"),
        (New-Object System.Text.UTF8Encoding($false)))
}

function Read-Matrix {
    param([string]$Path)
    if (-not (Test-Path $Path)) { throw ('Matrix file not found: {0}' -f $Path) }
    $raw = @(Import-Csv -Path $Path -Encoding UTF8)
    if ($raw.Count -eq 0) { throw ('Matrix is empty: {0}' -f $Path) }
    $cells  = @()
    $lineNo = 1
    foreach ($r in $raw) {
        $lineNo++
        $gb = 0.0; $fl = 0
        $gbOk = [System.Double]::TryParse([string]$r.GB,    [System.Globalization.NumberStyles]::Float, $inv, [ref]$gb)
        $flOk = [System.Int32]::TryParse([string]$r.Files, [System.Globalization.NumberStyles]::Integer, $inv, [ref]$fl)
        if (-not $gbOk -or -not $flOk -or $gb -le 0 -or $fl -lt 1) {
            throw ('Matrix row {0} invalid: GB="{1}", Files="{2}"' -f $lineNo, $r.GB, $r.Files)
        }
        $cells += [pscustomobject]@{ GB = $gb; Files = $fl }
    }
    return $cells
}

Write-Log '=== Orchestrator v2.0 start ==='
Write-Log ('VM={0}; Snapshot={1}; Runs={2}; RedundancyPct={3}; BlockSizeKB={4}' -f `
           $VmName, $Snapshot, $Runs, $RedundancyPct, $BlockSizeKB)

$cells = @(Read-Matrix -Path $MatrixFile)
Write-Log ('Matrix: {0} cells' -f $cells.Count)

$plan = @(
    foreach ($c in $cells) {
        foreach ($r in 1..$Runs) {
            [pscustomobject]@{ GB = $c.GB; Files = $c.Files; Run = $r }
        }
    }
)
if ($RandomizeOrder) {
    $plan = @($plan | Get-Random -Count $plan.Count)
    Write-Log 'Run order randomized'
}
Write-Log ('Planned runs: {0}' -f $plan.Count)
foreach ($item in $plan) {
    Write-Log ('  plan: {0} GiB / {1} files / run {2}' -f $item.GB, $item.Files, $item.Run)
}
if ($PlanOnly) { Write-Log 'PlanOnly: nothing executed'; return }

$index = 0; $failed = 0; $invalid = 0
foreach ($item in $plan) {
    $index++
    $runId  = 'r{0:D4}_{1}GB_{2}f_run{3}' -f $index,
              ([double]$item.GB).ToString('0.###', $inv), $item.Files, $item.Run
    $gbText = ([double]$item.GB).ToString('0.###', $inv)
    $target = Join-Path $ResultsDir ('Results_{0}GB_{1}f_Run{2}.csv' -f $gbText, $item.Files, $item.Run)

    if ($SkipExisting -and (Test-Path $target)) {
        Write-Log ('[{0}/{1}] skip: {2} exists' -f $index, $plan.Count, (Split-Path $target -Leaf))
        continue
    }
    Write-Log ('[{0}/{1}] START {2}' -f $index, $plan.Count, $runId)

    try {
        Assert-Preflight
        Set-VmPoweredOff

        Invoke-VBox snapshot $VmName restore $Snapshot | Out-Null
        Write-Log ('Snapshot {0} restored' -f $Snapshot)

        Invoke-VBox startvm $VmName --type headless | Out-Null
        $bootSec = Wait-GuestReady -TimeoutSec $BootTimeoutSec
        Write-Log ('Guest ready in {0:F1} s' -f $bootSec)

        Copy-ToGuest -LocalFile $GuestScriptHost -GuestPath 'C:\9.ps1'

        $snapId   = '{0}:{1}' -f $Snapshot, (Get-Date -Format 'yyyyMMdd_HHmmss')
        $guestOut = Invoke-GuestRun -Gb $item.GB -Files $item.Files -RunId $runId -SnapId $snapId
        $tail = (@($guestOut -split "`r?`n") | Select-Object -Last 5) -join ' | '
        if ($tail) { Write-Log ('Guest output (tail): {0}' -f $tail) }

        $row = Receive-Result -Gb $item.GB -Files $item.Files -Run $item.Run -ExpectedRunId $runId
        Add-HostResult -Row $row

        if ([string]$row.Valid -ne 'YES') {
            $invalid++
            Write-Log ('[{0}/{1}] INVALID (Valid={2}) - excluded from statistics' -f `
                       $index, $plan.Count, $row.Valid)
        }
        if ([string]$row.Evidence -eq 'InferredFromDedupStatus') {
            Write-Log ('[{0}/{1}] WARNING: completion inferred from Get-DedupStatus, not job record' -f `
                       $index, $plan.Count)
        }
    }
    catch {
        $failed++
        Write-Log ('[{0}/{1}] FAILED: {2}' -f $index, $plan.Count, $_.Exception.Message)
        continue
    }
    finally {
        try { Set-VmPoweredOff } catch {
            Write-Log ('Poweroff failed: {0}' -f $_.Exception.Message)
        }
    }

    Write-Log ('[{0}/{1}] DONE' -f $index, $plan.Count)
}

Write-Log ('=== Orchestrator finish: {0} planned, {1} failed, {2} invalid ===' -f `
           $plan.Count, $failed, $invalid)
Write-Log ('Primary measurements: {0}' -f $HostCsv)
if ($failed -gt 0) { exit 1 }
