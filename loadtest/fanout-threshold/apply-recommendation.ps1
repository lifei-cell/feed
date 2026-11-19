[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Recommendation,
    [Parameter(Mandatory = $true)][string]$Report
)

$ErrorActionPreference = 'Stop'
$recommendationData = Get-Content -LiteralPath $Recommendation | ConvertFrom-Json
if (-not $recommendationData.thresholdReady) {
    throw 'benchmark confidence gate did not produce a threshold'
}
$pull = [long]$recommendationData.pullThreshold
$push = [long]$recommendationData.pushThreshold
if ($pull -lt 100 -or $push -lt 0 -or $push -gt $pull) {
    throw "invalid threshold recommendation: pull=$pull push=$push"
}

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = (Resolve-Path -LiteralPath (Join-Path $scriptRoot '..\..')).Path

function Update-Thresholds {
    param([string]$Path, [string]$Content, [array]$Replacements)
    foreach ($replacement in $Replacements) {
        if ([regex]::Matches($Content, $replacement.Pattern).Count -ne 1) {
            throw "expected exactly one $($replacement.Name) threshold in $Path"
        }
        $Content = [regex]::Replace($Content, $replacement.Pattern, $replacement.Value)
    }
    return $Content
}

$reportPath = (Get-Item -LiteralPath $Report).FullName
$applicationPath = Join-Path $repoRoot 'src\main\resources\application.yml'
$composePath = Join-Path $repoRoot 'docker-compose.yml'
$application = [IO.File]::ReadAllText($applicationPath)
$compose = [IO.File]::ReadAllText($composePath)

$nextApplication = Update-Thresholds $applicationPath $application @(
    @{ Name = 'PULL'; Pattern = 'pull-threshold: \$\{FANOUT_AUTO_PULL_THRESHOLD:\d+\}'
       Value = ('pull-threshold: ${{FANOUT_AUTO_PULL_THRESHOLD:{0}}}' -f $pull) }
    @{ Name = 'PUSH'; Pattern = 'push-threshold: \$\{FANOUT_AUTO_PUSH_THRESHOLD:\d+\}'
       Value = ('push-threshold: ${{FANOUT_AUTO_PUSH_THRESHOLD:{0}}}' -f $push) }
)
$nextCompose = Update-Thresholds $composePath $compose @(
    @{ Name = 'PULL'; Pattern = 'FANOUT_AUTO_PULL_THRESHOLD: \$\{FANOUT_AUTO_PULL_THRESHOLD:-\d+\}'
       Value = ('FANOUT_AUTO_PULL_THRESHOLD: ${{FANOUT_AUTO_PULL_THRESHOLD:-{0}}}' -f $pull) }
    @{ Name = 'PUSH'; Pattern = 'FANOUT_AUTO_PUSH_THRESHOLD: \$\{FANOUT_AUTO_PUSH_THRESHOLD:-\d+\}'
       Value = ('FANOUT_AUTO_PUSH_THRESHOLD: ${{FANOUT_AUTO_PUSH_THRESHOLD:-{0}}}' -f $push) }
)

if ($nextApplication -ne $application) {
    [IO.File]::WriteAllText($applicationPath, $nextApplication)
}
if ($nextCompose -ne $compose) {
    [IO.File]::WriteAllText($composePath, $nextCompose)
}

$docsDirectory = Join-Path $repoRoot 'docs\performance'
New-Item -ItemType Directory -Path $docsDirectory -Force | Out-Null
Copy-Item -LiteralPath $reportPath -Destination (Join-Path $docsDirectory 'fanout-threshold-baseline.md') -Force
