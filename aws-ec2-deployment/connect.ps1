#Requires -Version 7.0
<#
.SYNOPSIS
    Opens an SSM Session Manager shell on the lab instance (no SSH, no public IP needed).

.EXAMPLE
    .\connect.ps1                          # interactive shell
    .\connect.ps1 -Command 'nginx -t'      # run one command and print its output
#>
[CmdletBinding()]
param(
    [string]$Command,
    [string]$AwsProfile,
    [string]$Region
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/common.ps1')

try {
    Initialize-Lab -Bound $PSBoundParameters
    $id = $script:State.resources.instanceId
    if (-not $id) { throw 'No deployed lab found in .lab-state.json. Run .\deploy.ps1 first.' }

    if ($Command) {
        $r = Invoke-SsmScript -InstanceId $id -Script $Command -TimeoutSec 120
        $r.Output
        if ($r.Error.Trim()) { Write-Host $r.Error -ForegroundColor Yellow }
        exit $(if ($r.Status -eq 'Success') { 0 } else { 1 })
    }

    if (-not (Get-Command session-manager-plugin -ErrorAction SilentlyContinue)) {
        throw 'session-manager-plugin is not installed: https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html'
    }
    Write-Host "Connecting to $id (type 'sudo -i' for a root shell, 'exit' to leave)..." -ForegroundColor Cyan
    & aws ssm start-session --target $id --profile $script:Cfg.AwsProfile --region $script:Cfg.Region
}
catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Clear-TempFiles
}
