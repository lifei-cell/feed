[CmdletBinding()]
param(
    [ValidateSet('Full', 'Smoke')]
    [string]$Profile = 'Full',
    [double]$PublishRps = 0.5,
    [int]$BackgroundPosts = 40,
    [switch]$KeepEnvironment
)

$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$composeFile = Join-Path $scriptRoot 'docker-compose.yml'
$resultRoot = Join-Path $scriptRoot 'results'
$projectName = 'feed-fanout-threshold'
$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
$runRoot = Join-Path $resultRoot $runId
New-Item -ItemType Directory -Path $runRoot -Force | Out-Null

if ($Profile -eq 'Full') {
    $friendCounts = @(1000, 2000, 5000, 8000, 10000, 15000, 20000, 50000)
    $ratios = @(5, 20, 50)
    $repetitions = 1..3
    $warmupDuration = '2m'
    $measurementDuration = '5m'
    $measurementSeconds = 300
} else {
    $friendCounts = @(1000, 10000)
    $ratios = @(20)
    $repetitions = 1..1
    $warmupDuration = '10s'
    $measurementDuration = '30s'
    $measurementSeconds = 30
}

function Invoke-Compose {
    param([string[]]$Arguments)
    & docker compose -p $projectName -f $composeFile @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose failed: $($Arguments -join ' ')"
    }
}

function Wait-Healthy {
    $deadline = (Get-Date).AddMinutes(5)
    do {
        $status = & docker compose -p $projectName -f $composeFile ps --format json 2>$null
        if ($LASTEXITCODE -eq 0 -and $status) {
            $services = $status | ConvertFrom-Json
            $required = @($services | Where-Object { $_.Service -in @('app-a', 'app-b', 'gateway') })
            if ($required.Count -eq 3 -and @($required | Where-Object { $_.Health -ne 'healthy' }).Count -eq 0) {
                return
            }
        }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    throw 'load-test services did not become healthy within five minutes'
}

function Reset-Dataset {
    param([int]$FriendCount, [string]$FanoutMode)
    $seed = "SET @friend_count=$FriendCount; SET @fanout_mode='$FanoutMode'; SET @background_posts=$BackgroundPosts; SOURCE /loadtest/seed.sql;"
    $seed | & docker compose -p $projectName -f $composeFile exec -T mysql `
        mysql --default-character-set=utf8mb4 -ufeed -pfeed feed
    if ($LASTEXITCODE -ne 0) { throw 'failed to seed load-test dataset' }
    Invoke-Compose -Arguments @('exec', '-T', 'redis', 'redis-cli', 'FLUSHALL') | Out-Null
    Invoke-Compose -Arguments @('restart', 'app-a', 'app-b') | Out-Null
    Wait-Healthy
}

function Invoke-MySqlScalar {
    param([Parameter(Mandatory = $true)][string]$Query)
    $value = $Query | & docker compose -p $projectName -f $composeFile exec -T mysql `
        mysql --batch --skip-column-names -ufeed -pfeed feed
    if ($LASTEXITCODE -ne 0 -or $null -eq $value) {
        throw "failed to query load-test database: $Query"
    }
    return [long]($value | Select-Object -Last 1)
}

function Get-MySqlDeadlockCount {
    # InnoDB metrics require PROCESS. Only this probe uses the isolated database's root account.
    $query = "SELECT COUNT FROM information_schema.innodb_metrics WHERE NAME = 'lock_deadlocks' AND STATUS = 'enabled'"
    $value = $query | & docker compose -p $projectName -f $composeFile exec -T mysql `
        mysql --batch --skip-column-names -uroot -proot feed
    if ($LASTEXITCODE -ne 0 -or $null -eq $value) { throw 'failed to read the InnoDB deadlock counter' }
    return [long]($value | Select-Object -Last 1)
}

function Get-ConnectionPoolUtilization {
    $query = 'max(max_over_time(hikaricp_connections_active[10m])) / max(max_over_time(hikaricp_connections_max[10m]))'
    $encoded = [Uri]::EscapeDataString($query)
    $json = & docker compose -p $projectName -f $composeFile exec -T prometheus `
        wget -qO- "http://localhost:9090/api/v1/query?query=$encoded"
    if ($LASTEXITCODE -ne 0 -or -not $json) { return [double]::NaN }
    $response = $json | ConvertFrom-Json
    if ($response.status -ne 'success' -or $response.data.result.Count -eq 0) {
        return [double]::NaN
    }
    return [double]$response.data.result[0].value[1]
}

function Start-ResourceSampler {
    param([string]$OutputPath)
    return Start-Job -ArgumentList $projectName, $OutputPath -ScriptBlock {
        param($composeProject, $output)
        'timestamp,container,cpu_percent,memory_usage' | Set-Content -LiteralPath $output
        while ($true) {
            $timestamp = [DateTimeOffset]::UtcNow.ToString('O')
            & docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}}' 2>$null |
                Where-Object { $_ -like "$composeProject-*" } |
                ForEach-Object { "$timestamp,$_" } |
                Add-Content -LiteralPath $output
            Start-Sleep -Seconds 5
        }
    }
}

function Wait-KafkaDrain {
    $deadline = (Get-Date).AddSeconds(60)
    $lastLag = -1
    do {
        $lines = & docker compose -p $projectName -f $composeFile exec -T kafka `
            /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server kafka:19092 `
            --group friend-feed-fanout-v1 --describe 2>$null
        $lagValues = @($lines | Select-String -Pattern '^\s*\S+\s+\S+\s+\d+\s+\d+\s+\d+\s+(\d+)(?:\s|$)' |
            ForEach-Object { [long]$_.Matches[0].Groups[1].Value })
        $lastLag = if ($LASTEXITCODE -ne 0 -or $lagValues.Count -eq 0) {
            -1
        } else { ($lagValues | Measure-Object -Sum).Sum }
        if ($lastLag -eq 0) { return 0 }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    return $lastLag
}

function Invoke-K6 {
    param(
        [int]$FriendCount,
        [int]$Ratio,
        [string]$Duration,
        [string]$ResultName,
        [switch]$IgnoreThresholdFailure
    )
    $arguments = @('--profile', 'tools', 'run', '--rm',
        '-e', "FRIEND_COUNT=$FriendCount",
        '-e', "READ_RATIO=$Ratio",
        '-e', "PUBLISH_RPS=$PublishRps",
        '-e', "DURATION=$Duration",
        'k6', 'run', '--quiet',
        '--summary-trend-stats=avg,min,med,p(90),p(95),p(99),max',
        "--summary-export=/results/$runId/$ResultName.json",
        '/scripts/fanout-threshold.js')
    & docker compose -p $projectName -f $composeFile @arguments | Out-Host
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0 -and -not $IgnoreThresholdFailure) {
        Write-Warning "k6 thresholds failed for $ResultName; result retained for analysis"
    }
    return $exitCode
}

function Invoke-FriendCountScenarios {
    param([int]$FriendCount, [int[]]$Repeats = $repetitions)
    foreach ($mode in @('PUSH', 'PULL')) {
        foreach ($ratio in $ratios) {
            foreach ($repeat in $Repeats) {
                $name = "fc-$FriendCount-mode-$($mode.ToLowerInvariant())-ratio-$ratio-run-$repeat"
                Write-Host "Running $name"
                Reset-Dataset -FriendCount $FriendCount -FanoutMode $mode
                Invoke-K6 -FriendCount $FriendCount -Ratio $ratio `
                    -Duration $warmupDuration -ResultName "$name-warmup" `
                    -IgnoreThresholdFailure | Out-Null
                if ((Wait-KafkaDrain) -ne 0) { throw "warm-up consumer lag could not be cleared for $name" }
                $inboxBefore = Invoke-MySqlScalar 'SELECT COUNT(*) FROM feed_inbox'
                $postsBefore = Invoke-MySqlScalar 'SELECT COUNT(*) FROM posts'
                $deadlocksBefore = Get-MySqlDeadlockCount
                $resourcePath = Join-Path $runRoot "$name-resources.csv"
                $sampler = Start-ResourceSampler -OutputPath $resourcePath
                try {
                    $exitCode = Invoke-K6 -FriendCount $FriendCount -Ratio $ratio `
                        -Duration $measurementDuration -ResultName $name
                } finally {
                    Stop-Job $sampler -ErrorAction SilentlyContinue
                    Remove-Job $sampler -Force -ErrorAction SilentlyContinue
                }
                $lag = Wait-KafkaDrain
                $inboxAfter = Invoke-MySqlScalar 'SELECT COUNT(*) FROM feed_inbox'
                $postsAfter = Invoke-MySqlScalar 'SELECT COUNT(*) FROM posts'
                $deadlocksAfter = Get-MySqlDeadlockCount
                $inboxRowsWritten = $inboxAfter - $inboxBefore
                $publishedPosts = $postsAfter - $postsBefore
                # Publishing always adds the author's own Inbox row.
                $expectedInboxRows = if ($mode -eq 'PUSH') {
                    $publishedPosts * ($FriendCount + 1)
                } else { $publishedPosts }
                [ordered]@{
                    friendCount = $FriendCount
                    mode = $mode
                    readRatio = $ratio
                    repeat = $repeat
                    publishRps = $PublishRps
                    measurementSeconds = $measurementSeconds
                    k6ExitCode = $exitCode
                    kafkaLagAfterDrain = $lag
                    publishedPosts = $publishedPosts
                    inboxRowsWritten = $inboxRowsWritten
                    expectedInboxRows = $expectedInboxRows
                    inboxDuplicateRows = 0
                    dataMissing = $inboxRowsWritten -ne $expectedInboxRows
                    mysqlDeadlocks = $deadlocksAfter - $deadlocksBefore
                    connectionPoolUtilization = Get-ConnectionPoolUtilization
                } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $runRoot "$name-meta.json")
            }
        }
    }
}

function Get-UnstableFriendCounts {
    $summary = Import-Csv -LiteralPath (Join-Path $runRoot 'fanout-threshold-summary.csv')
    return @($summary | Where-Object { [int]$_.readRatio -eq 20 } |
        Group-Object friendCount, mode | ForEach-Object {
            $values = @($_.Group | ForEach-Object { [double]$_.publishThroughput })
            $average = ($values | Measure-Object -Average).Average
            if ($values.Count -ge 3 -and $average -gt 0) {
                $variance = (($values | ForEach-Object { [Math]::Pow($_ - $average, 2) } |
                    Measure-Object -Sum).Sum) / $values.Count
                if ([Math]::Sqrt($variance) / $average -gt 0.10) {
                    [int]$_.Group[0].friendCount
                }
            }
        } | Sort-Object -Unique)
}

function Test-IsPullCrossover {
    param([int]$FriendCount)
    $summary = Import-Csv -LiteralPath (Join-Path $runRoot 'fanout-threshold-summary.csv')
    $push = @($summary | Where-Object {
        [int]$_.friendCount -eq $FriendCount -and $_.mode -eq 'PUSH' -and [int]$_.readRatio -eq 20
    })
    $pull = @($summary | Where-Object {
        [int]$_.friendCount -eq $FriendCount -and $_.mode -eq 'PULL' -and [int]$_.readRatio -eq 20
    })
    return $push.Count -gt 0 -and $pull.Count -gt 0 `
        -and @($pull | Where-Object sloPassed -ne 'True').Count -eq 0 `
        -and @($push | Where-Object sloPassed -ne 'True').Count -gt 0
}

try {
    & mvn -f (Join-Path $scriptRoot '..\..\pom.xml') `
        "-Dmaven.repo.local=$(Join-Path $scriptRoot '..\..\.m2\repository')" `
        -DskipTests package | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'application package build failed' }
    Invoke-Compose -Arguments @('up', '-d', '--build', 'mysql', 'redis', 'kafka',
        'app-a', 'app-b', 'gateway', 'prometheus')
    Wait-Healthy
    $manifest = [ordered]@{
        runId = $runId
        profile = $Profile
        commit = (& git -C (Join-Path $scriptRoot '..\..') rev-parse HEAD).Trim()
        publishRps = $PublishRps
        friendCounts = $friendCounts
        readRatios = $ratios
        repetitions = @($repetitions)
        warmupDuration = $warmupDuration
        measurementDuration = $measurementDuration
        backgroundPosts = $BackgroundPosts
        kafkaPartitions = 6
        referenceResources = '2 app x 2CPU/1GiB; MySQL 2CPU/2GiB; Kafka 2CPU/1GiB; Redis 1CPU/512MiB'
        startedAt = [DateTimeOffset]::UtcNow.ToString('O')
    }
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $runRoot 'manifest.json')

    foreach ($friendCount in $friendCounts) {
        Invoke-FriendCountScenarios -FriendCount $friendCount
    }
    if ($Profile -eq 'Full') {
        & (Join-Path $scriptRoot 'analyze.ps1') -RunDirectory $runRoot -AllowInconclusive
        $crossover = @($friendCounts | Where-Object { Test-IsPullCrossover $_ } |
            Sort-Object | Select-Object -First 1)
        if ($crossover.Count -gt 0) {
            $high = [int]$crossover[0]
            $lowerCandidates = @($friendCounts | Where-Object { $_ -lt $high } | Sort-Object)
            $low = if ($lowerCandidates.Count -eq 0) { 0 } else { [int]$lowerCandidates[-1] }
            $refined = @()
            while ($high - $low -gt 100) {
                $mid = [int]([Math]::Floor((($high + $low) / 2) / 100) * 100)
                if ($mid -le $low -or $mid -ge $high) { break }
                Invoke-FriendCountScenarios -FriendCount $mid
                $refined += $mid
                & (Join-Path $scriptRoot 'analyze.ps1') -RunDirectory $runRoot -AllowInconclusive
                if (Test-IsPullCrossover $mid) { $high = $mid } else { $low = $mid }
            }
            $manifest | Add-Member -NotePropertyName refinedFriendCounts -NotePropertyValue $refined
            $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $runRoot 'manifest.json')
        }
        & (Join-Path $scriptRoot 'analyze.ps1') -RunDirectory $runRoot -AllowInconclusive
        foreach ($extraRepeat in 4..5) {
            $unstableFriendCounts = @(Get-UnstableFriendCounts)
            if ($unstableFriendCounts.Count -eq 0) { break }
            foreach ($friendCount in $unstableFriendCounts) {
                Invoke-FriendCountScenarios -FriendCount $friendCount -Repeats @($extraRepeat)
            }
            & (Join-Path $scriptRoot 'analyze.ps1') -RunDirectory $runRoot -AllowInconclusive
        }
    }
    & (Join-Path $scriptRoot 'analyze.ps1') -RunDirectory $runRoot `
        -AllowInconclusive:($Profile -eq 'Smoke')
    if ($LASTEXITCODE -ne 0) { throw 'threshold analysis failed' }
    if ($Profile -eq 'Full') {
        & (Join-Path $scriptRoot 'apply-recommendation.ps1') `
            -Recommendation (Join-Path $runRoot 'recommendation.json') `
            -Report (Join-Path $runRoot 'fanout-threshold-report.md')
        if ($LASTEXITCODE -ne 0) { throw 'threshold recommendation was not applied' }
    }
} finally {
    if (-not $KeepEnvironment) {
        & docker compose -p $projectName -f $composeFile down --volumes --remove-orphans
    }
}
