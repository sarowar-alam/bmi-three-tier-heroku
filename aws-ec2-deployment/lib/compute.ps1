#Requires -Version 7.0
# IAM, security groups, EC2, ALB and Route53. Every create is idempotent; every delete re-checks the lab tag.

# ------------------------------------------------------------------ certificate + DNS

function Assert-Certificate {
    $cert = (Invoke-Aws @('acm', 'describe-certificate', '--certificate-arn', $script:Cfg.CertificateArn)).Certificate
    if ($cert.Status -ne 'ISSUED') { throw "ACM certificate status is '$($cert.Status)', expected ISSUED." }
    $domain = $script:Cfg.Domain
    $names = @($cert.DomainName) + @($cert.SubjectAlternativeNames)
    $covers = $names | Where-Object { $_ -eq $domain -or ($_.StartsWith('*.') -and $domain.EndsWith($_.Substring(1))) }
    if (-not $covers) { throw "ACM certificate does not cover $domain (covers: $($names -join ', '))." }
    Write-Ok "ACM certificate is ISSUED and covers $domain"
}

function Get-DnsRecordSets {
    $domain = $script:Cfg.Domain
    $result = Invoke-Aws @('route53', 'list-resource-record-sets', '--hosted-zone-id', $script:Cfg.HostedZoneId,
        '--start-record-name', $domain, '--max-items', '10')
    @(@($result.ResourceRecordSets) | Where-Object { $_.Name -eq "$domain." })
}

function Get-DnsRecordA { Get-DnsRecordSets | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1 }

function Assert-DnsNameFree {
    $existing = @(Get-DnsRecordSets)
    if ($existing.Count -gt 0 -and -not $script:State.dns.owned) {
        $types = ($existing | ForEach-Object { $_.Type }) -join ', '
        throw "Route53 already has a record named $($script:Cfg.Domain) ($types) that this lab did not create. Remove it or use -Domain with another name."
    }
    Write-Ok "Route53 name $($script:Cfg.Domain) is free or already owned by the lab"
}

function Invoke-DnsChange {
    param([string]$Action, $RecordSet)
    $batch = @{ Changes = @(@{ Action = $Action; ResourceRecordSet = $RecordSet }) }
    $changeId = Invoke-Aws @('route53', 'change-resource-record-sets', '--hosted-zone-id', $script:Cfg.HostedZoneId,
        '--change-batch', (New-JsonFileArg $batch), '--query', 'ChangeInfo.Id') -Text
    Invoke-Aws @('route53', 'wait', 'resource-record-sets-changed', '--id', $changeId) | Out-Null
}

function Set-DnsAlias {
    param([string]$AlbDns, [string]$AlbZoneId)
    Invoke-DnsChange 'UPSERT' @{
        Name = $script:Cfg.Domain; Type = 'A'
        AliasTarget = @{ HostedZoneId = $AlbZoneId; DNSName = $AlbDns; EvaluateTargetHealth = $false }
    }
    $script:State.dns.owned = $true
    Save-LabState
}

function Set-DnsFault {
    Invoke-DnsChange 'UPSERT' @{
        Name = $script:Cfg.Domain; Type = 'A'; TTL = 60
        ResourceRecords = @(@{ Value = $script:Cfg.FaultDnsIp })
    }
}

function Test-DnsPointsToAlb {
    param([string]$AlbDns)
    $record = Get-DnsRecordA
    if (-not $record) { return @{ Ok = $false; Detail = "No A record exists for $($script:Cfg.Domain)" } }
    if ($record.AliasTarget) {
        $target = ([string]$record.AliasTarget.DNSName).TrimEnd('.').ToLower() -replace '^dualstack\.', ''
        $expected = $AlbDns.TrimEnd('.').ToLower()
        if ($target -eq $expected) { return @{ Ok = $true; Detail = "Alias A record -> $expected" } }
        return @{ Ok = $false; Detail = "Alias points to $target, expected $expected" }
    }
    $values = (@($record.ResourceRecords) | ForEach-Object { $_.Value }) -join ', '
    @{ Ok = $false; Detail = "Plain A record -> $values (TTL $($record.TTL)), expected an alias to $AlbDns" }
}

function Test-DnsRecordOurs {
    param($Record)
    if (-not $Record) { return $false }
    $alias = if ($Record.AliasTarget) { ([string]$Record.AliasTarget.DNSName).ToLower() -replace '^dualstack\.', '' } else { '' }
    $ips = @(@($Record.ResourceRecords) | ForEach-Object { $_.Value })
    ($alias -like "$($script:Cfg.LabName)-alb-*") -or ($script:Cfg.FaultDnsIp -in $ips)
}

function Remove-DnsRecordIfOwned {
    $record = Get-DnsRecordA
    if (-not $record) { Write-Ok 'No Route53 record to delete'; return }
    if (-not (Test-DnsRecordOurs $record)) {
        Write-Warn "Record $($script:Cfg.Domain) does not point at a lab ALB or the lab fault address; leaving it untouched."
        return
    }
    Invoke-DnsChange 'DELETE' $record
    Write-Ok "Route53 record $($script:Cfg.Domain) deleted"
}

# ------------------------------------------------------------------ IAM

function Get-LabIamNames {
    @{ Role = "$($script:Cfg.LabName)-ec2-role"; Profile = "$($script:Cfg.LabName)-ec2-profile" }
}

function Test-IamRoleOwned {
    param([string]$RoleName)
    $tag = Invoke-Aws @('iam', 'get-role', '--role-name', $RoleName, '--query',
        "Role.Tags[?Key=='$($script:Cfg.TagKey)'].Value | [0]") -Text -AllowFail
    $tag -eq $script:Cfg.TagValue
}

function Ensure-InstanceProfile {
    $n = Get-LabIamNames
    $policyArn = 'arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore'

    $role = Invoke-Aws @('iam', 'get-role', '--role-name', $n.Role) -AllowFail
    if (-not $role) {
        $trust = @{ Version = '2012-10-17'; Statement = @(@{
                    Effect = 'Allow'; Principal = @{ Service = 'ec2.amazonaws.com' }; Action = 'sts:AssumeRole' }) }
        Invoke-Aws (@('iam', 'create-role', '--role-name', $n.Role, '--assume-role-policy-document', (New-JsonFileArg $trust),
                '--tags') + (Get-LabTagPairs 'ec2-role')) | Out-Null
        Write-Ok "IAM role $($n.Role) created"
    }
    elseif (-not (Test-IamRoleOwned $n.Role)) {
        throw "IAM role $($n.Role) exists but was not created by this lab; refusing to use it."
    }
    Invoke-Aws @('iam', 'attach-role-policy', '--role-name', $n.Role, '--policy-arn', $policyArn) | Out-Null

    $instProfile = Invoke-Aws @('iam', 'get-instance-profile', '--instance-profile-name', $n.Profile) -AllowFail
    if (-not $instProfile) {
        Invoke-Aws (@('iam', 'create-instance-profile', '--instance-profile-name', $n.Profile, '--tags') + (Get-LabTagPairs 'ec2-profile')) | Out-Null
        Write-Ok "Instance profile $($n.Profile) created"
        $instProfile = Invoke-Aws @('iam', 'get-instance-profile', '--instance-profile-name', $n.Profile)
    }
    if ($n.Role -notin @(@($instProfile.InstanceProfile.Roles) | ForEach-Object { $_.RoleName })) {
        Invoke-Aws @('iam', 'add-role-to-instance-profile', '--instance-profile-name', $n.Profile, '--role-name', $n.Role) | Out-Null
    }
    $n.Profile
}

function Remove-InstanceProfile {
    $n = Get-LabIamNames
    $instProfile = Invoke-Aws @('iam', 'get-instance-profile', '--instance-profile-name', $n.Profile) -AllowFail
    $roleExists = Invoke-Aws @('iam', 'get-role', '--role-name', $n.Role) -AllowFail
    if ($roleExists -and -not (Test-IamRoleOwned $n.Role)) {
        Write-Warn "IAM role $($n.Role) is not tagged by the lab; leaving it untouched."
        return
    }
    if ($instProfile) {
        foreach ($r in @($instProfile.InstanceProfile.Roles)) {
            Invoke-Aws @('iam', 'remove-role-from-instance-profile', '--instance-profile-name', $n.Profile, '--role-name', $r.RoleName) | Out-Null
        }
        Invoke-Aws @('iam', 'delete-instance-profile', '--instance-profile-name', $n.Profile) | Out-Null
        Write-Ok "Instance profile $($n.Profile) deleted"
    }
    if ($roleExists) {
        $attached = @(Invoke-Aws @('iam', 'list-attached-role-policies', '--role-name', $n.Role, '--query', 'AttachedPolicies[].PolicyArn'))
        foreach ($arn in $attached) { Invoke-Aws @('iam', 'detach-role-policy', '--role-name', $n.Role, '--policy-arn', $arn) | Out-Null }
        Invoke-Aws @('iam', 'delete-role', '--role-name', $n.Role) | Out-Null
        Write-Ok "IAM role $($n.Role) deleted"
    }
    if (-not $instProfile -and -not $roleExists) { Write-Ok 'No IAM role/profile to delete' }
}

# ------------------------------------------------------------------ security groups

function Add-SgIngress {
    param([string]$GroupId, [string]$Permission)
    Invoke-Aws @('ec2', 'authorize-security-group-ingress', '--group-id', $GroupId, '--ip-permissions', $Permission) -AllowFail | Out-Null
    if (-not $script:LastAwsOk -and $script:LastAwsError -notmatch 'InvalidPermission.Duplicate') {
        throw "Could not add security group rule: $($script:LastAwsError)"
    }
}

function Ensure-SecurityGroup {
    param([string]$VpcId, [string]$Name, [string]$Description)
    $id = Find-LabResource describe-security-groups $Name 'SecurityGroups[0].GroupId' @("Name=vpc-id,Values=$VpcId")
    if (-not $id) {
        $id = Invoke-Aws @('ec2', 'create-security-group', '--group-name', "$($script:Cfg.LabName)-$Name",
            '--description', $Description, '--vpc-id', $VpcId,
            '--tag-specifications', (Get-LabTagSpec 'security-group' $Name), '--query', 'GroupId') -Text
        Write-Ok "Security group $Name $id created"
    }
    $id
}

function Ensure-SecurityGroups {
    param([string]$VpcId)
    $alb = Ensure-SecurityGroup -VpcId $VpcId -Name 'alb-sg' -Description 'Break-fix lab ALB'
    Add-SgIngress $alb 'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description=http}]'
    Add-SgIngress $alb 'IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0,Description=https}]'
    $ec2 = Ensure-SecurityGroup -VpcId $VpcId -Name 'ec2-sg' -Description 'Break-fix lab instance'
    Add-SgIngress $ec2 "IpProtocol=tcp,FromPort=80,ToPort=80,UserIdGroupPairs=[{GroupId=$alb,Description=from-alb}]"
    @{ Alb = $alb; Ec2 = $ec2 }
}

function Remove-SecurityGroups {
    foreach ($name in 'ec2-sg', 'alb-sg') {
        $ids = @((Find-LabResource describe-security-groups $name 'SecurityGroups[].GroupId') -split '\s+' | Where-Object { $_ })
        foreach ($id in $ids) {
            Wait-Until "security group $name ($id) to delete" -TimeoutSec 900 -Condition {
                Invoke-Aws @('ec2', 'delete-security-group', '--group-id', $id) -AllowFail | Out-Null
                $script:LastAwsOk
            }
            Write-Ok "Security group $name $id deleted"
        }
    }
}

# ------------------------------------------------------------------ EC2

function Resolve-UbuntuAmi {
    $versions = if ($script:Cfg.UbuntuVersion -eq 'latest') { @('26.04', '24.04') } else { @($script:Cfg.UbuntuVersion) }
    foreach ($v in $versions) {
        $name = "/aws/service/canonical/ubuntu/server/$v/stable/current/amd64/hvm/ebs-gp3/ami-id"
        $ami = Invoke-Aws @('ssm', 'get-parameter', '--name', $name, '--query', 'Parameter.Value') -Text -AllowFail
        if ($ami) { return @{ Id = $ami; Version = $v } }
    }
    throw "No Ubuntu AMI found for: $($versions -join ', ')."
}

function Get-LabInstanceId {
    Find-LabResource describe-instances instance 'Reservations[0].Instances[0].InstanceId' `
        @('Name=instance-state-name,Values=pending,running,stopping,stopped')
}

function Get-RenderedUserData {
    $template = Get-Content -Raw -Path (Join-Path $script:LabRoot 'userdata/bootstrap.sh')
    $text = $template.Replace("`r`n", "`n").
        Replace('__REPO_URL__', $script:Cfg.RepoUrl).
        Replace('__REPO_REF__', $script:Cfg.RepoRef).
        Replace('__DOMAIN__', $script:Cfg.Domain)
    $path = Join-Path ([IO.Path]::GetTempPath()) "lab-userdata-$([guid]::NewGuid().ToString('N')).sh"
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
    $script:TempFiles.Add($path)
    "file://$path"
}

function Ensure-Instance {
    param([string]$SubnetId, [string]$SecurityGroupId, [string]$ProfileName)
    $id = Get-LabInstanceId
    if ($id) {
        $state = Invoke-Aws @('ec2', 'describe-instances', '--instance-ids', $id, '--query', 'Reservations[0].Instances[0].State.Name') -Text
        if ($state -eq 'stopped') { Invoke-Aws @('ec2', 'start-instances', '--instance-ids', $id) | Out-Null }
        Write-Ok "Instance $id already exists ($state)"
    }
    else {
        $ami = Resolve-UbuntuAmi
        Write-Info "Launching $($script:Cfg.InstanceType) from Ubuntu $($ami.Version) AMI $($ami.Id) in private subnet $SubnetId"
        $runArgs = @('ec2', 'run-instances', '--image-id', $ami.Id, '--instance-type', $script:Cfg.InstanceType,
            '--subnet-id', $SubnetId, '--security-group-ids', $SecurityGroupId, '--no-associate-public-ip-address',
            '--iam-instance-profile', "Name=$ProfileName",
            '--metadata-options', 'HttpTokens=required,HttpEndpoint=enabled,HttpPutResponseHopLimit=2',
            '--block-device-mappings', 'DeviceName=/dev/sda1,Ebs={VolumeSize=20,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}',
            '--user-data', (Get-RenderedUserData),
            '--tag-specifications', (Get-LabTagSpec 'instance' 'instance'), (Get-LabTagSpec 'volume' 'volume'),
            '--query', 'Instances[0].InstanceId')
        $attempt = 0
        do {
            $attempt++
            $id = Invoke-Aws $runArgs -Text -AllowFail
            if ($script:LastAwsOk) { break }
            if ($script:LastAwsError -notmatch 'Invalid IAM Instance Profile|iamInstanceProfile') { throw "run-instances failed: $($script:LastAwsError)" }
            Start-Sleep -Seconds 10
        } while ($attempt -lt 8)
        if (-not $id) { throw "run-instances failed: $($script:LastAwsError)" }
        Write-Ok "Instance $id launched"
    }
    Invoke-Aws @('ec2', 'wait', 'instance-running', '--instance-ids', $id) | Out-Null
    $id
}

function Remove-Instance {
    $ids = @((Find-LabResource describe-instances instance 'Reservations[].Instances[].InstanceId' `
                @('Name=instance-state-name,Values=pending,running,stopping,stopped')) -split '\s+' | Where-Object { $_ })
    foreach ($id in $ids) {
        Invoke-Aws @('ec2', 'terminate-instances', '--instance-ids', $id) | Out-Null
        Invoke-Aws @('ec2', 'wait', 'instance-terminated', '--instance-ids', $id) | Out-Null
        Write-Ok "Instance $id terminated"
    }
    if (-not $ids) { Write-Ok 'No instance to terminate' }
}

function Wait-SsmOnline {
    param([string]$InstanceId)
    Wait-Until 'SSM agent to register (needs the NAT gateway)' -TimeoutSec 900 -IntervalSec 10 -Condition {
        (Invoke-Aws @('ssm', 'describe-instance-information', '--filters', "Key=InstanceIds,Values=$InstanceId",
                '--query', 'InstanceInformationList[0].PingStatus') -Text -AllowFail) -eq 'Online'
    }
}

function Wait-Bootstrap {
    param([string]$InstanceId)
    $probe = 'if [ -f /var/lib/bmi-lab/bootstrap.done ]; then echo DONE; elif [ -f /var/lib/bmi-lab/bootstrap.failed ]; then echo FAILED; tail -n 40 /var/log/bmi-lab-bootstrap.log; else echo RUNNING; fi'
    Wait-Until 'user-data bootstrap (packages, build, database, nginx)' -TimeoutSec 1800 -IntervalSec 20 -Condition {
        $r = Invoke-SsmScript -InstanceId $InstanceId -Script $probe -TimeoutSec 60
        if ($r.Output -match '^FAILED') { throw "Bootstrap failed on the instance:`n$($r.Output)" }
        $r.Output.Trim() -eq 'DONE'
    }
}

# ------------------------------------------------------------------ load balancer

function Test-ElbOwned {
    param([string]$Arn)
    $tag = Invoke-Aws @('elbv2', 'describe-tags', '--resource-arns', $Arn, '--query',
        "TagDescriptions[0].Tags[?Key=='$($script:Cfg.TagKey)'].Value | [0]") -Text -AllowFail
    $tag -eq $script:Cfg.TagValue
}

function Ensure-LoadBalancer {
    param([string]$VpcId, [string[]]$PublicSubnetIds, [string]$AlbSgId, [string]$InstanceId)
    $c = $script:Cfg
    $tgName = "$($c.LabName)-tg"
    $albName = "$($c.LabName)-alb"

    $tg = Invoke-Aws @('elbv2', 'describe-target-groups', '--names', $tgName) -AllowFail
    if ($tg) {
        $tgArn = $tg.TargetGroups[0].TargetGroupArn
        if (-not (Test-ElbOwned $tgArn)) { throw "Target group $tgName exists but is not tagged by this lab." }
    }
    else {
        $tgArn = Invoke-Aws (@('elbv2', 'create-target-group', '--name', $tgName, '--protocol', 'HTTP', '--port', '80',
                '--vpc-id', $VpcId, '--target-type', 'instance', '--health-check-protocol', 'HTTP',
                '--health-check-path', '/health', '--health-check-interval-seconds', '15',
                '--health-check-timeout-seconds', '5', '--healthy-threshold-count', '2',
                '--unhealthy-threshold-count', '2', '--matcher', 'HttpCode=200', '--tags') + (Get-LabTagPairs 'tg') +
            @('--query', 'TargetGroups[0].TargetGroupArn')) -Text
        Write-Ok "Target group $tgName created"
    }
    Invoke-Aws @('elbv2', 'modify-target-group-attributes', '--target-group-arn', $tgArn,
        '--attributes', 'Key=deregistration_delay.timeout_seconds,Value=30') | Out-Null
    Invoke-Aws @('elbv2', 'register-targets', '--target-group-arn', $tgArn, '--targets', "Id=$InstanceId") | Out-Null

    $lb = Invoke-Aws @('elbv2', 'describe-load-balancers', '--names', $albName) -AllowFail
    if ($lb) {
        if (-not (Test-ElbOwned $lb.LoadBalancers[0].LoadBalancerArn)) { throw "Load balancer $albName exists but is not tagged by this lab." }
    }
    else {
        $lb = Invoke-Aws (@('elbv2', 'create-load-balancer', '--name', $albName, '--type', 'application',
                '--scheme', 'internet-facing', '--ip-address-type', 'ipv4', '--subnets') + $PublicSubnetIds +
            @('--security-groups', $AlbSgId, '--tags') + (Get-LabTagPairs 'alb'))
        Write-Ok "Load balancer $albName created"
    }
    $albArn = $lb.LoadBalancers[0].LoadBalancerArn
    Invoke-Aws @('elbv2', 'wait', 'load-balancer-available', '--load-balancer-arns', $albArn) | Out-Null
    $lb = Invoke-Aws @('elbv2', 'describe-load-balancers', '--load-balancer-arns', $albArn)

    $ports = @(@((Invoke-Aws @('elbv2', 'describe-listeners', '--load-balancer-arn', $albArn)).Listeners) | ForEach-Object { $_.Port })
    if (443 -notin $ports) {
        Invoke-Aws @('elbv2', 'create-listener', '--load-balancer-arn', $albArn, '--protocol', 'HTTPS', '--port', '443',
            '--certificates', "CertificateArn=$($c.CertificateArn)", '--ssl-policy', 'ELBSecurityPolicy-TLS13-1-2-2021-06',
            '--default-actions', "Type=forward,TargetGroupArn=$tgArn") | Out-Null
        Write-Ok 'HTTPS:443 listener created (ACM certificate)'
    }
    if (80 -notin $ports) {
        Invoke-Aws @('elbv2', 'create-listener', '--load-balancer-arn', $albArn, '--protocol', 'HTTP', '--port', '80',
            '--default-actions', 'Type=redirect,RedirectConfig={Protocol=HTTPS,Port=443,StatusCode=HTTP_301}') | Out-Null
        Write-Ok 'HTTP:80 -> HTTPS redirect listener created'
    }
    @{
        TgArn     = $tgArn
        AlbArn    = $albArn
        AlbDns    = $lb.LoadBalancers[0].DNSName
        AlbZoneId = $lb.LoadBalancers[0].CanonicalHostedZoneId
    }
}

function Remove-LoadBalancer {
    $c = $script:Cfg
    $albName = "$($c.LabName)-alb"
    $lb = Invoke-Aws @('elbv2', 'describe-load-balancers', '--names', $albName) -AllowFail
    if ($lb) {
        $arn = $lb.LoadBalancers[0].LoadBalancerArn
        if (Test-ElbOwned $arn) {
            Invoke-Aws @('elbv2', 'delete-load-balancer', '--load-balancer-arn', $arn) | Out-Null
            Invoke-Aws @('elbv2', 'wait', 'load-balancers-deleted', '--load-balancer-arns', $arn) | Out-Null
            Write-Ok "Load balancer $albName deleted"
        }
        else { Write-Warn "Load balancer $albName is not tagged by the lab; leaving it untouched." }
    }
    else { Write-Ok 'No load balancer to delete' }

    $tgName = "$($c.LabName)-tg"
    $tg = Invoke-Aws @('elbv2', 'describe-target-groups', '--names', $tgName) -AllowFail
    if ($tg) {
        $arn = $tg.TargetGroups[0].TargetGroupArn
        if (Test-ElbOwned $arn) {
            Wait-Until "target group $tgName to delete" -TimeoutSec 180 -IntervalSec 5 -Condition {
                Invoke-Aws @('elbv2', 'delete-target-group', '--target-group-arn', $arn) -AllowFail | Out-Null
                $script:LastAwsOk
            }
            Write-Ok "Target group $tgName deleted"
        }
        else { Write-Warn "Target group $tgName is not tagged by the lab; leaving it untouched." }
    }
}
