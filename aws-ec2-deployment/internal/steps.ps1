#Requires -Version 7.0
# SPOILER FILE: the five faults, how to detect them, and how to fix them.
# Learners should not open this file or let an AI assistant read it before solving the lab.

$script:CheckScript = @'
#!/bin/bash
export LC_ALL=C

python3 - <<'PY'
import ipaddress, os, re, subprocess

cidrs = [c for c in os.environ.get('PUB_CIDRS', '').split() if c]
status = subprocess.run(['ufw', 'status'], capture_output=True, text=True).stdout
if 'Status: active' not in status:
    print('STEP2|PASS|ufw is inactive: port 80 is open but the firewall is off (not recommended)')
    raise SystemExit

def port_matches(to):
    to = to.split(' ')[0]
    if to.lower() == 'anywhere':
        return True
    if '/' in to:
        to, proto = to.split('/', 1)
        if proto not in ('tcp', 'any'):
            return False
    for tok in to.split(','):
        if ':' in tok:
            lo, hi = tok.split(':', 1)
            if lo.isdigit() and hi.isdigit() and int(lo) <= 80 <= int(hi):
                return True
        elif tok == '80':
            return True
    return False

rules = []
for line in status.splitlines():
    if '(v6)' in line:
        continue
    parts = re.split(r'\s{2,}', line.strip())
    if len(parts) < 3 or not parts[1].split() or parts[1].split()[0] not in ('ALLOW', 'DENY', 'REJECT', 'LIMIT'):
        continue
    src = parts[2].strip()
    try:
        net = ipaddress.ip_network('0.0.0.0/0' if src.lower().startswith('anywhere') else src.split()[0], strict=False)
    except ValueError:
        continue
    rules.append((parts[0], parts[1].split()[0], net))

blocked = []
for cidr in cidrs:
    ip = ipaddress.ip_network(cidr, strict=False).network_address + 5
    verdict = 'DENY'
    for to, action, net in rules:
        if port_matches(to) and ip in net:
            verdict = action
            break
    if verdict not in ('ALLOW', 'LIMIT'):
        blocked.append(cidr)

if blocked:
    shown = '; '.join('%s %s %s' % (t, a, n) for t, a, n in rules if port_matches(t)) or 'no rule for port 80'
    print('STEP2|FAIL|ufw does not allow tcp/80 from the ALB subnets (%s). Port 80 rules: %s' % (', '.join(blocked), shown))
else:
    print('STEP2|PASS|ufw allows tcp/80 from the ALB subnets')
PY

res() { echo "STEP$1|$2|$3"; }

app_port=$(grep -E '^PORT=' /etc/bmi/bmi.env 2>/dev/null | head -1 | cut -d= -f2)
app_port=${app_port:-3000}

# step 3: nginx
nginx_out=$(nginx -t 2>&1); nginx_rc=$?
nginx_state=$(systemctl is-active nginx 2>/dev/null)
up_port=$(nginx -T 2>/dev/null | grep -Eo 'server 127\.0\.0\.1:[0-9]+' | head -1 | grep -Eo '[0-9]+$')
problems=()
[ "$nginx_rc" -ne 0 ] && problems+=("nginx -t fails: $(echo "$nginx_out" | grep -m1 -Ei 'emerg|error' | cut -c1-160)")
[ "$nginx_state" != active ] && problems+=("nginx service is $nginx_state")
[ -n "$up_port" ] && [ "$up_port" != "$app_port" ] && problems+=("upstream port is $up_port but the app listens on $app_port")
if [ ${#problems[@]} -eq 0 ]; then
  res 3 PASS "nginx config valid, service active, upstream port ${up_port:-$app_port}"
else
  res 3 FAIL "$(IFS=';'; echo "${problems[*]}")"
fi

# step 4: web root readable by the nginx worker user
bad=$(runuser -u www-data -- find /var/www/bmi \( \( -type d ! -executable \) -o \( ! -readable \) \) -print 2>&1 | head -3 | tr '\n' ' ')
runuser -u www-data -- test -r /var/www/bmi/index.html 2>/dev/null || bad="$bad index.html not readable by www-data"
if [ -z "${bad// /}" ]; then
  res 4 PASS "www-data can read the whole web root"
else
  res 4 FAIL "www-data cannot read /var/www/bmi: ${bad:0:200}"
fi

# step 5: systemd unit / app
unit=/etc/systemd/system/bmi-app.service
verify_out=$(systemd-analyze verify "$unit" 2>&1)
app_state=$(systemctl is-active bmi-app 2>/dev/null)
problems=()
bad_line=$(echo "$verify_out" | grep -iE 'failed|not found|no such file|executable|environment' | head -1 | cut -c1-160)
[ -n "$bad_line" ] && problems+=("unit check: $bad_line")
[ "$app_state" != active ] && problems+=("bmi-app is $app_state")
curl -fsS --max-time 5 "http://127.0.0.1:${app_port}/health" >/dev/null 2>&1 || problems+=("nothing healthy answers on 127.0.0.1:${app_port}/health")
if [ ${#problems[@]} -eq 0 ]; then
  res 5 PASS "bmi-app active and answering on port ${app_port}"
else
  res 5 FAIL "$(IFS=';'; echo "${problems[*]}")"
fi
'@

# Must match the healthy files written by userdata/bootstrap.sh.
$script:NginxSiteHealthy = @'
upstream bmi_api {
    server 127.0.0.1:3000;
}

server {
    listen 80 default_server;
    server_name _;

    root /var/www/bmi;
    index index.html;

    location = /health {
        proxy_pass http://bmi_api;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }

    location /api/ {
        proxy_pass http://bmi_api;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }

    location / {
        try_files $uri /index.html;
    }
}
'@

$script:UnitHealthy = @'
[Unit]
Description=BMI Health Tracker API
After=network.target postgresql.service
Wants=postgresql.service

[Service]
Type=simple
User=bmiapp
Group=bmiapp
WorkingDirectory=/opt/bmi/app/backend
EnvironmentFile=/etc/bmi/bmi.env
ExecStart=/usr/local/bin/node src/server.js
Restart=on-failure
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
'@

function Get-InjectScript {
    $brokenSite = $script:NginxSiteHealthy.Replace('127.0.0.1:3000', '127.0.0.1:3001')
    $brokenSite = ([regex]'proxy_set_header Host \$host;').Replace($brokenSite, 'proxy_set_header Host $host', 1)
    $brokenUnit = $script:UnitHealthy.Replace('/etc/bmi/bmi.env', '/etc/bmi/bmi-app.env').Replace('/usr/local/bin/node src', '/usr/local/bin/nodejs src')
    @"
#!/bin/bash
# Permissions, systemd, firewall, then nginx (restarted last).
chown -R root:root /var/www/bmi
chmod 750 /var/www/bmi
chmod 700 /var/www/bmi/assets 2>/dev/null || true

cat > /etc/systemd/system/bmi-app.service <<'LAB_EOF'
$brokenUnit
LAB_EOF
systemctl daemon-reload
systemctl restart bmi-app || true

ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow from 192.168.0.0/16 to any port 80 proto tcp >/dev/null
ufw --force enable >/dev/null

cat > /etc/nginx/sites-available/bmi <<'LAB_EOF'
$brokenSite
LAB_EOF
ln -sf /etc/nginx/sites-available/bmi /etc/nginx/sites-enabled/bmi
rm -f /etc/nginx/sites-enabled/default
systemctl restart nginx || true
echo INJECTED
"@
}

function Get-FixScript {
    param([int]$Id)
    switch ($Id) {
        2 {
            @'
#!/bin/bash
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow from "$VPC_CIDR" to any port 80 proto tcp
ufw --force enable >/dev/null
ufw status
'@
        }
        3 {
            @"
#!/bin/bash
cat > /etc/nginx/sites-available/bmi <<'LAB_EOF'
$($script:NginxSiteHealthy)
LAB_EOF
ln -sf /etc/nginx/sites-available/bmi /etc/nginx/sites-enabled/bmi
rm -f /etc/nginx/sites-enabled/default
nginx -t
if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl restart nginx; fi
systemctl is-active nginx
"@
        }
        4 {
            @'
#!/bin/bash
chown -R root:root /var/www/bmi
find /var/www/bmi -type d -exec chmod 755 {} +
find /var/www/bmi -type f -exec chmod 644 {} +
ls -ld /var/www/bmi
'@
        }
        5 {
            @"
#!/bin/bash
cat > /etc/systemd/system/bmi-app.service <<'LAB_EOF'
$($script:UnitHealthy)
LAB_EOF
systemctl daemon-reload
systemctl reset-failed bmi-app 2>/dev/null || true
systemctl restart bmi-app
sleep 3
systemctl is-active bmi-app
"@
        }
    }
}

function Get-LabSteps {
    @(
        [pscustomobject]@{
            Id = 1; Key = 'dns'; Title = 'DNS record'
            Symptom = 'The site does not load (connection times out); nslookup returns an unexpected IP.'
            Cause = 'The Route53 record points at an unreachable address instead of the load balancer.'
            FixSummary = 'Point the Route53 A record back at the ALB (alias).'
        }
        [pscustomobject]@{
            Id = 2; Key = 'firewall'; Title = 'Host firewall (ufw)'
            Symptom = 'The ALB answers with a gateway error and the target is unhealthy with a timeout.'
            Cause = 'ufw only allows port 80 from a wrong network, so the ALB health checks and traffic are dropped.'
            FixSummary = 'Allow tcp/80 from the VPC range in ufw (keep the firewall enabled).'
        }
        [pscustomobject]@{
            Id = 3; Key = 'nginx'; Title = 'Nginx configuration'
            Symptom = '502 Bad Gateway: Nginx is down (config error), then proxies to the wrong port.'
            Cause = 'A missing semicolon stops Nginx starting; the upstream also targets port 3001 instead of 3000.'
            FixSummary = 'Fix the syntax error and upstream port, run nginx -t, then reload.'
        }
        [pscustomobject]@{
            Id = 4; Key = 'permissions'; Title = 'Web root permissions'
            Symptom = 'The home page now fails with 500 Internal Server Error (or 403 Forbidden) even though Nginx is up.'
            Cause = 'The web root directories are not readable/traversable by the Nginx worker user (www-data).'
            FixSummary = 'Restore ownership root:root with dirs 755 and files 644 under /var/www/bmi.'
        }
        [pscustomobject]@{
            Id = 5; Key = 'systemd'; Title = 'systemd service (bmi-app)'
            Symptom = 'The page loads but data calls and /health return 502; the ALB target stays unhealthy.'
            Cause = 'The unit file references a missing EnvironmentFile and a non-existent ExecStart binary.'
            FixSummary = 'Correct EnvironmentFile and ExecStart, daemon-reload, reset-failed, restart.'
        }
    )
}

function Get-InstanceChecks {
    $ctx = Get-LabContext
    $r = Invoke-SsmScript -InstanceId $ctx.InstanceId -Script $script:CheckScript `
        -Env @{ PUB_CIDRS = ($ctx.PublicSubnetCidrs -join ' ') } -TimeoutSec 120
    $checks = @{}
    foreach ($line in ($r.Output -split "`n")) {
        if ($line -match '^STEP(\d)\|(PASS|FAIL)\|(.*)$') {
            $checks[[int]$Matches[1]] = @{ Pass = ($Matches[2] -eq 'PASS'); Detail = $Matches[3].Trim() }
        }
    }
    foreach ($id in 2..5) {
        if (-not $checks.ContainsKey($id)) {
            $checks[$id] = @{ Pass = $false; Detail = "Check did not run (SSM status $($r.Status)): $($r.Error.Trim())" }
        }
    }
    $checks
}

function Get-StepResult {
    param([int]$Id, [hashtable]$Checks)
    if ($Id -eq 1) {
        $ctx = Get-LabContext
        $dns = Test-DnsPointsToAlb -AlbDns $ctx.AlbDns
        return @{ Pass = $dns.Ok; Detail = $dns.Detail }
    }
    $Checks[$Id]
}

function Invoke-StepFix {
    param([int]$Id)
    $ctx = Get-LabContext
    if ($Id -eq 1) {
        $zone = $script:State.resources.albZoneId
        Set-DnsAlias -AlbDns $ctx.AlbDns -AlbZoneId $zone
        Clear-LocalDnsCache
        return 'Route53 alias record restored'
    }
    $r = Invoke-SsmScript -InstanceId $ctx.InstanceId -Script (Get-FixScript $Id) -Env @{ VPC_CIDR = $ctx.VpcCidr } -TimeoutSec 120
    if ($r.Status -ne 'Success') { throw "Fix for step $Id failed ($($r.Status)): $($r.Output) $($r.Error)" }
    $r.Output.Trim()
}

function Invoke-FaultInjection {
    $ctx = Get-LabContext
    Write-Info 'Applying the host-level faults over SSM'
    $r = Invoke-SsmScript -InstanceId $ctx.InstanceId -Script (Get-InjectScript) -TimeoutSec 180
    if ($r.Status -ne 'Success' -or $r.Output -notmatch 'INJECTED') {
        throw "Fault injection failed ($($r.Status)): $($r.Output) $($r.Error)"
    }
    # Best effort: remove the SSM agent's on-disk copy of the injected script.
    $cleanup = "find /var/lib/amazon /var/snap -type d -name '$($r.CommandId)' -exec rm -rf {} + 2>/dev/null; true"
    Invoke-SsmScript -InstanceId $ctx.InstanceId -Script $cleanup -TimeoutSec 60 | Out-Null
    Write-Info 'Changing the Route53 record'
    Set-DnsFault
    Clear-LocalDnsCache
    $script:State.stage = 'faulted'
    Save-LabState
}
