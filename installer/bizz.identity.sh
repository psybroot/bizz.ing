#!/bin/bash
# bizz.identity: workload identity and secrets on the unit, with no shared passwords.
#
#   SPIRE server + agent    trust domain <unit>.<domain>; issues short-lived SPIFFE IDs (SVIDs) to local
#                           programs, recognised by the Linux user they run as (unix workload attestor)
#   SPIRE OIDC provider     publishes the JWT signing keys on 127.0.0.1:8098 (loopback only)
#   OpenBao                 secrets store on a unix socket (/run/openbao/openbao.sock), unsealed at boot
#                           with a static key; programs log in with a JWT-SVID, never with a password
#
# Usage (root):
#   bizz.identity.sh --install [unit] [domain]   install or update everything (idempotent; tofu re-runs it)
#   bizz.identity.sh --db                        let OpenBao manage MariaDB accounts (needs MariaDB)
#   bizz.identity.sh --status                    show services, identities and OpenBao state
#   bizz.identity.sh --bundle                    refresh the agent's bootstrap bundle (used by spire-agent.service)
#
# Identities (spiffe://<unit>.<domain>/w/<name>) and what they may read in OpenBao (mount "bizz"):
#   admin        any root process          everything (configures OpenBao; root on the box is the owner)
#   cloudflared  user cloudflared          bizz/cloudflared/*  (tunnel token)
#   otel         user otelcol-contrib      bizz/otel/*         (monitoring gateway token)
# Programs use them through bizz.secret (installed as /usr/local/bin/bizz.secret).
#
# Files that must stay secret (all root/service-user only, none of them passwords):
#   /etc/openbao/unseal.key       OpenBao static seal key (no TPM on this Mac mini); a copy is kept on pingala
#   /etc/spire/node/agent.key     node attestation key (x509pop); the CA key that signed it is destroyed
#   /var/lib/spire/server/keys.json  SPIRE's signing keys
#   /root/bao-recovery.key        OpenBao recovery key, only until tofu moves it to pingala
set -euo pipefail
SPIRE_V=1.16.0
SPIRE_SHA=7bcf5e167151a1fc58293768462b44e155ba8784214582aefa6adf18c633d1d5
SPIRE_X_SHA=b2ee7828549e46a333c5ba83541457214d1f6d886000168231aed086236137d5
BAO_V=2.7.3
BAO_SHA=0800c71469c1d7a5d5c9fb37ce0e441cad97d9fe122dab70391c8371e290b935

SRV_SOCK=/run/spire-server/private/api.sock
AGENT_SOCK=/run/spire-agent/public/api.sock
export BAO_ADDR=unix:///run/openbao/openbao.sock
OIDC=127.0.0.1:8098
LIB=/usr/local/lib/bizz
SELF=$(readlink -f "$0"); HERE=$(dirname "$SELF")
[ "$HERE" = /usr/local/sbin ] && HERE=/opt/pine
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }
[ -f /opt/pine/unit.env ] && . /opt/pine/unit.env
MODE=${1:-}
UNIT=$(echo "${2:-${UNIT_NAME:-$(hostname -s)}}" | tr 'A-Z' 'a-z')
DOM=$(echo "${3:-${DOMAIN:-local}}" | tr 'A-Z' 'a-z')
TD="$UNIT.$DOM"
AGENT_ID="spiffe://$TD/spire/agent/x509pop/$UNIT"
say() { echo "identity: $*"; }
wait_for() { local what=$1; shift; for _ in $(seq 1 60); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; say "$what did not come up"; return 1; }

fetch() { # url sha256 output
	curl -fsSL --retry 3 -o "$3" "$1"
	echo "$2  $3" | sha256sum -c --quiet - || { say "SHA256 mismatch for $1"; return 1; }
}

install_binaries() {
	export DEBIAN_FRONTEND=noninteractive
	command -v jq >/dev/null || apt-get install -y -q jq >/dev/null
	install -d -m 755 $LIB
	local T; T=$(mktemp -d)
	if [ "$(cat $LIB/spire.version 2>/dev/null)" != "$SPIRE_V" ]; then
		local U=https://github.com/spiffe/spire/releases/download/v$SPIRE_V
		fetch "$U/spire-$SPIRE_V-linux-amd64-musl.tar.gz" $SPIRE_SHA "$T/spire.tgz"
		fetch "$U/spire-extras-$SPIRE_V-linux-amd64-musl.tar.gz" $SPIRE_X_SHA "$T/extras.tgz"
		tar -xzf "$T/spire.tgz" -C "$T"; tar -xzf "$T/extras.tgz" -C "$T"
		install -m 755 "$T/spire-$SPIRE_V/bin/spire-server" "$T/spire-$SPIRE_V/bin/spire-agent" /usr/local/bin/
		install -m 755 "$T/spire-extras-$SPIRE_V/bin/oidc-discovery-provider" /usr/local/bin/spire-oidc
		echo $SPIRE_V > $LIB/spire.version
		say "SPIRE $SPIRE_V installed"
	fi
	if [ "$(dpkg-query -W -f='${Version}' openbao 2>/dev/null || true)" != "$BAO_V" ]; then
		fetch "https://github.com/openbao/openbao/releases/download/v$BAO_V/openbao_${BAO_V}_linux_amd64.deb" $BAO_SHA "$T/openbao.deb"
		apt-get install -y -q -o Dpkg::Options::=--force-confold "$T/openbao.deb" >/dev/null
		say "OpenBao $BAO_V installed"
	fi
	rm -rf "$T"
}

accounts() {
	getent group bizzsec >/dev/null || addgroup --system bizzsec >/dev/null
	id spire >/dev/null 2>&1 || adduser --system --group --home /var/lib/spire spire >/dev/null
	id cloudflared >/dev/null 2>&1 || adduser --system --group --home /nonexistent --no-create-home cloudflared >/dev/null
	usermod -aG bizzsec openbao; usermod -aG bizzsec cloudflared
	id otelcol-contrib >/dev/null 2>&1 && usermod -aG bizzsec otelcol-contrib
	install -d -o spire -g spire -m 700 /var/lib/spire /var/lib/spire/server
	install -d -m 700 /var/lib/spire/agent
	install -d -m 755 /etc/spire /etc/spire/node
	true
}

# Node attestation without a TPM: a node certificate signed by a throw-away CA. The agent proves it holds
# the key (x509pop) and can re-attest after any length of power-off, unlike a one-time join token.
node_cert() {
	local N=/etc/spire/node T
	[ -s $N/agent.crt ] && [ -s $N/agent.key ] && [ -s $N/node-ca.crt ] && return 0
	T=$(mktemp -d)
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
		-subj "/O=bizz.ing/CN=$UNIT node CA" -keyout "$T/ca.key" -out $N/node-ca.crt \
		-addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
	(umask 077; openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/O=bizz.ing/CN=$UNIT" \
		-keyout $N/agent.key -out "$T/agent.csr" 2>/dev/null)
	printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=clientAuth\n' > "$T/ext"
	openssl x509 -req -in "$T/agent.csr" -CA $N/node-ca.crt -CAkey "$T/ca.key" -set_serial "0x$(openssl rand -hex 8)" \
		-days 3650 -extfile "$T/ext" -out $N/agent.crt 2>/dev/null
	shred -u "$T/ca.key"; rm -rf "$T"
	chmod 600 $N/agent.key; chmod 644 $N/agent.crt $N/node-ca.crt
	say "node certificate made for $UNIT (CA key destroyed)"
}

write_if_changed() { # file mode owner: content on stdin; prints "changed" when it changed
	local f=$1 m=$2 o=$3; cat > "$f.new"
	if cmp -s "$f.new" "$f"; then rm -f "$f.new"; else chown "$o" "$f.new"; chmod "$m" "$f.new"; mv -f "$f.new" "$f"; echo changed; fi
}

configs() {
	local c=""
	c+=$(write_if_changed /etc/spire/server.conf 644 root:root <<C
server {
  bind_address          = "127.0.0.1"
  bind_port             = "8081"
  socket_path           = "$SRV_SOCK"
  trust_domain          = "$TD"
  data_dir              = "/var/lib/spire/server"
  log_level             = "WARN"
  # long-lived CA: the agent on this box always sees the next CA well before it is used
  ca_ttl                = "8760h"
  default_x509_svid_ttl = "1h"
  default_jwt_svid_ttl  = "5m"
}
plugins {
  DataStore "sql" {
    plugin_data {
      database_type     = "sqlite3"
      connection_string = "/var/lib/spire/server/datastore.sqlite3"
    }
  }
  KeyManager "disk" {
    plugin_data { keys_path = "/var/lib/spire/server/keys.json" }
  }
  NodeAttestor "x509pop" {
    plugin_data {
      ca_bundle_path      = "/etc/spire/node/node-ca.crt"
      agent_path_template = "/x509pop/{{ .Subject.CommonName }}"
    }
  }
}
C
)
	c+=$(write_if_changed /etc/spire/agent.conf 644 root:root <<C
agent {
  data_dir          = "/var/lib/spire/agent"
  log_level         = "WARN"
  server_address    = "127.0.0.1"
  server_port       = "8081"
  socket_path       = "$AGENT_SOCK"
  trust_bundle_path = "/etc/spire/server-bundle.pem"
  trust_domain      = "$TD"
}
plugins {
  NodeAttestor "x509pop" {
    plugin_data {
      private_key_path = "/etc/spire/node/agent.key"
      certificate_path = "/etc/spire/node/agent.crt"
    }
  }
  KeyManager "disk" {
    plugin_data { directory = "/var/lib/spire/agent" }
  }
  WorkloadAttestor "unix" {
    plugin_data {}
  }
}
C
)
	c+=$(write_if_changed /etc/spire/oidc.conf 644 root:root <<C
log_level             = "WARN"
domains               = ["127.0.0.1", "localhost"]
insecure_addr         = "$OIDC"
allow_insecure_scheme = true
set_key_use           = true
server_api {
  address = "unix://$SRV_SOCK"
}
C
)
	install -d -m 755 /etc/bizz
	c+=$(write_if_changed /etc/bizz/openbao.hcl 644 root:root <<'C'
# OpenBao for bizz.ing (written by bizz.identity.sh). No TCP listener: unix socket only.
ui = false
storage "pebbledb" {
  path = "/var/lib/openbao/data"
}
listener "unix" {
  address      = "/run/openbao/openbao.sock"
  socket_mode  = "0660"
  socket_group = "bizzsec"
}
seal "static" {
  current_key_id = "bizz-1"
  current_key    = "file:///etc/openbao/unseal.key"
}
C
)
	if [ ! -s /etc/openbao/unseal.key ]; then
		install -d -o openbao -g openbao -m 750 /etc/openbao
		(umask 077; openssl rand -out /etc/openbao/unseal.key 32)
		chown openbao:openbao /etc/openbao/unseal.key; chmod 400 /etc/openbao/unseal.key
		say "OpenBao unseal key made"
	fi

	c+=$(write_if_changed /etc/systemd/system/spire-server.service 644 root:root <<C
[Unit]
Description=SPIRE server (workload identity, trust domain $TD)
After=network.target
[Service]
User=spire
Group=spire
RuntimeDirectory=spire-server spire-server/private
RuntimeDirectoryMode=0750
ExecStart=/usr/local/bin/spire-server run -config /etc/spire/server.conf
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/spire/server
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
C
)
	# The agent runs as root: the unix attestor reads /proc of the calling program.
	c+=$(write_if_changed /etc/systemd/system/spire-agent.service 644 root:root <<C
[Unit]
Description=SPIRE agent (Workload API on $AGENT_SOCK)
After=spire-server.service
Wants=spire-server.service
[Service]
RuntimeDirectory=spire-agent spire-agent/public
RuntimeDirectoryMode=0755
ExecStartPre=/usr/local/sbin/bizz.identity --bundle
ExecStart=/usr/local/bin/spire-agent run -config /etc/spire/agent.conf
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
C
)
	c+=$(write_if_changed /etc/systemd/system/spire-oidc.service 644 root:root <<C
[Unit]
Description=SPIRE OIDC discovery provider (JWT-SVID keys for OpenBao, $OIDC)
After=spire-server.service
Wants=spire-server.service
[Service]
User=spire
Group=spire
ExecStart=/usr/local/bin/spire-oidc -config /etc/spire/oidc.conf
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
C
)
	install -d -m 755 /etc/systemd/system/openbao.service.d
	c+=$(write_if_changed /etc/systemd/system/openbao.service.d/bizz.conf 644 root:root <<'C'
[Unit]
ConditionFileNotEmpty=
ConditionFileNotEmpty=/etc/bizz/openbao.hcl
[Service]
EnvironmentFile=
RuntimeDirectory=openbao
RuntimeDirectoryMode=0755
StateDirectory=openbao
StateDirectoryMode=0700
ExecStart=
ExecStart=/usr/bin/bao server -config=/etc/bizz/openbao.hcl
# OpenBao does not always apply socket_group/socket_mode (seen on pine: openbao:openbao 0755), so set them here
ExecStartPost=+/bin/sh -c 'for i in $(seq 1 30); do [ -S /run/openbao/openbao.sock ] && break; sleep 1; done; chgrp bizzsec /run/openbao/openbao.sock && chmod 660 /run/openbao/openbao.sock'
C
)
	install -d -o openbao -g openbao -m 700 /var/lib/openbao
	[ "$SELF" = /usr/local/sbin/bizz.identity ] || install -m 755 "$SELF" /usr/local/sbin/bizz.identity
	if [ -f "$HERE/bizz.secret.sh" ]; then install -m 755 "$HERE/bizz.secret.sh" /usr/local/bin/bizz.secret
	elif [ ! -x /usr/local/bin/bizz.secret ]; then say "bizz.secret.sh missing next to this script"; return 1; fi
	systemctl daemon-reload
	[ -n "$c" ] && echo changed || true
}

bundle() {
	wait_for "SPIRE server" /usr/local/bin/spire-server healthcheck -socketPath $SRV_SOCK
	/usr/local/bin/spire-server bundle show -socketPath $SRV_SOCK > /etc/spire/server-bundle.pem.new
	mv -f /etc/spire/server-bundle.pem.new /etc/spire/server-bundle.pem
}

entry() { # name selector...
	local name=$1; shift; local id="spiffe://$TD/w/$name" args=()
	/usr/local/bin/spire-server entry show -socketPath $SRV_SOCK -spiffeID "$id" | grep -q "Entry ID" && return 0
	for s in "$@"; do args+=(-selector "$s"); done
	/usr/local/bin/spire-server entry create -socketPath $SRV_SOCK -parentID "$AGENT_ID" -spiffeID "$id" "${args[@]}" >/dev/null
	say "registered $id ($*)"
}

spire_up() {
	local changed=$1
	systemctl enable -q spire-server spire-agent spire-oidc
	if [ -n "$changed" ]; then systemctl restart spire-server; else systemctl start spire-server; fi
	bundle
	entry admin unix:uid:0
	entry cloudflared unix:user:cloudflared
	entry otel unix:user:otelcol-contrib
	if [ -n "$changed" ]; then systemctl restart spire-agent spire-oidc; else systemctl start spire-agent spire-oidc; fi
	wait_for "SPIRE agent" /usr/local/bin/spire-agent healthcheck -socketPath $AGENT_SOCK
	wait_for "SPIRE OIDC provider" curl -fsS "http://$OIDC/keys"
}

policy() { printf '%s\n' "$2" | bao policy write "$1" - >/dev/null; }
role() { # name policy ttl
	bao write auth/spiffe/role/"$1" role_type=jwt user_claim=sub bound_audiences=openbao \
		bound_subject="spiffe://$TD/w/$1" token_policies="$2" token_ttl="$3" token_max_ttl="$3" >/dev/null
}

bao_configure() { # needs BAO_TOKEN
	bao secrets list -format=json | jq -e '."bizz/"' >/dev/null || bao secrets enable -path=bizz -version=2 kv >/dev/null
	bao auth list -format=json | jq -e '."spiffe/"' >/dev/null || bao auth enable -path=spiffe jwt >/dev/null
	bao write auth/spiffe/config jwks_url="http://$OIDC/keys" >/dev/null
	policy bizz-admin 'path "*" { capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"] }'
	policy bizz-cloudflared 'path "bizz/data/cloudflared/*" { capabilities = ["read"] }'
	policy bizz-otel 'path "bizz/data/otel/*" { capabilities = ["read"] }'
	role admin bizz-admin 1h        # long enough for the ERPNext site creation it hands DB accounts to
	role cloudflared bizz-cloudflared 5m
	role otel bizz-otel 5m
}

bao_up() {
	local changed=$1 init
	systemctl enable -q openbao
	if [ -n "$changed" ]; then systemctl restart openbao; else systemctl start openbao; fi
	# bao status: 0 = unsealed, 2 = sealed or not initialised, 1 = error
	wait_for "OpenBao" bash -c 'bao status >/dev/null 2>&1; [ $? -ne 1 ]'
	init=$(bao status -format=json 2>/dev/null | jq -r .initialized || true)
	if [ "$init" = false ]; then
		local out; out=$(bao operator init -recovery-shares=1 -recovery-threshold=1 -format=json)
		(umask 077; jq -r '.recovery_keys_b64[0]' <<<"$out" > /root/bao-recovery.key)
		export BAO_TOKEN; BAO_TOKEN=$(jq -r .root_token <<<"$out"); unset out
		wait_for "OpenBao unseal" bao status
		bao_configure
		bao token revoke -self >/dev/null   # no root token is kept anywhere
		unset BAO_TOKEN
		say "OpenBao initialised; root token revoked; recovery key in /root/bao-recovery.key until tofu collects it"
	else
		wait_for "OpenBao unseal" bao status
		export BAO_TOKEN; BAO_TOKEN=$(/usr/local/bin/bizz.secret token)
		bao_configure
		unset BAO_TOKEN
	fi
}

# Secrets earlier builds kept in root files move into OpenBao, then the files are destroyed.
migrate() {
	local f=/root/erpnext-credentials.txt
	if [ -f $f ]; then
		local pw; pw=$(sed -n 's/^ERP_ADMIN_PASS=//p' $f | head -n 1)
		[ -n "$pw" ] && printf '%s' "$pw" | bizz.secret put erpnext/admin password
		command -v mysql >/dev/null && mysql -e "DROP USER IF EXISTS 'frappe_admin'@'localhost'" || true
		shred -u $f; say "ERPNext Administrator password moved into OpenBao; frappe_admin DB user removed"
	fi
	f=/root/erpnext-2fa.txt
	if [ -f $f ]; then
		tr -d '\n' < $f | bizz.secret put erpnext/2fa uri
		shred -u $f; say "ERPNext 2FA key moved into OpenBao"
	fi
	if [ -f /etc/bizz/tunnel.token ]; then
		bizz.secret get cloudflared/tunnel token >/dev/null 2>&1 || tr -d '\r\n' < /etc/bizz/tunnel.token | bizz.secret put cloudflared/tunnel token
		shred -u /etc/bizz/tunnel.token; rm -f /etc/bizz/tunnel.token.sha; say "tunnel token moved into OpenBao"
	fi
}

# OpenBao creates short-lived MariaDB admin accounts on request (ERPNext install only). Its own MariaDB
# login is rotated straight away, so no person or file knows it.
db() {
	command -v mysql >/dev/null && systemctl is-active -q mariadb || { say "MariaDB not running; skipping database engine"; return 0; }
	export BAO_TOKEN; BAO_TOKEN=$(/usr/local/bin/bizz.secret token)
	bao secrets list -format=json | jq -e '."database/"' >/dev/null || bao secrets enable database >/dev/null
	# (Re)done until OpenBao has rotated its own MariaDB password once (marker file); after that nobody knows it.
	local mark=/var/lib/openbao/.bizz-db-rotated
	if [ ! -f $mark ] || ! bao read database/config/mariadb >/dev/null 2>&1; then
		local p; p=$(head -c 48 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 32)
		mysql <<SQL
CREATE USER IF NOT EXISTS 'bao'@'localhost' IDENTIFIED BY '$p';
ALTER USER 'bao'@'localhost' IDENTIFIED BY '$p';
GRANT ALL PRIVILEGES ON *.* TO 'bao'@'localhost' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQL
		printf '%s' "$p" | bao write database/config/mariadb plugin_name=mysql-database-plugin \
			connection_url='{{username}}:{{password}}@unix(/run/mysqld/mysqld.sock)/' \
			root_rotation_statements="ALTER USER '{{username}}'@'localhost' IDENTIFIED BY '{{password}}';" \
			username=bao password=- allowed_roles=frappe-admin >/dev/null
		unset p
		bao write -f database/rotate-root/mariadb >/dev/null
		touch $mark
		say "OpenBao manages MariaDB accounts (its own password rotated, known to nobody)"
	fi
	bao write database/roles/frappe-admin db_name=mariadb default_ttl=1h max_ttl=2h \
		creation_statements="CREATE USER '{{name}}'@'localhost' IDENTIFIED BY '{{password}}'; GRANT ALL PRIVILEGES ON *.* TO '{{name}}'@'localhost' WITH GRANT OPTION;" \
		revocation_statements="DROP USER IF EXISTS '{{name}}'@'localhost';" >/dev/null
	unset BAO_TOKEN
}

status() {
	for s in spire-server spire-agent spire-oidc openbao; do printf '%-13s %s\n' "$s" "$(systemctl is-active $s)"; done
	echo "trust domain: $TD"
	/usr/local/bin/spire-server entry show -socketPath $SRV_SOCK 2>/dev/null | grep -E 'SPIFFE ID|Selector' | sed 's/^/  /' || true
	bao status 2>/dev/null | grep -E 'Sealed|Initialized|Seal Type|Version' | sed 's/^/  /' || true
}

case "$MODE" in
--install)
	install_binaries; accounts; node_cert
	CH=$(configs)
	spire_up "$CH"
	bao_up "$CH"
	migrate
	db
	status ;;
--db) db ;;
--bundle) bundle ;;
--status) status ;;
*) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
