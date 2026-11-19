[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RunDirectory,
    [switch]$AllowInconclusive
)

$ErrorActionPreference = 'Stop'
$runRoot = (Resolve-Path -LiteralPath $RunDirectory).Path
$manifest = Get-Content -LiteralPath (Join-Path $runRoot 'manifest.json') | ConvertFrom-Json

function Metric-Value {
    param($Summary, [string]$Metric, [string]$Value)
    $entry = $Summary.metrics.$Metric
    if ($null -eq $entry) { return [double]::NaN }
    if ($null -ne $entry.values -and $null -ne $entry.values.$Value) {
        return [double]$entry.values.$Value
    }
    if ($Value -eq 'rate' -and $null -ne $entry.value) {
        return [double]$entry.value
    }
    if ($null -ne $entry.$Value) {
        return [double]$entry.$Value
    }
    return [double]::NaN
}

function Percentile {
    param([double[]]$Values, [double]$Quantile)
    $sorted = @($Values | Where-Object { -not [double]::IsNaN($_) } | Sort-Object)
    if ($sorted.Count -eq 0) { return [double]::NaN }
    $index = [Math]::Min($sorted.Count - 1, [Math]::Floor(($sorted.Count - 1) * $Quantile))
    return [double]$sorted[$index]
}

$rows = foreach ($metaFile in Get-ChildItem -LiteralPath $runRoot -Filter '*-meta.json') {
    $meta = Get-Content -LiteralPath $metaFile.FullName | ConvertFrom-Json
    $name = $metaFile.BaseName -replace '-meta$', ''
    $summary = Get-Content -LiteralPath (Join-Path $runRoot "$name.json") | ConvertFrom-Json
    $resources = Import-Csv -LiteralPath (Join-Path $runRoot "$name-resources.csv")
    $appCpu = @($resources | Where-Object { $_.container -match 'app-[ab]-1$' } |
        ForEach-Object { [double]($_.cpu_percent -replace '%', '') })
    $mysqlCpu = @($resources | Where-Object { $_.container -match 'mysql-1$' } |
        ForEach-Object { [double]($_.cpu_percent -replace '%', '') })
    $errorRate = Metric-Value $summary 'fanout_errors' 'rate'
    $publishP95 = Metric-Value $summary 'fanout_publish_duration_ms' 'p(95)'
    $feedP95 = Metric-Value $summary 'fanout_feed_duration_ms' 'p(95)'
    $visibilityP95 = Metric-Value $summary 'fanout_visibility_ms' 'p(95)'
    $visibilityP99 = Metric-Value $summary 'fanout_visibility_ms' 'p(99)'
    $publishCount = Metric-Value $summary 'fanout_publishes' 'count'
    $appCpuP95 = Percentile $appCpu 0.95
    $mysqlCpuP95 = Percentile $mysqlCpu 0.95
    $slo = $errorRate -lt 0.01 -and $publishP95 -lt 300 -and $feedP95 -lt 500 `
        -and $visibilityP95 -lt 2000 -and $visibilityP99 -lt 5000 `
        -and $appCpuP95 -lt 75 -and $mysqlCpuP95 -lt 75 `
        -and [long]$meta.kafkaLagAfterDrain -eq 0 `
        -and [double]$meta.connectionPoolUtilization -lt 0.8 `
        -and [long]$meta.mysqlDeadlocks -eq 0 `
        -and [long]$meta.inboxDuplicateRows -eq 0 -and -not [bool]$meta.dataMissing
    [pscustomobject]@{
        friendCount = [int]$meta.friendCount
        mode = [string]$meta.mode
        readRatio = [int]$meta.readRatio
        repeat = [int]$meta.repeat
        publishThroughput = [Math]::Round($publishCount / [double]$meta.measurementSeconds, 4)
        errorRate = [Math]::Round($errorRate, 6)
        publishP95 = [Math]::Round($publishP95, 2)
        feedP95 = [Math]::Round($feedP95, 2)
        visibilityP95 = [Math]::Round($visibilityP95, 2)
        visibilityP99 = [Math]::Round($visibilityP99, 2)
        appCpuP95 = [Math]::Round($appCpuP95, 2)
        mysqlCpuP95 = [Math]::Round($mysqlCpuP95, 2)
        kafkaLagAfterDrain = [long]$meta.kafkaLagAfterDrain
        inboxRowsWritten = [long]$meta.inboxRowsWritten
        connectionPoolUtilization = [Math]::Round([double]$meta.connectionPoolUtilization, 4)
        mysqlDeadlocks = [long]$meta.mysqlDeadlocks
        dataMissing = [bool]$meta.dataMissing
        sloPassed = $slo
    }
}

$csvPath = Join-Path $runRoot 'fanout-threshold-summary.csv'
$rows | Sort-Object friendCount, mode, readRatio, repeat | Export-Csv -LiteralPath $csvPath -NoTypeInformation

$medium = @($rows | Where-Object readRatio -eq 20 | Group-Object friendCount, mode | ForEach-Object {
    $items = @($_.Group)
    $throughputs = @($items.publishThroughput)
    $average = ($throughputs | Measure-Object -Average).Average
    $deviation = if ($throughputs.Count -lt 2 -or $average -eq 0) { 0 } else {
        [Math]::Sqrt((($throughputs | ForEach-Object { [Math]::Pow($_ - $average, 2) } |
            Measure-Object -Sum).Sum) / $throughputs.Count) / $average
    }
    [pscustomobject]@{
        friendCount = [int]$items[0].friendCount
        mode = [string]$items[0].mode
        throughput = [double]$average
        cv = [double]$deviation
        allPassed = @($items | Where-Object { -not $_.sloPassed }).Count -eq 0
    }
})

$candidates = foreach ($degree in @($medium.friendCount | Sort-Object -Unique)) {
    $push = $medium | Where-Object { $_.friendCount -eq $degree -and $_.mode -eq 'PUSH' }
    $pull = $medium | Where-Object { $_.friendCount -eq $degree -and $_.mode -eq 'PULL' }
    if ($push -and $pull) {
        $advantage = if ($push.throughput -eq 0) { 999 } else { $pull.throughput / $push.throughput }
        if ($pull.allPassed -and (($advantage -ge 1.2) -or -not $push.allPassed)) { $degree }
    }
}

$stableCandidate = $null
for ($index = 0; $index -lt $candidates.Count - 1; $index++) {
    if ($candidates[$index + 1] -gt $candidates[$index]) {
        $stableCandidate = [int]$candidates[$index]
        break
    }
}
$confidencePassed = @($medium | Where-Object cv -gt 0.10).Count -eq 0
$thresholdReady = $null -ne $stableCandidate -and $confidencePassed
$pullThreshold = if ($thresholdReady) { [Math]::Floor($stableCandidate / 100) * 100 } else { $null }
$pushThreshold = if ($thresholdReady) { [Math]::Floor(($pullThreshold * 0.8) / 100) * 100 } else { $null }

$lines = @(
    '# PUSH/PULL Threshold Benchmark',
    '',
    ('- Run: `{0}`' -f $manifest.runId),
    ('- Commit: `{0}`' -f $manifest.commit),
    ('- Profile: `{0}`' -f $manifest.profile),
    "- Resources: $($manifest.referenceResources)",
    "- Attempted publish rate: $($manifest.publishRps) RPS",
    "- Confidence gate: $(if ($confidencePassed) { 'PASS' } else { 'FAIL' })",
    "- Threshold decision: $(if ($thresholdReady) { 'PASS' } else { 'INCONCLUSIVE' })",
    "- Recommended PULL threshold: $(if ($thresholdReady) { $pullThreshold } else { 'unchanged' })",
    "- Recommended PUSH threshold: $(if ($thresholdReady) { $pushThreshold } else { 'unchanged' })",
    '',
    'The recommendation is valid only for the recorded two-instance reference topology and the 20:1 read/write model.',
    '',
    'Detailed measurements are stored in `fanout-threshold-summary.csv`.'
)
$lines | Set-Content -LiteralPath (Join-Path $runRoot 'fanout-threshold-report.md')

[ordered]@{
    thresholdReady = $thresholdReady
    pullThreshold = $pullThreshold
    pushThreshold = $pushThreshold
    confidencePassed = $confidencePassed
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $runRoot 'recommendation.json')

if (-not $thresholdReady -and -not $AllowInconclusive) { exit 2 }
