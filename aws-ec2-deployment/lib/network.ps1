#Requires -Version 7.0
# Network discovery / creation / removal. Only resources tagged by this lab are ever deleted.

function Get-DefaultRouteKind {
    param($RouteTable, [string[]]$AvailableNatIds)
    foreach ($route in @($RouteTable.Routes)) {
        if ($route.DestinationCidrBlock -ne '0.0.0.0/0') { continue }
        if ($route.GatewayId -like 'igw-*') { return 'public' }
        if ($route.NatGatewayId -like 'nat-*' -and $route.NatGatewayId -in $AvailableNatIds) { return 'private' }
    }
    return $null
}

function Test-LabTagged {
    param($Tags)
    foreach ($tag in @($Tags)) {
        if ($tag.Key -eq $script:Cfg.TagKey -and $tag.Value -eq $script:Cfg.TagValue) { return $true }
    }
    $false
}

# A VPC qualifies only if it has >=2 private subnets (default route -> available NAT gateway)
# and >=2 public subnets (default route -> internet gateway) in different AZs.
function Find-ReusableNetwork {
    param([string]$PreferVpcId)

    $vpcs = @((Invoke-Aws @('ec2', 'describe-vpcs', '--filters', 'Name=state,Values=available')).Vpcs)
    $subnets = @((Invoke-Aws @('ec2', 'describe-subnets')).Subnets)
    $routeTables = @((Invoke-Aws @('ec2', 'describe-route-tables')).RouteTables)
    $natResult = Invoke-Aws @('ec2', 'describe-nat-gateways', '--filter', 'Name=state,Values=available')
    $natIds = @(@($natResult.NatGateways) | ForEach-Object { $_.NatGatewayId })

    $ordered = @($vpcs | Where-Object { -not (Test-LabTagged $_.Tags) } |
            Sort-Object { if ($_.VpcId -eq $PreferVpcId) { 0 } else { 1 } }, VpcId)

    foreach ($vpc in $ordered) {
        $vpcRts = @($routeTables | Where-Object { $_.VpcId -eq $vpc.VpcId })
        $mainRt = $vpcRts | Where-Object { @($_.Associations | Where-Object { $_.Main }).Count -gt 0 } | Select-Object -First 1
        $public = @(); $private = @()
        foreach ($subnet in @($subnets | Where-Object { $_.VpcId -eq $vpc.VpcId })) {
            $rt = $vpcRts | Where-Object { @($_.Associations | Where-Object { $_.SubnetId -eq $subnet.SubnetId }).Count -gt 0 } | Select-Object -First 1
            if (-not $rt) { $rt = $mainRt }
            if (-not $rt) { continue }
            switch (Get-DefaultRouteKind -RouteTable $rt -AvailableNatIds $natIds) {
                'public'  { $public += $subnet }
                'private' { $private += $subnet }
            }
        }
        $pub = @($public | Group-Object AvailabilityZone | ForEach-Object { $_.Group[0] } | Select-Object -First 2)
        $priv = @($private | Group-Object AvailabilityZone | ForEach-Object { $_.Group[0] } | Select-Object -First 2)
        if ($pub.Count -ge 2 -and $priv.Count -ge 2) {
            return @{
                mode              = 'reused'
                vpcId             = $vpc.VpcId
                vpcCidr           = $vpc.CidrBlock
                publicSubnetIds   = @($pub | ForEach-Object { $_.SubnetId })
                publicSubnetCidrs = @($pub | ForEach-Object { $_.CidrBlock })
                privateSubnetIds  = @($priv | ForEach-Object { $_.SubnetId })
            }
        }
    }
    $null
}

function Set-DefaultRoute {
    param([string]$RouteTableId, [ValidateSet('igw', 'nat')][string]$Kind, [string]$TargetId)
    $flag = if ($Kind -eq 'igw') { '--gateway-id' } else { '--nat-gateway-id' }
    $current = Invoke-Aws @('ec2', 'describe-route-tables', '--route-table-ids', $RouteTableId,
        '--query', "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'] | [0]")
    if (-not $current) {
        Invoke-Aws @('ec2', 'create-route', '--route-table-id', $RouteTableId, '--destination-cidr-block', '0.0.0.0/0', $flag, $TargetId) | Out-Null
    }
    elseif ($TargetId -notin @($current.GatewayId, $current.NatGatewayId)) {
        Invoke-Aws @('ec2', 'replace-route', '--route-table-id', $RouteTableId, '--destination-cidr-block', '0.0.0.0/0', $flag, $TargetId) | Out-Null
    }
}

function Ensure-RouteTable {
    param([string]$VpcId, [string]$Name, [string[]]$SubnetIds)
    $rtId = Find-LabResource describe-route-tables $Name 'RouteTables[0].RouteTableId' @("Name=vpc-id,Values=$VpcId")
    if (-not $rtId) {
        $rtId = Invoke-Aws @('ec2', 'create-route-table', '--vpc-id', $VpcId,
            '--tag-specifications', (Get-LabTagSpec 'route-table' $Name), '--query', 'RouteTable.RouteTableId') -Text
        Write-Ok "Route table $Name $rtId created"
    }
    $associated = @(Invoke-Aws @('ec2', 'describe-route-tables', '--route-table-ids', $rtId,
            '--query', 'RouteTables[0].Associations[].SubnetId'))
    foreach ($subnetId in $SubnetIds) {
        if ($subnetId -notin $associated) {
            Invoke-Aws @('ec2', 'associate-route-table', '--route-table-id', $rtId, '--subnet-id', $subnetId) | Out-Null
        }
    }
    $rtId
}

function Ensure-LabVpc {
    $c = $script:Cfg
    Write-Info "Using a dedicated lab VPC ($($c.VpcCidr)) with public + private subnets and a NAT gateway"

    $vpcId = Find-LabResource describe-vpcs vpc 'Vpcs[0].VpcId'
    if (-not $vpcId) {
        $vpcId = Invoke-Aws @('ec2', 'create-vpc', '--cidr-block', $c.VpcCidr,
            '--tag-specifications', (Get-LabTagSpec 'vpc' 'vpc'), '--query', 'Vpc.VpcId') -Text
        Write-Ok "VPC $vpcId created"
    }
    Invoke-Aws @('ec2', 'wait', 'vpc-available', '--vpc-ids', $vpcId) | Out-Null
    Invoke-Aws @('ec2', 'modify-vpc-attribute', '--vpc-id', $vpcId, '--enable-dns-support') | Out-Null
    Invoke-Aws @('ec2', 'modify-vpc-attribute', '--vpc-id', $vpcId, '--enable-dns-hostnames') | Out-Null

    $igwId = Find-LabResource describe-internet-gateways igw 'InternetGateways[0].InternetGatewayId'
    if (-not $igwId) {
        $igwId = Invoke-Aws @('ec2', 'create-internet-gateway', '--tag-specifications',
            (Get-LabTagSpec 'internet-gateway' 'igw'), '--query', 'InternetGateway.InternetGatewayId') -Text
        Write-Ok "Internet gateway $igwId created"
    }
    $attachedTo = Invoke-Aws @('ec2', 'describe-internet-gateways', '--internet-gateway-ids', $igwId,
        '--query', 'InternetGateways[0].Attachments[0].VpcId') -Text
    if ($attachedTo -ne $vpcId) {
        Invoke-Aws @('ec2', 'attach-internet-gateway', '--internet-gateway-id', $igwId, '--vpc-id', $vpcId) | Out-Null
    }

    $azs = @(Invoke-Aws @('ec2', 'describe-availability-zones', '--filters', 'Name=state,Values=available',
            'Name=zone-type,Values=availability-zone', '--query', 'AvailabilityZones[].ZoneName') | Sort-Object | Select-Object -First 2)
    if ($azs.Count -lt 2) { throw 'Region needs at least two availability zones.' }

    $plan = @(
        @{ Name = 'pub-1'; Cidr = '10.77.0.0/24'; Az = $azs[0]; Public = $true },
        @{ Name = 'pub-2'; Cidr = '10.77.1.0/24'; Az = $azs[1]; Public = $true },
        @{ Name = 'priv-1'; Cidr = '10.77.10.0/24'; Az = $azs[0]; Public = $false },
        @{ Name = 'priv-2'; Cidr = '10.77.11.0/24'; Az = $azs[1]; Public = $false })
    $ids = @{}
    foreach ($s in $plan) {
        $sid = Find-LabResource describe-subnets $s.Name 'Subnets[0].SubnetId' @("Name=vpc-id,Values=$vpcId")
        if (-not $sid) {
            $sid = Invoke-Aws @('ec2', 'create-subnet', '--vpc-id', $vpcId, '--cidr-block', $s.Cidr,
                '--availability-zone', $s.Az, '--tag-specifications', (Get-LabTagSpec 'subnet' $s.Name),
                '--query', 'Subnet.SubnetId') -Text
            Write-Ok "Subnet $($s.Name) $sid created ($($s.Az))"
        }
        $ids[$s.Name] = $sid
    }

    $eipId = Find-LabResource describe-addresses nat-eip 'Addresses[0].AllocationId'
    if (-not $eipId) {
        $eipId = Invoke-Aws @('ec2', 'allocate-address', '--domain', 'vpc', '--tag-specifications',
            (Get-LabTagSpec 'elastic-ip' 'nat-eip'), '--query', 'AllocationId') -Text
        Write-Ok "Elastic IP $eipId allocated"
    }
    $natId = Find-LabResource describe-nat-gateways nat 'NatGateways[0].NatGatewayId' `
        @("Name=vpc-id,Values=$vpcId", 'Name=state,Values=pending,available') -FilterParam '--filter'
    if (-not $natId) {
        $natId = Invoke-Aws @('ec2', 'create-nat-gateway', '--subnet-id', $ids['pub-1'], '--allocation-id', $eipId,
            '--tag-specifications', (Get-LabTagSpec 'natgateway' 'nat'), '--query', 'NatGateway.NatGatewayId') -Text
        Write-Ok "NAT gateway $natId creating"
    }
    Invoke-Aws @('ec2', 'wait', 'nat-gateway-available', '--nat-gateway-ids', $natId) | Out-Null

    $pubRt = Ensure-RouteTable -VpcId $vpcId -Name 'rt-public' -SubnetIds @($ids['pub-1'], $ids['pub-2'])
    Set-DefaultRoute -RouteTableId $pubRt -Kind igw -TargetId $igwId
    $privRt = Ensure-RouteTable -VpcId $vpcId -Name 'rt-private' -SubnetIds @($ids['priv-1'], $ids['priv-2'])
    Set-DefaultRoute -RouteTableId $privRt -Kind nat -TargetId $natId

    @{
        mode              = 'created'
        vpcId             = $vpcId
        vpcCidr           = $c.VpcCidr
        publicSubnetIds   = @($ids['pub-1'], $ids['pub-2'])
        publicSubnetCidrs = @('10.77.0.0/24', '10.77.1.0/24')
        privateSubnetIds  = @($ids['priv-1'], $ids['priv-2'])
    }
}

function Ensure-Network {
    $labVpc = Find-LabResource describe-vpcs vpc 'Vpcs[0].VpcId'
    if ($labVpc) {
        Write-Info "Found lab-owned VPC $labVpc (from an earlier run); adopting it"
        $network = Ensure-LabVpc
    }
    else {
        $network = Find-ReusableNetwork -PreferVpcId $script:State.network.vpcId
        if ($network) {
            Write-Ok "Reusing existing VPC $($network.vpcId) ($($network.vpcCidr)): 2 private subnets behind NAT + 2 public subnets"
            Write-Info 'Nothing in this VPC is modified or deleted by the lab, only the resources the lab adds to it.'
        }
        else {
            Write-Info 'No VPC with 2 private (NAT) + 2 public subnets found'
            $network = Ensure-LabVpc
        }
    }
    $script:State.network = $network
    Save-LabState
    $network
}

function Remove-LabNetwork {
    $c = $script:Cfg
    $vpcId = Find-LabResource describe-vpcs vpc 'Vpcs[0].VpcId'
    if (-not $vpcId) { Write-Ok 'No lab-created VPC present'; return }
    Write-Info "Removing lab VPC $vpcId and its components"

    $natIds = @(Invoke-Aws @('ec2', 'describe-nat-gateways', '--filter', "Name=vpc-id,Values=$vpcId",
            "Name=tag:$($c.TagKey),Values=$($c.TagValue)", 'Name=state,Values=pending,available,failed',
            '--query', 'NatGateways[].NatGatewayId'))
    foreach ($natId in $natIds) {
        Invoke-Aws @('ec2', 'delete-nat-gateway', '--nat-gateway-id', $natId) | Out-Null
        Wait-Until "NAT gateway $natId to delete" -TimeoutSec 600 -Condition {
            (Invoke-Aws @('ec2', 'describe-nat-gateways', '--nat-gateway-ids', $natId, '--query', 'NatGateways[0].State') -Text -AllowFail) -eq 'deleted'
        } | Out-Null
        Write-Ok "NAT gateway $natId deleted"
    }

    $eipIds = @(Invoke-Aws @('ec2', 'describe-addresses', '--filters', "Name=tag:$($c.TagKey),Values=$($c.TagValue)",
            "Name=tag:Name,Values=$($c.LabName)-nat-eip", '--query', 'Addresses[].AllocationId'))
    foreach ($eipId in $eipIds) {
        Wait-Until "Elastic IP $eipId to release" -TimeoutSec 180 -IntervalSec 5 -Condition {
            Invoke-Aws @('ec2', 'release-address', '--allocation-id', $eipId) -AllowFail | Out-Null
            $script:LastAwsOk
        }
        Write-Ok "Elastic IP $eipId released"
    }

    $rtIds = @(Invoke-Aws @('ec2', 'describe-route-tables', '--filters', "Name=vpc-id,Values=$vpcId",
            "Name=tag:$($c.TagKey),Values=$($c.TagValue)", '--query', 'RouteTables[].RouteTableId'))
    foreach ($rtId in $rtIds) {
        $assocs = @(Invoke-Aws @('ec2', 'describe-route-tables', '--route-table-ids', $rtId,
                '--query', 'RouteTables[0].Associations[?!Main].RouteTableAssociationId'))
        foreach ($assoc in $assocs) { Invoke-Aws @('ec2', 'disassociate-route-table', '--association-id', $assoc) | Out-Null }
        Invoke-Aws @('ec2', 'delete-route-table', '--route-table-id', $rtId) | Out-Null
        Write-Ok "Route table $rtId deleted"
    }

    $subnetIds = @(Invoke-Aws @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$vpcId",
            "Name=tag:$($c.TagKey),Values=$($c.TagValue)", '--query', 'Subnets[].SubnetId'))
    foreach ($subnetId in $subnetIds) {
        Wait-Until "subnet $subnetId to delete" -TimeoutSec 600 -Condition {
            Invoke-Aws @('ec2', 'delete-subnet', '--subnet-id', $subnetId) -AllowFail | Out-Null
            $script:LastAwsOk
        }
        Write-Ok "Subnet $subnetId deleted"
    }

    $igwIds = @(Invoke-Aws @('ec2', 'describe-internet-gateways', '--filters', "Name=tag:$($c.TagKey),Values=$($c.TagValue)",
            "Name=attachment.vpc-id,Values=$vpcId", '--query', 'InternetGateways[].InternetGatewayId'))
    foreach ($igwId in $igwIds) {
        Invoke-Aws @('ec2', 'detach-internet-gateway', '--internet-gateway-id', $igwId, '--vpc-id', $vpcId) | Out-Null
        Invoke-Aws @('ec2', 'delete-internet-gateway', '--internet-gateway-id', $igwId) | Out-Null
        Write-Ok "Internet gateway $igwId deleted"
    }
    $strayIgw = Find-LabResource describe-internet-gateways igw 'InternetGateways[0].InternetGatewayId'
    if ($strayIgw) {
        Invoke-Aws @('ec2', 'delete-internet-gateway', '--internet-gateway-id', $strayIgw) -AllowFail | Out-Null
    }

    Wait-Until "VPC $vpcId to delete" -TimeoutSec 300 -Condition {
        Invoke-Aws @('ec2', 'delete-vpc', '--vpc-id', $vpcId) -AllowFail | Out-Null
        $script:LastAwsOk
    }
    Write-Ok "VPC $vpcId deleted"
}
