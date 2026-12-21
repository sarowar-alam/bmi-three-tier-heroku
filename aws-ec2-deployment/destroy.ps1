#Requires -Version 7.0
<#
.SYNOPSIS
    Deletes everything the lab created (tagged ManagedBy=aws-ec2-deployment) and nothing else.

.EXAMPLE
    .\destroy.ps1                  # remove everything, including a lab-created VPC and NAT gateway
    .\destroy.ps1 -KeepNetwork     # remove instance/ALB/DNS/etc. but keep the lab VPC + NAT for a cheap re-run
    .\destroy.ps1 -Force           # no confirmation prompt
#>
[CmdletBinding()]
param(
    [switch]$KeepNetwork,
    [switch]$Force,
    [string]$AwsProfile,
    [string]$Region
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/common.ps1')
. (Join-Path $PSScriptRoot 'lib/network.ps1')
. (Join-Path $PSScriptRoot 'lib/compute.ps1')

try {
    Write-Step 'Preflight'
    Initialize-Lab -Bound $PSBoundParameters

    Write-Step 'Resources owned by the lab'
    $inventory = Get-LabInventory
    $deleting = @($inventory.Compute) + $(if ($KeepNetwork) { @() } else { @($inventory.Network) })
    if ($deleting.Count -eq 0 -and $inventory.Network.Count -eq 0) {
        Write-Ok 'Nothing to delete.'
        Remove-LabState
        return
    }
    $deleting | ForEach-Object { Write-Info "will delete : $_" }
    if ($KeepNetwork) { @($inventory.Network) | ForEach-Object { Write-Info "will KEEP   : $_" } }
    if ($script:State.network.mode -eq 'reused') {
        Write-Info "will not touch: reused VPC $($script:State.network.vpcId) and its subnets/NAT/IGW (not created by the lab)"
    }

    if (-not $Force) {
        $answer = Read-Host "`nType DELETE to remove these resources"
        if ($answer -ne 'DELETE') { throw 'Confirmation did not match; nothing was deleted.' }
    }

    Write-Step 'Route53 record'
    Remove-DnsRecordIfOwned
    Write-Step 'Load balancer and target group'
    Remove-LoadBalancer
    Write-Step 'EC2 instance'
    Remove-Instance
    Write-Step 'IAM role and instance profile'
    Remove-InstanceProfile
    Write-Step 'Security groups'
    Remove-SecurityGroups

    Write-Step 'Network'
    if ($KeepNetwork) {
        Write-Warn 'Keeping the lab VPC. The NAT gateway and Elastic IP keep billing hourly until you run .\destroy.ps1 again.'
    }
    else { Remove-LabNetwork }

    Write-Step 'Final sweep'
    $left = Get-LabInventory
    $remaining = @($left.Compute) + $(if ($KeepNetwork) { @() } else { @($left.Network) })
    if ($remaining.Count -gt 0) {
        $remaining | ForEach-Object { Write-Bad "still exists: $_" }
        throw 'Some lab resources are still present. Re-run .\destroy.ps1 (it is idempotent).'
    }

    if ($KeepNetwork -and $left.Network.Count -gt 0) {
        $script:State.resources = @{}
        $script:State.dns = @{}
        $script:State.stage = $null
        Save-LabState
        Write-Host "`nLab compute removed; lab VPC kept. .\deploy.ps1 will reuse it." -ForegroundColor Green
    }
    else {
        Remove-LabState
        Write-Host "`nAll lab-created resources have been removed." -ForegroundColor Green
    }
}
catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Clear-TempFiles
}
