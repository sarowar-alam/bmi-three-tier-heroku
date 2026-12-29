# Manual deployment (AWS Console + server command line)

Deploys the BMI app the same way `deploy.ps1` does, but by hand and **without the break-fix faults**:

- AWS resources are created in the **AWS Console** (graphic mode).
- The application is installed on the server **step by step on the command line**: database, then backend, then frontend, then Nginx, with a check after each step.

```text
Route 53 alias (bmi.sarowar.xyz)
   -> ALB (public subnets, HTTPS 443)
      -> EC2 Ubuntu (private subnet): Nginx :80 -> Node API :3000 -> PostgreSQL :5432
```

The instance has no public IP. It reaches the internet through a NAT gateway and you log in with Session Manager (no SSH, no key pair).

**Values used** (change them if yours differ)

| Item | Value |
|------|-------|
| Region | Asia Pacific (Mumbai) `ap-south-1` |
| Domain | `bmi.sarowar.xyz` |
| Hosted zone ID | `Z0323767S1I25TB7Y1AT` |
| ACM certificate | Issued, covers `bmi.sarowar.xyz` (same region as the ALB) |
| VPC CIDR | `10.77.0.0/16` |
| Instance | `t3.small`, Ubuntu Server 24.04 LTS |
| Repository | `https://github.com/sarowar-alam/bmi-three-tier-heroku.git` (branch `main`) |

Cost: the NAT gateway, ALB and instance bill hourly. Clean up (Part 3) when you are done.

---

## Part 1: AWS Console

### 1. VPC, subnets, gateways, routes

VPC console, **Create VPC**, then **VPC and more**:

| Field | Value |
|-------|-------|
| Name tag auto-generation | `bmi` |
| IPv4 CIDR | `10.77.0.0/16` |
| Number of AZs | 2 |
| Public subnets | 2 (customize: `10.77.0.0/24`, `10.77.1.0/24`) |
| Private subnets | 2 (customize: `10.77.10.0/24`, `10.77.11.0/24`) |
| NAT gateways | In 1 AZ (the private instance needs it for apt, npm and git) |
| VPC endpoints | None |
| DNS options | Enable DNS hostnames and DNS resolution |

Click **Create VPC** and wait until the NAT gateway is `Available` (about 2 minutes). The wizard also creates the Internet Gateway, the Elastic IP, and the public and private route tables.

### 2. IAM role for Session Manager

IAM, Roles, **Create role**:

1. Trusted entity: **AWS service**, use case **EC2**.
2. Attach the policy **AmazonSSMManagedInstanceCore**.
3. Role name `bmi-ec2-role`, then **Create role**.

The console creates an instance profile with the same name automatically.

### 3. Security groups

EC2, Security Groups, **Create security group** (VPC `bmi-vpc`). Create two:

- **`bmi-alb-sg`**
  - Inbound: HTTP 80 from `Anywhere-IPv4`, HTTPS 443 from `Anywhere-IPv4`.
  - Outbound: default.
- **`bmi-ec2-sg`**
  - Inbound: HTTP 80, source = **Custom**, then select `bmi-alb-sg` (the security group, not an IP range).
  - No SSH rule.

### 4. Launch the EC2 instance

EC2, **Launch instance**:

| Field | Value |
|-------|-------|
| Name | `bmi-instance` |
| AMI | Ubuntu Server 24.04 LTS (64-bit x86) |
| Instance type | `t3.small` |
| Key pair | Proceed without a key pair |
| Network settings, Edit | VPC `bmi-vpc`; subnet = a **private** subnet; Auto-assign public IP = **Disable**; Select existing security group = `bmi-ec2-sg` |
| Storage | 20 GiB, gp3, Encrypted |
| Advanced, IAM instance profile | `bmi-ec2-role` |
| Advanced, Metadata version | **V2 only (token required)** |
| Advanced, User data | **Leave empty** (everything is installed by hand in Part 2) |

Click **Launch instance**.

### 5. Target group

EC2, Target Groups, **Create target group**:

1. Target type: **Instances**.
2. Name `bmi-tg`, protocol **HTTP**, port **80**, VPC `bmi-vpc`.
3. Health check: protocol HTTP, path `/health`. Under **Advanced health check settings**: healthy threshold 2, unhealthy threshold 2, timeout 5 s, interval 15 s, success codes 200.
4. **Next**, select `bmi-instance`, **Include as pending below** (port 80), **Create target group**.

The target will show unhealthy until Part 2 is finished. That is expected.

### 6. Application Load Balancer

EC2, Load Balancers, **Create load balancer**, **Application Load Balancer**:

| Field | Value |
|-------|-------|
| Name | `bmi-alb` |
| Scheme | Internet-facing |
| IP address type | IPv4 |
| VPC | `bmi-vpc` |
| Mappings | Both AZs, **public** subnets only |
| Security group | `bmi-alb-sg` (remove `default`) |
| Listener 1 | HTTPS:443, forward to `bmi-tg` |
| Certificate (ACM) | Select your existing certificate for `bmi.sarowar.xyz` |
| Security policy | `ELBSecurityPolicy-TLS13-1-2-2021-06` |

Click **Add listener** for a second listener: HTTP:80, **Redirect to URL**, HTTPS, port 443, status code 301. Then **Create load balancer** and wait until it is `Active`.

### 7. Route 53 alias record

Route 53, Hosted zones, the zone for `sarowar.xyz`:

1. If an old `bmi` record exists (for example pointing to `192.0.2.1`), delete it first.
2. **Create record**.
3. Record name `bmi`, type **A**.
4. Turn **Alias** on.
5. Route traffic to **Alias to Application and Classic Load Balancer**, region **Asia Pacific (Mumbai)**, choose `bmi-alb`.
6. Evaluate target health: off.
7. **Create records**.

---

## Part 2: Server (command line)

EC2, Instances, `bmi-instance`, **Connect**, **Session Manager** tab, **Connect**.

If the Connect button is disabled, wait about 5 minutes. The SSM agent needs the NAT gateway and the IAM role before it registers.

### Phase 0: prepare the server

```bash
sudo -i
export DEBIAN_FRONTEND=noninteractive
curl -sI https://github.com | head -1          # check: HTTP/2 200 (proves the NAT gateway works)
apt-get update -y
apt-get install -y nginx postgresql postgresql-contrib git curl ca-certificates ufw xz-utils openssl
```

If `curl` hangs, fix the private route table: `0.0.0.0/0` must point to the NAT gateway.

### Phase 1: database (PostgreSQL)

```bash
systemctl enable --now postgresql
pg_isready                                      # check: accepting connections

PW=$(openssl rand -hex 16)
echo "$PW"                                      # save it; the next steps need it

sudo -u postgres psql -c "CREATE ROLE bmi_user LOGIN PASSWORD '$PW';"
sudo -u postgres createdb -O bmi_user bmidb
```

Check the login over TCP, the same way the app will connect:

```bash
PGPASSWORD=$PW psql -h 127.0.0.1 -U bmi_user -d bmidb -c '\conninfo'
```

Expected: `You are connected to database "bmidb" as user "bmi_user"`. The tables are created in Phase 2 by the migration.

### Phase 2: backend (Node API)

Install Node 22 and the application code:

```bash
base=https://nodejs.org/dist/latest-v22.x
curl -fsSLo /tmp/SHASUMS256.txt $base/SHASUMS256.txt
file=$(awk '/linux-x64\.tar\.xz$/ {print $2}' /tmp/SHASUMS256.txt)
curl -fsSLo /tmp/node.tar.xz $base/$file
(cd /tmp && grep " ${file}\$" SHASUMS256.txt | sed "s| ${file}| node.tar.xz|" | sha256sum -c -)
tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 --exclude='*.md' --exclude=LICENSE
node --version && npm --version                 # check: v22.x

id bmiapp 2>/dev/null || useradd --system --home-dir /opt/bmi --shell /usr/sbin/nologin bmiapp
rm -rf /opt/bmi
git clone --depth 1 --branch main https://github.com/sarowar-alam/bmi-three-tier-heroku.git /opt/bmi
cd /opt/bmi/app/backend && npm install --omit=dev --no-audit --no-fund
ls node_modules | head -3                       # check: packages exist
```

Create the environment file:

```bash
install -d -m 0750 -o root -g bmiapp /etc/bmi
cat > /etc/bmi/bmi.env <<EOF
PORT=3000
NODE_ENV=production
DATABASE_URL=postgresql://bmi_user:${PW}@127.0.0.1:5432/bmidb?sslmode=disable
FRONTEND_URL=https://bmi.sarowar.xyz
EOF
chown root:bmiapp /etc/bmi/bmi.env && chmod 0640 /etc/bmi/bmi.env
```

Run the migration and check the table:

```bash
(set -a; . /etc/bmi/bmi.env; set +a; cd /opt/bmi/app/backend && node src/migrate.js)   # check: Running 001_create_measurements.sql
PGPASSWORD=$PW psql -h 127.0.0.1 -U bmi_user -d bmidb -c '\dt'                        # check: measurements table
```

Test the API in the foreground before creating the service:

```bash
(set -a; . /etc/bmi/bmi.env; set +a; cd /opt/bmi/app/backend && timeout 8 node src/server.js &) ; sleep 3
curl -s http://127.0.0.1:3000/health            # check: {"status":"ok"}
curl -s http://127.0.0.1:3000/api/measurements  # check: [] or a JSON list
```

The server log should show `[OK] Database connected`. Then create the systemd service:

```bash
cat > /etc/systemd/system/bmi-app.service <<'EOF'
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
EOF
systemd-analyze verify /etc/systemd/system/bmi-app.service
systemctl daemon-reload && systemctl enable --now bmi-app
systemctl is-active bmi-app                     # check: active
ss -tlnp | grep ':3000'                         # check: listening
curl -s http://127.0.0.1:3000/health
journalctl -u bmi-app -n 20 --no-pager          # use this if it failed
```

### Phase 3: frontend (React build)

```bash
cd /opt/bmi/app/frontend
npm install --include=dev --no-audit --no-fund
npm run build
ls dist/index.html dist/assets                  # check: files exist

mkdir -p /var/www/bmi
cp -a dist/. /var/www/bmi/
chown -R root:root /var/www/bmi
find /var/www/bmi -type d -exec chmod 755 {} +
find /var/www/bmi -type f -exec chmod 644 {} +
sudo -u www-data ls -l /var/www/bmi             # check: www-data can read it
grep -c 'id="root"' /var/www/bmi/index.html     # check: 1
```

### Phase 4: Nginx and firewall

Nginx serves the built frontend and forwards `/api` and `/health` to the app on port 3000.

```bash
rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/sites-available/bmi <<'EOF'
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
EOF
ln -sf /etc/nginx/sites-available/bmi /etc/nginx/sites-enabled/bmi
nginx -t                                        # check: syntax is ok
systemctl enable nginx && systemctl restart nginx
systemctl is-active nginx                       # check: active

ufw default deny incoming && ufw default allow outgoing
ufw allow from 10.77.0.0/16 to any port 80 proto tcp
ufw --force enable
ufw status                                      # check: 80/tcp ALLOW 10.77.0.0/16
```

The firewall rule must use the VPC CIDR (`10.77.0.0/16`). The ALB reaches the instance from the ALB subnets, so any other source range makes the ALB return 504.

### Final check on the server

```bash
curl -i http://127.0.0.1/health                 # 200 {"status":"ok"}
curl -i http://127.0.0.1/                       # 200 HTML
curl -s http://127.0.0.1/api/measurements
systemctl is-active postgresql bmi-app nginx    # three lines: active
```

### Check from the Console and the browser

- EC2, Target Groups, `bmi-tg`, **Targets** tab: status **healthy** after about 30 seconds (two passing checks at 15 s intervals).
- Open `https://bmi.sarowar.xyz` and submit a measurement.
- From your laptop:

```powershell
curl.exe -i https://bmi.sarowar.xyz/health
curl.exe -i https://bmi.sarowar.xyz/
```

### Quick fault map

| Symptom | Check |
|---------|-------|
| 504 Gateway Time-out | `ufw status` (needs `10.77.0.0/16`), then the `bmi-ec2-sg` rule from `bmi-alb-sg` |
| 502 Bad Gateway | `systemctl status bmi-app nginx`, `ss -tlnp \| grep -E ':80\|:3000'`, `nginx -t` |
| 500 on `/` | `tail /var/log/nginx/error.log`, permissions on `/var/www/bmi` |
| API errors | `journalctl -u bmi-app -n 50`, `/etc/bmi/bmi.env`, `pg_isready` |
| Site does not load | Route 53 record must be an alias A record to `bmi-alb` (`nslookup bmi.sarowar.xyz`) |

---

## Part 3: Cleanup (Console)

Resources created by hand carry no `ManagedBy=aws-ec2-deployment` tag, so `destroy.ps1` does not remove them. Delete them in this order:

1. Route 53: delete the `bmi` A record.
2. EC2, Load Balancers: delete `bmi-alb`.
3. EC2, Target Groups: delete `bmi-tg`.
4. EC2, Instances: terminate `bmi-instance`.
5. EC2, Security Groups: delete `bmi-ec2-sg`, then `bmi-alb-sg`.
6. IAM: delete the role `bmi-ec2-role`.
7. VPC, NAT gateways: delete the NAT gateway and wait until it shows `Deleted`. Then EC2, Elastic IPs: release the Elastic IP.
8. VPC, Your VPCs: delete `bmi-vpc`. This also removes its subnets, route tables and Internet Gateway.

Afterwards check Billing or Cost Explorer to confirm that no NAT gateway, ALB or Elastic IP is still running.
