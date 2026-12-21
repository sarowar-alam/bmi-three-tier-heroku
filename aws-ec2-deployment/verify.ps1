#Requires -Version 7.0
<#
.SYNOPSIS
    Checks which of the five faults are fixed. Prints PASS/FAIL only, so it does not give the answers away.

.EXAMPLE
    .\verify.ps1              # all steps + end-to-end check
    .\verify.ps1 -Step 2      # just step 2
    .\verify.ps1 -Detailed    # include titles and the evidence behind each result (spoilers)
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 5)][int]$Step = 0,
    [switch]$Detailed,
    [string]$AwsProfile,
    [string]$Region
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/common.ps1')
. (Join-Path $PSScriptRoot 'lib/compute.ps1')
. (Join-Path $PSScriptRoot 'internal/steps.ps1')

try {
    Initialize-Lab -Bound $PSBoundParameters
    $steps = @(Get-LabSteps | Where-Object { $Step -eq 0 -or $_.Id -eq $Step })

    Write-Step 'Checking steps (browser order)'
    $checks = if (@($steps | Where-Object { $_.Id -ge 2 }).Count -gt 0) { Get-InstanceChecks } else { @{} }

    $failing = 0
    foreach ($s in $steps) {
        $result = Get-StepResult -Id $s.Id -Checks $checks
        $label = if ($Detailed) { "Step $($s.Id): $($s.Title)" } else { "Step $($s.Id)" }
        if ($result.Pass) { Write-Ok $label } else { $failing++; Write-Bad $label }
        if ($Detailed) { Write-Info "      $($result.Detail)" }
    }

    if ($Step -eq 0) {
        Write-Step "End-to-end: https://$($script:Cfg.Domain)"
        Clear-LocalDnsCache
        $failedProbes = @(Test-HealthyApp)
        if ($failedProbes.Count -gt 0) { $failing++ }
    }

    if ($failing -eq 0) {
        Write-Host "`nAll checks passed." -ForegroundColor Green
    }
    else {
        $first = $steps | Where-Object { -not (Get-StepResult -Id $_.Id -Checks $checks).Pass } | Select-Object -First 1
        Write-Host "`n$failing check(s) failing." -ForegroundColor Yellow
        if ($first) { Write-Host "Work on step $($first.Id) next (see README.md)." }
    }
    exit $failing
}
catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Clear-TempFiles
}
