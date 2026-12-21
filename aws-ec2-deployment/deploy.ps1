#Requires -Version 7.0
<#
.SYNOPSIS
    Deploys the BMI app to a private EC2 instance behind an ALB (HTTPS + Route53), then activates the break-fix faults.

.DESCRIPTION
    Idempotent: re-running only creates what is missing. Everything created is tagged ManagedBy=aws-ec2-deployment
    and recorded in .lab-state.json so destroy.ps1 can remove exactly that and nothing else.

.EXAMPLE
    .\deploy.ps1                # deploy, verify the healthy app, then inject the five faults
    .\deploy.ps1 -SkipFaults    # deploy and verify only (no faults)
    .\deploy.ps1 -Rebreak       # re-inject all faults into the existing deployment
#>
[CmdletBinding()]
param(
    [string]$AwsProfile,
    [string]$Region,
    [string]$Domain,
    [string]$HostedZoneId,
    [string]$CertificateArn,
    [string]$InstanceType,
    [string]$RepoUrl,
    [string]$RepoRef,
    [string]$UbuntuVersion,
    [switch]$SkipFaults,
    [switch]$Rebreak
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/common.ps1')
. (Join-Path $PSScriptRoot 'lib/network.ps1')
. (Join-Path $PSScriptRoot 'lib/compute.ps1')
. (Join-Path $PSScriptRoot 'internal/steps.ps1')

try {
    Write-Step 'Preflight'
    Initialize-Lab -Bound $PSBoundParameters
    Assert-Certificate
    Assert-DnsNameFree
    Save-LabConfig

    if ($Rebreak) {
        Write-Step 'Re-injecting the faults into the existing deployment'
        $ctx = Get-LabContext
        Wait-SsmOnline -InstanceId $ctx.InstanceId
        Invoke-FaultInjection
        Write-Ok 'All five faults are active again'
        Write-Host "`nStart with: browse https://$($script:Cfg.Domain), then follow README.md" -ForegroundColor Green
        return
    }

    $previous = @{ Instance = $script:State.resources.instanceId; Alb = $script:State.resources.albArn }

    Write-Step 'Network (private subnets + NAT + public subnets)'
    $net = Ensure-Network

    Write-Step 'IAM role for SSM access'
    $instanceProfile = Ensure-InstanceProfile

    Write-Step 'Security groups'
    $sg = Ensure-SecurityGroups -VpcId $net.vpcId

    Write-Step 'EC2 instance (Ubuntu, private subnet, user-data bootstrap)'
    $instanceId = Ensure-Instance -SubnetId $net.privateSubnetIds[0] -SecurityGroupId $sg.Ec2 -ProfileName $instanceProfile

    Write-Step 'Target group + ALB + HTTPS listener'
    $lb = Ensure-LoadBalancer -VpcId $net.vpcId -PublicSubnetIds $net.publicSubnetIds -AlbSgId $sg.Alb -InstanceId $instanceId

    $script:State.resources = @{
        albSgId = $sg.Alb; ec2SgId = $sg.Ec2; instanceId = $instanceId
        tgArn = $lb.TgArn; albArn = $lb.AlbArn; albDns = $lb.AlbDns; albZoneId = $lb.AlbZoneId
        roleName = (Get-LabIamNames).Role; profileName = $instanceProfile
    }
    if ($previous.Instance -ne $instanceId -or $previous.Alb -ne $lb.AlbArn) { $script:State.stage = 'infra' }
    Save-LabState

    Write-Step 'Route53 alias record'
    if ($script:State.stage -eq 'faulted' -and (Get-DnsRecordA)) {
        Write-Info 'Faults are active; leaving the Route53 record as it is'
    }
    else {
        Set-DnsAlias -AlbDns $lb.AlbDns -AlbZoneId $lb.AlbZoneId
        Write-Ok "$($script:Cfg.Domain) -> alias to $($lb.AlbDns)"
    }

    if ($script:State.stage -eq 'faulted') {
        Write-Host "`nThe lab is already deployed and the faults are active." -ForegroundColor Green
        Write-Host '  Check progress : .\verify.ps1'
        Write-Host '  Reset the faults: .\deploy.ps1 -Rebreak'
        return
    }

    Write-Step 'Waiting for the application to install'
    Wait-SsmOnline -InstanceId $instanceId
    Wait-Bootstrap -InstanceId $instanceId

    Write-Step 'Waiting for the load balancer to see a healthy target'
    Wait-Until 'target group health = healthy' -TimeoutSec 600 -IntervalSec 10 -Condition {
        (Invoke-Aws @('elbv2', 'describe-target-health', '--target-group-arn', $lb.TgArn,
                '--query', 'TargetHealthDescriptions[0].TargetHealth.State') -Text -AllowFail) -eq 'healthy'
    }

    Write-Step "End-to-end check over HTTPS ($($script:Cfg.Domain))"
    Wait-PublicHealth
    $failed = Test-HealthyApp -IncludePost
    if ($failed) { throw "Healthy-state check failed: $($failed -join ', ')" }
    $script:State.stage = 'healthy'
    Save-LabState

    Write-Host "`nApplication deployment completed successfully." -ForegroundColor Green
    Write-Host "  URL      : https://$($script:Cfg.Domain)"
    Write-Host "  Instance : $instanceId (private subnet, reach it with .\connect.ps1)"

    if ($SkipFaults) {
        Write-Warn 'Faults were skipped (-SkipFaults). Run .\deploy.ps1 -Rebreak to activate them.'
        return
    }

    Write-Step 'Activating the lab faults'
    Invoke-FaultInjection
    Write-Host "`nThe application is now BROKEN ON PURPOSE: 5 faults are active." -ForegroundColor Yellow
    Write-Host "  1. Browse https://$($script:Cfg.Domain) and follow README.md, one fault at a time."
    Write-Host '  2. Check a fix  : .\verify.ps1   (add -Step N for one step)'
    Write-Host '  3. Auto-solve   : .\solve-all.ps1  (add -WhatIf to only list findings)'
    Write-Host '  4. Tear down    : .\destroy.ps1'
}
catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Re-run .\deploy.ps1 to continue (it is idempotent) or .\destroy.ps1 to remove everything created so far.' -ForegroundColor Yellow
    exit 1
}
finally {
    Clear-TempFiles
}
