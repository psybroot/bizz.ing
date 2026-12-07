#!/bin/sh
# bizz.tunnel: connect this unit to Cloudflare (remotely-managed tunnel) and serve its home page.
#   sudo sh bizz.tunnel.sh --install <unit> <home host> <pbx host> <erp host or ->
# The tunnel token is read from /etc/bizz/tunnel.token (written by tofu). Safe to re-run.
# Routing (set in Cloudflare by tofu): home host -> 127.0.0.1:8090 (this page), pbx host -> :80 (FreePBX),
# erp host -> :8080 (ERPNext). Nothing listens on the internet: cloudflared only connects outbound.
set -eu
[ "${1:-}" = --install ] && [ $# -ge 4 ] || { sed -n '2,4p' "$0"; exit 2; }
UNIT=$2; HOME_HOST=$3; PBX_HOST=$4; ERP_HOST=${5:--}
[ -s /etc/bizz/tunnel.token ] || { echo "No /etc/bizz/tunnel.token"; exit 1; }
export DEBIAN_FRONTEND=noninteractive

# cloudflared from Cloudflare's apt repository
if ! command -v cloudflared >/dev/null; then
	install -d -m 755 /usr/share/keyrings
	curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
	echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
		> /etc/apt/sources.list.d/cloudflared.list
	apt-get update -qq
	apt-get install -y cloudflared
fi

# (Re)install the service only when the token changed or it is not running
NEW=$(sha256sum < /etc/bizz/tunnel.token | cut -c1-64)
OLD=$(cat /etc/bizz/tunnel.token.sha 2>/dev/null || true)
if [ "$NEW" != "$OLD" ] || ! systemctl is-active -q cloudflared; then
	cloudflared service uninstall >/dev/null 2>&1 || true
	cloudflared service install "$(cat /etc/bizz/tunnel.token)"
	echo "$NEW" > /etc/bizz/tunnel.token.sha
	chmod 600 /etc/bizz/tunnel.token.sha
fi

# Unit home page on 127.0.0.1:8090 (Apache, which FreePBX already runs)
install -d -m 755 /var/www/bizz
if [ "$ERP_HOST" != - ]; then
	ERP_CARD="<a class=card href=\"https://$ERP_HOST/\"><b>Accounting &amp; business</b><span>ERPNext</span></a>"
else
	ERP_CARD=""
fi
cat > /var/www/bizz/index.html.new <<H
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>$UNIT · bizz.ing</title>
<style>
:root{color-scheme:dark}
body{margin:0;min-height:100vh;display:flex;flex-direction:column;align-items:center;justify-content:center;
background:#0b0f0b;color:#d8f5d0;font:16px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}
h1{font:600 2.2rem ui-monospace,Menlo,monospace;color:#28fe14;margin:0 0 .2rem}
p{margin:0 0 2rem;color:#8fb98a}
.cards{display:flex;gap:1rem;flex-wrap:wrap;justify-content:center}
.card{display:flex;flex-direction:column;gap:.3rem;min-width:220px;padding:1.4rem 1.6rem;border:1px solid #1f3a1c;
border-radius:12px;background:#101810;color:inherit;text-decoration:none}
.card:hover{border-color:#28fe14}
.card b{font-size:1.15rem;color:#fff}.card span{color:#8fb98a;font-size:.9rem}
footer{margin-top:3rem;font-size:.8rem;color:#5d7a59}footer a{color:#5d7a59}
</style></head><body>
<h1>$UNIT</h1><p>$HOME_HOST</p>
<div class=cards>
<a class=card href="https://$PBX_HOST/admin/"><b>Phone system</b><span>FreePBX</span></a>
$ERP_CARD
</div>
<footer>bizz.ing · <a href="https://bizz.ing/source">Source &amp; licences</a></footer>
</body></html>
H
mv -f /var/www/bizz/index.html.new /var/www/bizz/index.html
cp -f /opt/pine/site/source.html /var/www/bizz/source.html 2>/dev/null || true

CONF=/etc/apache2/sites-available/bizz-home.conf
cat > $CONF.new <<'C'
Listen 127.0.0.1:8090
<VirtualHost 127.0.0.1:8090>
	DocumentRoot /var/www/bizz
	<Directory /var/www/bizz>
		Require all granted
		Options -Indexes
	</Directory>
</VirtualHost>
C
if ! cmp -s $CONF.new $CONF; then
	mv -f $CONF.new $CONF
	a2ensite -q bizz-home
	apache2ctl configtest
	systemctl restart apache2
else
	rm -f $CONF.new
fi

# ERPNext: make the links it generates use the public address
if [ "$ERP_HOST" != - ] && [ -d /home/frappe/frappe-bench/sites/erp.local ]; then
	cd /home/frappe/frappe-bench
	sudo -u frappe -H /home/frappe/.local/bin/bench --site erp.local set-config host_name "https://$ERP_HOST" >/dev/null
fi
echo "tunnel: $(systemctl is-active cloudflared); home https://$HOME_HOST  pbx https://$PBX_HOST  erp ${ERP_HOST}"
