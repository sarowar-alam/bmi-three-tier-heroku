#Requires -Version 7.0
<#
.SYNOPSIS
    Finds and fixes all five faults in order, printing what was identified and what resolved it.

.EXAMPLE
    .\solve-all.ps1 -WhatIf   # only report findings, change nothing
    .\solve-all.ps1           # detect, fix and verify each step
    .\solve-all.ps1 -Step 3   # only one step
#>
[CmdletBinding()]
param(
    [switch]$WhatIf,
    [ValidateRange(0, 5)][int]$Step = 0,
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
    $summary = @()
    $found = 0

    if ($WhatIf) { Write-Host "`nWhatIf: reporting findings only, nothing will be changed." -ForegroundColor Yellow }

    foreach ($s in $steps) {
        Write-Step "Step $($s.Id) of 5: $($s.Title)"
        $checks = if ($s.Id -ge 2) { Get-InstanceChecks } else { @{} }
        $result = Get-StepResult -Id $s.Id -Checks $checks

        if ($result.Pass) {
            Write-Ok "Healthy: $($result.Detail)"
            $summary += [pscustomobject]@{ Step = $s.Id; Component = $s.Title; Status = 'Already healthy'; Detail = $result.Detail }
            continue
        }

        $found++
        Write-Info "Symptom  : $($s.Symptom)"
        Write-Bad "Detected : $($result.Detail)"
        Write-Info "Cause    : $($s.Cause)"
        Write-Info "Fix      : $($s.FixSummary)"

        if ($WhatIf) {
            $summary += [pscustomobject]@{ Step = $s.Id; Component = $s.Title; Status = 'Would fix'; Detail = $s.FixSummary }
            continue
        }

        $output = Invoke-StepFix -Id $s.Id
        if ($output) { ($output -split "`n") | ForEach-Object { Write-Info "  > $_" } }

        $stepId = $s.Id
        Wait-Until "step $stepId to verify" -TimeoutSec 90 -IntervalSec 5 -Condition {
            $c = if ($stepId -ge 2) { Get-InstanceChecks } else { @{} }
            (Get-StepResult -Id $stepId -Checks $c).Pass
        }
        $after = Get-StepResult -Id $s.Id -Checks $(if ($s.Id -ge 2) { Get-InstanceChecks } else { @{} })
        Write-Ok "Resolved: $($after.Detail)"
        $summary += [pscustomobject]@{ Step = $s.Id; Component = $s.Title; Status = 'Fixed'; Detail = $after.Detail }
    }

    Write-Step 'Summary'
    $summary | Format-Table Step, Component, Status, Detail -AutoSize -Wrap | Out-String | Write-Host

    if ($WhatIf) {
        Write-Host "$found fault(s) found. Run .\solve-all.ps1 without -WhatIf to fix them." -ForegroundColor Yellow
        exit $(if ($found -gt 0) { 1 } else { 0 })
    }

    if ($Step -eq 0) {
        Write-Step "End-to-end check: https://$($script:Cfg.Domain)"
        Wait-PublicHealth -TimeoutSec 300
        $failed = @(Test-HealthyApp)
        if ($failed.Count -gt 0) { throw "End-to-end check still failing: $($failed -join ', ')" }
        Write-Host "`nThe application is up: https://$($script:Cfg.Domain)" -ForegroundColor Green
    }
}
catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Clear-TempFiles
}
