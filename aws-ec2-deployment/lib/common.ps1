#Requires -Version 7.0
# Shared helpers for the break-fix lab. Dot-source from the entry scripts.

Set-StrictMode -Version 1

$script:LabRoot   = Split-Path -Parent $PSScriptRoot
$script:StatePath = Join-Path $script:LabRoot '.lab-state.json'
$script:TempFiles = [System.Collections.Generic.List[string]]::new()
$script:LastAwsOk = $true
$script:LastAwsError = ''

$script:Cfg = [ordered]@{
    AwsProfile     = 'sarowar-own'
    Region         = 'ap-south-1'
    Domain         = 'bmi.sarowar.xyz'
    HostedZoneId   = 'Z0323767S1I25TB7Y1AT'
    CertificateArn = 'arn:aws:acm:ap-south-1:522632170425:certificate/f81f7bd1-4717-4558-97f4-231d4f005a39'
    InstanceType   = 't3.small'
    VpcCidr        = '10.77.0.0/16'
    RepoUrl        = 'https://github.com/sarowar-alam/bmi-three-tier-heroku.git'
    RepoRef        = 'main'
    UbuntuVersion  = 'latest'
    LabName        = 'bmi-breakfix'
    TagKey         = 'ManagedBy'
    TagValue       = 'aws-ec2-deployment'
    FaultDnsIp     = '192.0.2.1'
}

# ------------------------------------------------------------------ output

function Write-Step { param([string]$Message) Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Info { param([string]$Message) Write-Host "    $Message" }
function Write-Ok   { param([string]$Message) Write-Host "    [OK] $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host "    [WARN] $Message" -ForegroundColor Yellow }
function Write-Bad  { param([string]$Message) Write-Host "    [FAIL] $Message" -ForegroundColor Red }

# ------------------------------------------------------------------ state

function Import-LabState {
    $script:State = if (Test-Path $script:StatePath) {
        Get-Content -Raw -Path $script:StatePath | ConvertFrom-Json -AsHashtable
    } else { @{} }
    if (-not $script:State) { $script:State = @{} }
    foreach ($key in 'config', 'network', 'resources', 'dns') {
        if (-not $script:State.ContainsKey($key) -or $null -eq $script:State[$key]) { $script:State[$key] = @{} }
    }
}

function Save-LabState {
    $script:State | ConvertTo-Json -Depth 10 | Set-Content -Path $script:StatePath -Encoding utf8
}

function Remove-LabState {
    if (Test-Path $script:StatePath) { Remove-Item $script:StatePath -Force }
    $script:State = @{ config = @{}; network = @{}; resources = @{}; dns = @{} }
}

# Config precedence: built-in defaults < saved state < explicit script parameters.
function Initialize-Lab {
    param([hashtable]$Bound = @{})
    if (-not (Get-Command aws -ErrorAction SilentlyContinue)) { throw "AWS CLI ('aws') was not found on PATH." }
    Import-LabState
    foreach ($key in @($script:State.config.Keys)) {
        if ($script:Cfg.Contains($key)) { $script:Cfg[$key] = $script:State.config[$key] }
    }
    foreach ($key in $Bound.Keys) {
        if ($script:Cfg.Contains($key) -and $null -ne $Bound[$key] -and "$($Bound[$key])" -ne '') {
            $script:Cfg[$key] = $Bound[$key]
        }
    }
    $identity = Invoke-Aws @('sts', 'get-caller-identity') -AllowFail
    if (-not $script:LastAwsOk) {
        throw "AWS profile '$($script:Cfg.AwsProfile)' is not usable: $script:LastAwsError"
    }
    $script:Account = $identity.Account
    Write-Ok "AWS profile '$($script:Cfg.AwsProfile)', account $($script:Account), region $($script:Cfg.Region)"
}

function Save-LabConfig {
    foreach ($key in $script:Cfg.Keys) { $script:State.config[$key] = $script:Cfg[$key] }
    Save-LabState
}

# ------------------------------------------------------------------ AWS CLI wrapper

# Named Invoke-Aws (not Aws): PowerShell command lookup is case-insensitive and would recurse.
function Invoke-Aws {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$Text,
        [switch]$AllowFail
    )
    $full = @($Arguments) + @(
        '--profile', $script:Cfg.AwsProfile, '--region', $script:Cfg.Region,
        '--no-cli-pager', '--output', $(if ($Text) { 'text' } else { 'json' }))

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        $raw = & aws @full 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $previous }

    $stdout = (@($raw) | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $stderr = (@($raw) | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n"

    if ($code -ne 0) {
        $script:LastAwsOk = $false
        $script:LastAwsError = $stderr.Trim()
        if ($AllowFail) { return $null }
        $what = ($Arguments | Select-Object -First 2) -join ' '
        throw "aws $what failed (exit $code): $($script:LastAwsError)"
    }

    $script:LastAwsOk = $true
    $script:LastAwsError = ''
    $stdout = $stdout.Trim()
    if ($Text) { return $(if ($stdout -eq 'None') { '' } else { $stdout }) }
    if (-not $stdout) { return $null }
    $stdout | ConvertFrom-Json
}

function New-JsonFileArg {
    param([Parameter(Mandatory)]$Object)
    $path = Join-Path ([IO.Path]::GetTempPath()) ("lab-$([guid]::NewGuid().ToString('N')).json")
    [IO.File]::WriteAllText($path, ($Object | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    $script:TempFiles.Add($path)
    "file://$path"
}

function Clear-TempFiles {
    foreach ($file in $script:TempFiles) { Remove-Item $file -Force -ErrorAction SilentlyContinue }
    $script:TempFiles.Clear()
}

function Wait-Until {
    param(
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][scriptblock]$Condition,
        [int]$TimeoutSec = 300,
        [int]$IntervalSec = 10
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    Write-Host "    waiting for $Description " -NoNewline
    while ($true) {
        if (& $Condition) { Write-Host ' done'; return }
        if ((Get-Date) -gt $deadline) { Write-Host ''; throw "Timed out after ${TimeoutSec}s waiting for $Description." }
        Write-Host '.' -NoNewline
        Start-Sleep -Seconds $IntervalSec
    }
}

# ------------------------------------------------------------------ tagging

function Get-LabTagSpec {
    param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name)
    $c = $script:Cfg
    "ResourceType=$Type,Tags=[{Key=Name,Value=$($c.LabName)-$Name},{Key=$($c.TagKey),Value=$($c.TagValue)},{Key=LabName,Value=$($c.LabName)}]"
}

function Get-LabTagPairs {
    param([Parameter(Mandatory)][string]$Name)
    $c = $script:Cfg
    @("Key=Name,Value=$($c.LabName)-$Name", "Key=$($c.TagKey),Value=$($c.TagValue)", "Key=LabName,Value=$($c.LabName)")
}

# Looks up an EC2-family resource by its lab Name tag AND the ownership tag.
function Find-LabResource {
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Query,
        [string[]]$ExtraFilters = @(),
        [string]$Service = 'ec2',
        [string]$FilterParam = '--filters'
    )
    $c = $script:Cfg
    $cliArgs = @($Service, $Command, $FilterParam,
        "Name=tag:Name,Values=$($c.LabName)-$Name",
        "Name=tag:$($c.TagKey),Values=$($c.TagValue)") + $ExtraFilters + @('--query', $Query)
    $result = Invoke-Aws $cliArgs -Text -AllowFail
    if ($null -eq $result) { return '' }
    $result
}

# ------------------------------------------------------------------ SSM

function Invoke-SsmScript {
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [Parameter(Mandatory)][string]$Script,
        [hashtable]$Env = @{},
        [int]$TimeoutSec = 300
    )
    $exports = ($Env.GetEnumerator() | ForEach-Object {
            "export $($_.Key)='" + ([string]$_.Value).Replace("'", "'\''") + "'"
        }) -join "`n"
    $body = (($exports + "`n" + $Script) -replace "`r`n", "`n")
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($body))
    $params = New-JsonFileArg @{
        commands         = @('f=$(mktemp); echo ' + $b64 + ' | base64 -d > "$f"; bash "$f"; rc=$?; rm -f "$f"; exit $rc')
        executionTimeout = @("$TimeoutSec")
    }

    $cmdId = Invoke-Aws @('ssm', 'send-command', '--instance-ids', $InstanceId,
        '--document-name', 'AWS-RunShellScript', '--parameters', $params,
        '--query', 'Command.CommandId') -Text
    if (-not $cmdId) { throw 'ssm send-command returned no command id.' }

    $deadline = (Get-Date).AddSeconds($TimeoutSec + 30)
    while ($true) {
        Start-Sleep -Seconds 2
        $inv = Invoke-Aws @('ssm', 'get-command-invocation', '--command-id', $cmdId, '--instance-id', $InstanceId) -AllowFail
        if ($inv -and $inv.Status -in 'Success', 'Failed', 'Cancelled', 'TimedOut') {
            return [pscustomobject]@{
                Status    = $inv.Status
                ExitCode  = $inv.ResponseCode
                Output    = [string]$inv.StandardOutputContent
                Error     = [string]$inv.StandardErrorContent
                CommandId = $cmdId
            }
        }
        if ((Get-Date) -gt $deadline) { throw "SSM command $cmdId did not finish in time." }
    }
}

# ------------------------------------------------------------------ endpoint probes

function Test-Endpoint {
    param([string]$Path = '/', [string]$Method = 'GET', [string]$Body)
    $uri = "https://$($script:Cfg.Domain)$Path"
    try {
        $req = @{ Uri = $uri; Method = $Method; TimeoutSec = 15; SkipHttpErrorCheck = $true; MaximumRedirection = 0 }
        if ($Body) { $req.Body = $Body; $req.ContentType = 'application/json' }
        $resp = Invoke-WebRequest @req
        [pscustomobject]@{
            Ok = ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300)
            StatusCode = [int]$resp.StatusCode; Content = [string]$resp.Content; Error = ''
        }
    }
    catch {
        [pscustomobject]@{ Ok = $false; StatusCode = 0; Content = ''; Error = $_.Exception.Message }
    }
}

function Clear-LocalDnsCache {
    try { Clear-DnsClientCache -ErrorAction Stop } catch { $null = $_ }
}

# ------------------------------------------------------------------ context

function Get-LabContext {
    $r = $script:State.resources
    $n = $script:State.network
    if (-not $r.instanceId -or -not $n.vpcId) {
        throw 'No deployed lab found in .lab-state.json. Run .\deploy.ps1 first.'
    }
    [pscustomobject]@{
        Domain            = $script:Cfg.Domain
        InstanceId        = $r.instanceId
        AlbDns            = $r.albDns
        AlbArn            = $r.albArn
        TgArn             = $r.tgArn
        VpcCidr           = $n.vpcCidr
        PublicSubnetCidrs = @($n.publicSubnetCidrs)
    }
}

function Wait-PublicHealth {
    param([int]$TimeoutSec = 900)
    Wait-Until "https://$($script:Cfg.Domain)/health to answer 200 (DNS + ALB warm-up)" -TimeoutSec $TimeoutSec -IntervalSec 10 -Condition {
        Clear-LocalDnsCache
        (Test-Endpoint '/health').Ok
    }
}

# Returns the failing probes (empty when the whole app works end to end).
function Test-HealthyApp {
    param([switch]$IncludePost, [switch]$Quiet)
    $probes = @(
        @{ Name = 'GET /health'; R = (Test-Endpoint '/health') }
        @{ Name = 'GET /'; R = (Test-Endpoint '/') }
        @{ Name = 'GET /api/measurements'; R = (Test-Endpoint '/api/measurements') }
    )
    if ($IncludePost) {
        $body = '{"weightKg":70,"heightCm":175,"age":30,"sex":"male","activity":"moderate"}'
        $probes += @{ Name = 'POST /api/measurements'; R = (Test-Endpoint '/api/measurements' -Method POST -Body $body) }
    }
    $failed = @()
    foreach ($p in $probes) {
        $ok = $p.R.Ok
        if ($p.Name -eq 'GET /' -and $ok -and $p.R.Content -notmatch 'id="root"') { $ok = $false }
        if ($ok) { if (-not $Quiet) { Write-Ok "$($p.Name) -> $($p.R.StatusCode)" } }
        else {
            $failed += $p.Name
            if (-not $Quiet) { Write-Bad "$($p.Name) -> $($p.R.StatusCode) $($p.R.Error)".Trim() }
        }
    }
    $failed
}

# Everything the lab currently owns in AWS, split into compute (always removed) and network (removed unless -KeepNetwork).
function Get-LabInventory {
    $c = $script:Cfg
    $compute = [System.Collections.Generic.List[string]]::new()
    $network = [System.Collections.Generic.List[string]]::new()

    foreach ($id in @((Find-LabResource describe-instances instance 'Reservations[].Instances[].InstanceId' `
                    @('Name=instance-state-name,Values=pending,running,stopping,stopped')) -split '\s+' | Where-Object { $_ })) {
        $compute.Add("EC2 instance $id")
    }
    $lb = Invoke-Aws @('elbv2', 'describe-load-balancers', '--names', "$($c.LabName)-alb") -AllowFail
    if ($lb -and (Test-ElbOwned $lb.LoadBalancers[0].LoadBalancerArn)) { $compute.Add("Load balancer $($c.LabName)-alb") }
    $tg = Invoke-Aws @('elbv2', 'describe-target-groups', '--names', "$($c.LabName)-tg") -AllowFail
    if ($tg -and (Test-ElbOwned $tg.TargetGroups[0].TargetGroupArn)) { $compute.Add("Target group $($c.LabName)-tg") }
    foreach ($name in 'ec2-sg', 'alb-sg') {
        foreach ($id in @((Find-LabResource describe-security-groups $name 'SecurityGroups[].GroupId') -split '\s+' | Where-Object { $_ })) {
            $compute.Add("Security group $name $id")
        }
    }
    $n = Get-LabIamNames
    if ((Invoke-Aws @('iam', 'get-role', '--role-name', $n.Role) -AllowFail) -and (Test-IamRoleOwned $n.Role)) { $compute.Add("IAM role $($n.Role)") }
    if (Invoke-Aws @('iam', 'get-instance-profile', '--instance-profile-name', $n.Profile) -AllowFail) { $compute.Add("Instance profile $($n.Profile)") }
    if (Test-DnsRecordOurs (Get-DnsRecordA)) { $compute.Add("Route53 record $($c.Domain)") }

    $vpcId = Find-LabResource describe-vpcs vpc 'Vpcs[0].VpcId'
    if ($vpcId) {
        $network.Add("VPC $vpcId ($($c.VpcCidr))")
        foreach ($id in @(Invoke-Aws @('ec2', 'describe-nat-gateways', '--filter', "Name=vpc-id,Values=$vpcId",
                    "Name=tag:$($c.TagKey),Values=$($c.TagValue)", 'Name=state,Values=pending,available,failed,deleting',
                    '--query', 'NatGateways[].NatGatewayId'))) { $network.Add("NAT gateway $id") }
        foreach ($id in @(Invoke-Aws @('ec2', 'describe-addresses', '--filters', "Name=tag:$($c.TagKey),Values=$($c.TagValue)",
                    '--query', 'Addresses[].AllocationId'))) { $network.Add("Elastic IP $id") }
        foreach ($id in @(Invoke-Aws @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$vpcId",
                    "Name=tag:$($c.TagKey),Values=$($c.TagValue)", '--query', 'Subnets[].SubnetId'))) { $network.Add("Subnet $id") }
        foreach ($id in @(Invoke-Aws @('ec2', 'describe-route-tables', '--filters', "Name=vpc-id,Values=$vpcId",
                    "Name=tag:$($c.TagKey),Values=$($c.TagValue)", '--query', 'RouteTables[].RouteTableId'))) { $network.Add("Route table $id") }
        foreach ($id in @(Invoke-Aws @('ec2', 'describe-internet-gateways', '--filters', "Name=tag:$($c.TagKey),Values=$($c.TagValue)",
                    '--query', 'InternetGateways[].InternetGatewayId'))) { $network.Add("Internet gateway $id") }
    }
    @{ Compute = $compute; Network = $network }
}
