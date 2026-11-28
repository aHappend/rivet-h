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

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-FileHash([string]$Path, [string]$Expected) {
    if ($Expected -cnotmatch '\A[0-9a-f]{64}\z' -or
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ine $Expected) {
        throw "Bound source or input hash differs: $Path"
    }
}

$workloadPath = Join-Path $PSScriptRoot 'Workload.cs'
Assert-FileHash $PSCommandPath $ExpectedScriptSha256
Assert-FileHash $workloadPath $ExpectedWorkloadSha256
Add-Type -TypeDefinition ([IO.File]::ReadAllText($workloadPath)) -Language CSharp
if ($CompileOnly) {
    [Console]::WriteLine('{"passed":true,"compile_only":true,"hardware_access":false}')
    exit 0
}

if ($ExpectedMagic -cne '0x52495645545f4832' -or
    [string]::IsNullOrWhiteSpace($RunIdentity) -or $RunIdentity.Length -gt 1024 -or
    [string]::IsNullOrWhiteSpace($DevicePath) -or $DevicePath.Length -gt 1024 -or
    [string]::IsNullOrWhiteSpace($TracePath)) {
    throw 'Invalid managed Rivet-H2 image identity'
}
if ($ExpectedInputSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
    (Get-Item -LiteralPath $InputPath).Length -gt [RivetWorkload]::MaxStagedInputBytes) {
    throw 'Invalid staged workload size or SHA-256'
}
$rawInput = [IO.File]::ReadAllBytes($InputPath)
$sha = [Security.Cryptography.SHA256]::Create()
try {
    $actual = [BitConverter]::ToString($sha.ComputeHash($rawInput)).Replace('-', '').ToLowerInvariant()
    if ($rawInput.Length -gt [RivetWorkload]::MaxStagedInputBytes -or $actual -cne $ExpectedInputSha256) {
        throw 'Staged workload size or SHA-256 differs'
    }
} finally { $sha.Dispose() }
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$plan = ConvertFrom-Json -InputObject ($utf8.GetString($rawInput))

function Assert-Fields($Object, [string[]]$Names, [string]$Label) {
    if ($Object -isnot [System.Management.Automation.PSCustomObject]) {
        throw "${Label}: expected object"
    }
    $actualNames = @($Object.PSObject.Properties.Name)
    if ($actualNames.Count -ne $Names.Count) { throw "${Label}: wrong fields" }
    foreach ($name in $Names) {
        if ($actualNames -cnotcontains $name) { throw "${Label}: missing $name" }
    }
}

function Test-Integer($Value) {
    return ($Value -is [int] -or $Value -is [long])
}

function New-Job($Inputs, [string]$Layout, [string]$Label) {
    # Layout fields are message bytes, key bytes (-1 for SHA), and the two SAVE offsets.
    $size, $keySize, $first, $second = @($Layout.Split(',') | ForEach-Object { [int]$_ })
    $fields = @('message_hex', 'key_hex', 'save_prefix_bytes')
    if ($second -ne 0) { $fields += 'second_save_prefix_bytes' }
    Assert-Fields $Inputs $fields $Label
    if ($Inputs.message_hex -isnot [string] -or $Inputs.message_hex.Length -ne (2 * $size) -or
        ($keySize -eq -1 -and $null -ne $Inputs.key_hex) -or
        ($keySize -ge 0 -and ($Inputs.key_hex -isnot [string] -or $Inputs.key_hex.Length -ne (2 * $keySize))) -or
        !(Test-Integer $Inputs.save_prefix_bytes) -or $Inputs.save_prefix_bytes -ne $first -or
        ($second -ne 0 -and (!(Test-Integer $Inputs.second_save_prefix_bytes) -or
                            $Inputs.second_save_prefix_bytes -ne $second))) {
        throw "${Label}: wrong message, key or checkpoint size"
    }
    return [RivetWorkload+Job]::new($Inputs.message_hex, ($keySize -ge 0), $Inputs.key_hex, $first, $second)
}

$layouts = [ordered]@{
    sha_abc = @('3,-1,0,0')
    sha_pad_56 = @('56,-1,28,0')
    hmac_long_key = @('65,65,0,0')
    rfc4231_1 = @('8,20,0,0')
    rfc4231_2 = @('28,4,0,0')
    rfc4231_3 = @('50,20,0,0')
    rfc4231_4 = @('50,25,0,0')
    rfc4231_5 = @('20,20,0,0')
    rfc4231_6 = @('54,131,0,0')
    rfc4231_7 = @('152,131,0,0')
    dual_key_interleaved = @('257,20,68,148', '301,131,76,152')
    sha_hmac_mode_switch = @('55,-1,0,0', '56,0,0,0', '64,-1,0,0')
    hmac_stress_16k = @('16384,64,0,0')
    hmac_stress_64k = @('65536,131,32772,0')
}
$ids = @($layouts.Keys)
Assert-Fields $plan @('schema', 'workload_protocol', 'runs') 'staged envelope'
if (!(Test-Integer $plan.schema) -or $plan.schema -ne 1 -or
    $plan.workload_protocol -cne 'softreg-readback/v1' -or
    $plan.runs -isnot [array] -or $plan.runs.Count -ne 3) {
    throw 'Invalid staged workload envelope'
}
$preparedRuns = @(
    foreach ($run in $plan.runs) {
        Assert-Fields $run @('vectors') 'staged run'
        if ($run.vectors -isnot [array] -or $run.vectors.Count -ne $ids.Count) {
            throw 'Unexpected staged vector count'
        }
        $preparedVectors = @(
            for ($i = 0; $i -lt $ids.Count; $i++) {
                $row = $run.vectors[$i]
                $id = $ids[$i]
                Assert-Fields $row @('id', 'inputs') $id
                if ($row.id -isnot [string] -or $row.id -cne $id) { throw "Expected staged vector $id" }
                $layout = $layouts[$id]
                if ($layout.Count -eq 1) {
                    $jobs = @(New-Job $row.inputs $layout[0] $id)
                } else {
                    Assert-Fields $row.inputs @('jobs') $id
                    if ($row.inputs.jobs -isnot [array] -or $row.inputs.jobs.Count -ne $layout.Count) {
                        throw "${id}: wrong job count"
                    }
                    $jobs = @(
                        for ($j = 0; $j -lt $layout.Count; $j++) {
                            New-Job $row.inputs.jobs[$j] $layout[$j] "$id job $j"
                        }
                    )
                }
                [pscustomobject]@{ id = $id; jobs = [RivetWorkload+Job[]]$jobs }
            }
        )
        [pscustomobject]@{ vectors = $preparedVectors }
    }
)

$device = [RivetWorkload]::new($DevicePath, $ExpectedMagic)
try {
    $count = 0
    $digestCount = 0
    $runs = @(
        foreach ($run in $preparedRuns) {
            $vectors = @(
                foreach ($row in $run.vectors) {
                    $observed = $device.Run($row.jobs)
                    $count += 1
                    $scopes = @($observed.DigestScopes)
                    if ($scopes.Count -ne $row.jobs.Count -or $observed.OutputHex.Length -ne (64 * $scopes.Count)) {
                        throw "Incomplete digest evidence for $($row.id)"
                    }
                    $digestCount += $scopes.Count
                    [ordered]@{
                        id = $row.id
                        cycles = $observed.Cycles
                        wall_time_ms = $observed.WallTimeMilliseconds
                        status_reads = $observed.StatusReads
                        ingress_writes = $observed.IngressWrites
                        digest_counter_scopes = $scopes
                        transactions = @($observed.Transactions)
                        output_hex = $observed.OutputHex
                    }
                }
            )
            [ordered]@{ vectors = $vectors }
        }
    )
    if ($count -ne 42 -or $digestCount -ne 51) { throw 'Incomplete managed workload' }
    $trace = [ordered]@{
        workload_protocol = 'softreg-readback/v1'
        passed = $true
        hardware_access = $true
        run_identity = $RunIdentity
        device_path = $DevicePath
        input_sha256 = $ExpectedInputSha256
        expected_magic = $ExpectedMagic
        observed_magic = $device.ObservedMagic
        observed_role_id = $device.ObservedRoleId
        observed_role_version = $device.ObservedRoleVersion
        comparisons = $count
        digest_observations = $digestCount
        mismatches = 0
        observations = @($device.Observations)
        runs = $runs
    }
    # The independent managed collector compares these raw outputs to frozen expected bytes.
    $json = ConvertTo-Json -InputObject $trace -Depth 10 -Compress
    if ($utf8.GetByteCount($json) -gt [RivetWorkload]::MaxTraceBytes) {
        throw 'Physical trace exceeds its capture bound'
    }
    $stream = [IO.File]::Open($TracePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = $utf8.GetBytes($json)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    [Console]::OutputEncoding = $utf8
    [Console]::Write($json)
} finally { $device.Dispose() }
