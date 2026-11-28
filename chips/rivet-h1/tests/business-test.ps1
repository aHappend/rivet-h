param(
    [switch]$CompileOnly,
    [string]$ExpectedMagic,
    [string]$ExpectedWorkloadSha256,
    [string]$ExpectedScriptSha256,
    [string]$RunIdentity,
    [string]$DevicePath,
    [string]$InputPath,
    [string]$ExpectedInputSha256,
    [string]$TracePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$encoding = [Text.UTF8Encoding]::new($false, $true)
[Console]::OutputEncoding = $encoding
$campaign = [ordered]@{
    empty = 0
    abc = 3
    fips56 = 56
    binary64 = 64
    binary65 = 65
    binary1024 = 1024
    binary1 = 1
    binary55 = 55
    binary63 = 63
    binary119 = 119
    binary120 = 120
    binary128 = 128
    binary8192 = 8192
    binary32768 = 32768
    binary65536 = 65536
}
$runCount = 3
$traceLimit = 2MB

function Read-BoundFile([string]$Path, [string]$Expected) {
    if ($Expected -notmatch '\A[0-9a-f]{64}\z') {
        throw "Missing or invalid SHA-256 binding for $Path"
    }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $actual = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
        if ($actual -cne $Expected) {
            throw "SHA-256 mismatch for $Path"
        }
    } finally {
        $sha.Dispose()
    }
    return ,$bytes
}

function Read-StagedWorkload([byte[]]$Bytes) {
    $envelope = ConvertFrom-Json -InputObject ($encoding.GetString($Bytes))
    if ((($envelope.PSObject.Properties.Name | Sort-Object) -join ',') -cne 'runs,schema,workload_protocol' -or
        ($envelope.schema -isnot [int] -and $envelope.schema -isnot [long]) -or
        $envelope.schema -ne 1 -or $envelope.workload_protocol -cne 'softreg-readback/v1' -or
        $envelope.runs -isnot [array] -or $envelope.runs.Count -ne $runCount) {
        throw 'Unexpected staged workload envelope'
    }

    $ids = @($campaign.Keys)
    $first = $envelope.runs[0].vectors
    for ($i = 0; $i -lt $runCount; $i++) {
        $run = $envelope.runs[$i]
        $vectors = $run.vectors
        if (($run.PSObject.Properties.Name -join ',') -cne 'vectors' -or
            $vectors -isnot [array] -or $vectors.Count -ne $campaign.Count) {
            throw "Unexpected staged Rivet-H1 vector count in run $i"
        }
        for ($j = 0; $j -lt $ids.Count; $j++) {
            $vector = $vectors[$j]
            $id = $ids[$j]
            if ((($vector.PSObject.Properties.Name | Sort-Object) -join ',') -cne 'id,inputs' -or
                ($vector.inputs.PSObject.Properties.Name -join ',') -cne 'payload_hex' -or
                $vector.id -cne $id -or $vector.inputs.payload_hex -isnot [string] -or
                $vector.inputs.payload_hex.Length -ne (2 * $campaign[$id]) -or
                $vector.inputs.payload_hex -cnotmatch '\A[0-9a-f]*\z' -or
                $vector.inputs.payload_hex -cne $first[$j].inputs.payload_hex) {
                throw "Unexpected staged input for $id in run $i"
            }
        }
    }
    # Do not let PowerShell enumerate the staged envelope into the caller's pipeline.
    return ,$envelope
}

function New-Trace($Runs, $Observations, [string]$ObservedMagic, [int]$Comparisons, [bool]$Physical) {
    @{
        workload_protocol = 'softreg-readback/v1'
        passed = $Physical
        hardware_access = $Physical
        run_identity = $RunIdentity
        device_path = $DevicePath
        input_sha256 = $ExpectedInputSha256
        expected_magic = $ExpectedMagic
        observed_magic = $ObservedMagic
        comparisons = $Comparisons
        mismatches = 0
        observations = $Observations
        runs = $Runs
    } | ConvertTo-Json -Compress -Depth 10
}

function Get-TraceBytes([string]$Trace) {
    $bytes = $encoding.GetBytes($Trace)
    if ($bytes.Length -gt $traceLimit) {
        throw "Trace is $($bytes.Length) bytes; limit is $traceLimit"
    }
    return ,$bytes
}

$null = Read-BoundFile $PSCommandPath $ExpectedScriptSha256
$companionBytes = Read-BoundFile (Join-Path $PSScriptRoot 'Workload.cs') $ExpectedWorkloadSha256
Add-Type -TypeDefinition ($encoding.GetString($companionBytes)) -Language CSharp
if ($CompileOnly) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $probeRuns = [Collections.Generic.List[object]]::new()
    $writes = 0
    $comparisons = 0
    for ($i = 0; $i -lt $runCount; $i++) {
        $rows = [Collections.Generic.List[object]]::new()
        foreach ($id in $campaign.Keys) {
            $size = $campaign[$id]
            $rows.Add([RivetH1BoardWorkload]::MeasureCapture($id, $size))
            $writes += ($size + 3) -shr 2
            $comparisons++
        }
        $probeRuns.Add(@{vectors = $rows.ToArray()})
    }
    # Include maximum-width transfer records and reserve worst-case JSON escaping
    # for the physical invocation's Windows command line and trace identity fields.
    $identityRecords = @($probeRuns[0].vectors[0].transactions[0]) * 4
    $probe = New-Trace ($probeRuns.ToArray()) $identityRecords $ExpectedMagic $comparisons $false
    $traceBound = (Get-TraceBytes $probe).Length + 6 * 32767 + 1024
    $clock.Stop()
    # Round up attempt 28's process, cold stream row and empty-vector timings.
    $estimate = 2 * (6.324 + 0.000069 * $writes + 0.001047 * $comparisons + $clock.Elapsed.TotalSeconds)
    # Charge the entire previous gate separately, and do not spend staging or App1 recovery reserves.
    $campaignEstimate = 701 + $estimate + 420
    $collectorEstimate = $campaignEstimate + 240
    if ($comparisons -ne 45 -or $writes -ne 81153 -or $traceBound -gt $traceLimit -or
        $estimate -ge 180 -or $campaignEstimate -ge 3000 -or $collectorEstimate -ge 4800) {
        throw "Offline qualification exceeded the campaign bounds: $comparisons rows, $writes writes, $traceBound bytes, ${estimate}s with headroom"
    }
    $receipt = @{
        compile_only = $true
        passed = $true
        hardware_access = $false
        offline_capture_rows = $comparisons
        offline_capture_writes = $writes
        offline_capture_serialization_s = $clock.Elapsed.TotalSeconds
        upper_trace_bytes = $traceBound
        projected_business_s_with_2x_headroom = $estimate
        projected_campaign_s = $campaignEstimate
        projected_collector_s = $collectorEstimate
    }
    [Console]::Write(($receipt | ConvertTo-Json -Compress))
    exit 0
}

if ($ExpectedMagic -cne '0x52495645545f4831' -or
    [string]::IsNullOrWhiteSpace($RunIdentity) -or
    [string]::IsNullOrWhiteSpace($TracePath) -or
    (Test-Path -LiteralPath $TracePath)) {
    throw 'Invalid Rivet-H1 identity or trace path'
}
$inputBytes = Read-BoundFile $InputPath $ExpectedInputSha256
$envelope = Read-StagedWorkload $inputBytes
$work = [RivetH1BoardWorkload]::new($DevicePath)
$runs = [Collections.Generic.List[object]]::new()
$comparisons = 0
try {
    $magic = $work.VerifyIdentity()
    foreach ($run in $envelope.runs) {
        $rows = [Collections.Generic.List[object]]::new()
        foreach ($vector in $run.vectors) {
            $observation = $work.Execute([string]$vector.id, $vector.inputs.payload_hex)
            $rows.Add($observation)
            $comparisons++
        }
        $runs.Add(@{vectors = $rows.ToArray()})
    }
    $null = $work.VerifyIdentity()
    $trace = New-Trace ($runs.ToArray()) ($work.IdentityObservations.ToArray()) $magic $comparisons $true
} finally {
    $work.Dispose()
}
$traceBytes = Get-TraceBytes $trace
$stream = [IO.File]::Open($TracePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
try {
    $stream.Write($traceBytes, 0, $traceBytes.Length)
} finally {
    $stream.Dispose()
}
$stdout = [Console]::OpenStandardOutput()
$stdout.Write($traceBytes, 0, $traceBytes.Length)
$stdout.Flush()
