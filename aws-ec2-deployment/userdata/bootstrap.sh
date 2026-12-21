#!/bin/bash
# Installs and starts the BMI app (Nginx -> Node -> PostgreSQL) on a fresh Ubuntu instance.
# __REPO_URL__, __REPO_REF__ and __DOMAIN__ are substituted by the deploy script.
set -Eeuo pipefail

MARK=/var/lib/bmi-lab
mkdir -p "$MARK"
exec > >(tee -a /var/log/bmi-lab-bootstrap.log) 2>&1
trap 'echo "bootstrap failed at line $LINENO"; touch "$MARK/bootstrap.failed"' ERR
rm -f "$MARK/bootstrap.failed"

export HOME=/root DEBIAN_FRONTEND=noninteractive
REPO_URL='__REPO_URL__'
REPO_REF='__REPO_REF__'
DOMAIN='__DOMAIN__'
NODE_MAJOR=22

retry() { local n=0; until "$@"; do n=$((n + 1)); [ "$n" -ge 6 ] && return 1; echo "retry $n: $*"; sleep 10; done; }

echo "== packages"
retry apt-get update -y
retry apt-get install -y nginx postgresql postgresql-contrib git curl ca-certificates ufw xz-utils python3 openssl

echo "== node ${NODE_MAJOR}"
base="https://nodejs.org/dist/latest-v${NODE_MAJOR}.x"
retry curl -fsSLo /tmp/SHASUMS256.txt "$base/SHASUMS256.txt"
file=$(awk '/linux-x64\.tar\.xz$/ {print $2}' /tmp/SHASUMS256.txt)
retry curl -fsSLo /tmp/node.tar.xz "$base/$file"
(cd /tmp && grep " ${file}\$" SHASUMS256.txt | sed "s| ${file}| node.tar.xz|" | sha256sum -c -)
tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 --exclude='*.md' --exclude=LICENSE
node --version

echo "== application code"
id bmiapp >/dev/null 2>&1 || useradd --system --home-dir /opt/bmi --shell /usr/sbin/nologin bmiapp
rm -rf /opt/bmi
retry git clone --depth 1 --branch "$REPO_REF" "$REPO_URL" /opt/bmi
# The lab's own scripts (answers) must not be readable on the server.
rm -rf /opt/bmi/.git /opt/bmi/aws-ec2-deployment
(cd /opt/bmi/app/backend && retry npm install --omit=dev --no-audit --no-fund)
(cd /opt/bmi/app/frontend && retry npm install --include=dev --no-audit --no-fund && npm run build)
mkdir -p /var/www/bmi
cp -a /opt/bmi/app/frontend/dist/. /var/www/bmi/
chown -R root:root /var/www/bmi
find /var/www/bmi -type d -exec chmod 755 {} +
find /var/www/bmi -type f -exec chmod 644 {} +

echo "== database"
systemctl enable --now postgresql
until pg_isready -q; do sleep 2; done
PW=$(openssl rand -hex 16)
sudo -u postgres psql -v ON_ERROR_STOP=1 <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'bmi_user') THEN
    CREATE ROLE bmi_user LOGIN PASSWORD '$PW';
  ELSE
    ALTER ROLE bmi_user PASSWORD '$PW';
  END IF;
END \$\$;
SQL
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='bmidb'" | grep -q 1 \
  || sudo -u postgres createdb -O bmi_user bmidb

install -d -m 0750 -o root -g bmiapp /etc/bmi
cat > /etc/bmi/bmi.env <<EOF
PORT=3000
NODE_ENV=production
DATABASE_URL=postgresql://bmi_user:${PW}@127.0.0.1:5432/bmidb?sslmode=disable
FRONTEND_URL=https://${DOMAIN}
EOF
chown root:bmiapp /etc/bmi/bmi.env
chmod 0640 /etc/bmi/bmi.env
(set -a; . /etc/bmi/bmi.env; set +a; cd /opt/bmi/app/backend && node src/migrate.js)

echo "== systemd service"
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
systemctl daemon-reload
systemctl enable --now bmi-app

echo "== nginx"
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
nginx -t
systemctl enable nginx
systemctl restart nginx

echo "== firewall"
ufw default deny incoming
ufw default allow outgoing
ufw allow 80/tcp
ufw --force enable

echo "== self-test"
for i in $(seq 1 20); do curl -fsS http://127.0.0.1/health >/dev/null 2>&1 && break; sleep 3; done
curl -fsS http://127.0.0.1/health
curl -fsS http://127.0.0.1/ | grep -qi 'id="root"'
curl -fsS http://127.0.0.1/api/measurements >/dev/null

touch "$MARK/bootstrap.done"
echo "bootstrap complete"
