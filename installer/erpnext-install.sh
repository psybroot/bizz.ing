#!/bin/bash
# ERPNext 15 on the same Debian 12 box as FreePBX 17.
# - Shares FreePBX's MariaDB 10.11 (own databases, own admin user), FreePBX's NodeSource Node and Debian's Python 3.11.
# - Uses its own Redis instances (bench, ports 11000/13000), not FreePBX's.
# - nginx on port 8080 (FreePBX keeps Apache on 80/443). Gunicorn on 127.0.0.1:8000.
# ERPNext 16 is not used: it needs Python 3.14, Node 24 and MariaDB 11.8, which would disturb FreePBX.
set -euo pipefail
exec > >(tee -a /var/log/pine-erpnext.log) 2>&1
export DEBIAN_FRONTEND=noninteractive
SITE=erp.local
rand() { head -c 48 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c "${1:-20}"; }
CRED=/root/erpnext-credentials.txt
if [ -f "$CRED" ]; then . "$CRED"; else
	DB_ADMIN_PASS=$(rand); ERP_ADMIN_PASS=$(rand 16)
	printf 'DB_ADMIN_PASS=%s\nERP_ADMIN_PASS=%s\n# ERPNext login: Administrator / ERP_ADMIN_PASS at http://<ip>:8080\n' "$DB_ADMIN_PASS" "$ERP_ADMIN_PASS" > "$CRED"
	chmod 600 "$CRED"
fi

echo "== packages"
# Apache (FreePBX) holds port 80, so a fresh nginx would fail to start with its default site and
# break the apt run. Stop services from starting during the install; nginx is started on 8080 later.
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod 755 /usr/sbin/policy-rc.d
trap 'rm -f /usr/sbin/policy-rc.d' EXIT
apt-get install -y git python3-dev python3-venv python3-pip pipx pkg-config libmariadb-dev \
	nginx supervisor redis-server xvfb libfontconfig1 fontconfig cron
# Node: FreePBX 17 installs NodeSource's nodejs. Debian's yarnpkg/npm packages depend on Debian
# node-* packages that conflict with it ("held broken packages", seen on pine 2026-12-07), so yarn
# comes from npm (or corepack) instead. Debian's nodejs is used only if there is no node at all.
command -v node >/dev/null || apt-get install -y nodejs npm
NODE_MAJOR=$(node -p 'process.versions.node.split(".")[0]')
[ "$NODE_MAJOR" -ge 18 ] || { echo "Node $NODE_MAJOR is too old, ERPNext 15 needs Node 18+"; exit 1; }
[ "$(readlink /usr/local/bin/yarn 2>/dev/null)" = /usr/bin/yarnpkg ] && rm -f /usr/local/bin/yarn
if ! command -v yarn >/dev/null; then
	npm install -g yarn || { corepack enable && corepack prepare yarn@1 --activate; }
fi
echo "node $(node -v), yarn $(yarn -v)"
# wkhtmltopdf with patched Qt (PDF headers/footers); fall back to Debian's build
WK=wkhtmltox_0.12.6.1-3.bookworm_amd64.deb
if curl -fsSL -o /tmp/$WK https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/$WK; then
	apt-get install -y /tmp/$WK
else
	apt-get install -y wkhtmltopdf
fi
rm -f /etc/nginx/sites-enabled/default /usr/sbin/policy-rc.d

echo "== MariaDB: utf8mb4 defaults and an admin user for bench"
cat > /etc/mysql/mariadb.conf.d/90-frappe.cnf <<'C'
[mysqld]
character-set-client-handshake = FALSE
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci
[mysql]
default-character-set = utf8mb4
C
systemctl restart mariadb
mysql -e "CREATE USER IF NOT EXISTS 'frappe_admin'@'localhost' IDENTIFIED BY '$DB_ADMIN_PASS'; \
	ALTER USER 'frappe_admin'@'localhost' IDENTIFIED BY '$DB_ADMIN_PASS'; \
	GRANT ALL PRIVILEGES ON *.* TO 'frappe_admin'@'localhost' WITH GRANT OPTION; FLUSH PRIVILEGES;"

echo "== frappe user and bench"
id frappe >/dev/null 2>&1 || adduser --disabled-password --gecos "ERPNext" frappe
chmod 711 /home/frappe
F() { sudo -u frappe -H bash -lc "export PATH=\$HOME/.local/bin:\$PATH; $*"; }
F "pipx install frappe-bench || pipx upgrade frappe-bench"
# Newer bench versions create the Python env with uv (seen 2026-12-07: "No such file or directory: 'uv'")
F "pipx install uv || pipx upgrade uv"
F "cd ~ && [ -d frappe-bench/apps/frappe ] || { rm -rf frappe-bench; bench init --frappe-branch version-15 --python python3 frappe-bench; }"
F "cd ~/frappe-bench && [ -d apps/erpnext ] || bench get-app --branch version-15 erpnext"
# Site creation needs the bench's own Redis (queue 11000, cache 13000); supervisor runs them later.
F "cd ~/frappe-bench && for c in config/redis_queue.conf config/redis_cache.conf; do redis-server \$c --daemonize yes; done; sleep 1"
# A site left half-made by an earlier failed run is dropped and created again.
F "cd ~/frappe-bench && if [ -d sites/$SITE ] && ! bench --site $SITE list-apps 2>/dev/null | grep -q erpnext; then bench drop-site $SITE --force --no-backup --db-root-username frappe_admin --db-root-password '$DB_ADMIN_PASS' || rm -rf sites/$SITE; fi"
F "cd ~/frappe-bench && [ -d sites/$SITE ] || bench new-site $SITE --db-root-username frappe_admin --db-root-password '$DB_ADMIN_PASS' --admin-password '$ERP_ADMIN_PASS' --install-app erpnext"
F "cd ~/frappe-bench && bench use $SITE && bench --site $SITE enable-scheduler && bench --site $SITE set-maintenance-mode off"
F "cd ~/frappe-bench && { yes || true; } | bench set-nginx-port $SITE 8080"

redis-cli -p 11000 shutdown nosave 2>/dev/null || true
redis-cli -p 13000 shutdown nosave 2>/dev/null || true
echo "== production (supervisor + nginx on 8080)"
# bench reloads nginx and supervisor, so both must be running first (the apt install did not start them)
systemctl enable nginx supervisor
rm -f /etc/nginx/sites-enabled/default
systemctl start supervisor
systemctl start nginx
cd /home/frappe/frappe-bench
{ yes || true; } | /home/frappe/.local/bin/bench setup production frappe
ln -sf /home/frappe/frappe-bench/config/nginx.conf /etc/nginx/conf.d/frappe-bench.conf
ln -sf /home/frappe/frappe-bench/config/supervisor.conf /etc/supervisor/conf.d/frappe-bench.conf
# bench's nginx config logs with format "main", which Debian's nginx.conf does not define
if ! grep -rqs "log_format[[:space:]]\+main" /etc/nginx/nginx.conf /etc/nginx/conf.d/; then
	cat > /etc/nginx/conf.d/00-log-format-main.conf <<'N'
log_format main '$remote_addr - $remote_user [$time_local] "$request" $status $body_bytes_sent "$http_referer" "$http_user_agent"';
N
fi
nginx -t
systemctl restart nginx
systemctl start supervisor && sleep 2
supervisorctl reread && supervisorctl update
echo "== ERPNext ready on port 8080"
