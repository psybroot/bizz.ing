#!/bin/bash
# OpenTelemetry Collector on a unit: host health, service checks and selected logs, sent over OTLP/HTTP
# to the operator's collector gateway. Call details and Asterisk logs are NOT sent.
# The gateway token is kept in OpenBao (bizz/otel/gateway, put there by tofu); the collector gets it at start
# through its SPIFFE identity (bizz.secret exec), so it is not in any config file.
# Usage (as root): bizz.otel.sh --install <unit> <gateway host> [version]
#                  bizz.otel.sh --remove
set -euo pipefail
MODE=${1:-}; CONF=/etc/otelcol-contrib
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }
if [ "$MODE" = --remove ]; then
	systemctl disable --now otelcol-contrib 2>/dev/null || true; apt-get purge -y -q otelcol-contrib || true
	echo "monitoring removed"; exit 0
fi
[ "$MODE" = --install ] || { echo "usage: bizz.otel.sh --install <unit> <gateway host> [version] | --remove"; exit 1; }
UNIT=${2:?unit}; GW=${3:?gateway host}; V=${4:-0.166.0}
command -v bizz.secret >/dev/null || { echo "Needs bizz.identity (SPIRE + OpenBao) first"; exit 1; }
bizz.secret get otel/gateway token >/dev/null || { echo "No gateway token in OpenBao (tofu puts it there)"; exit 1; }

if [ "$(dpkg-query -W -f='${Version}' otelcol-contrib 2>/dev/null || true)" != "$V" ]; then
	D=otelcol-contrib_${V}_linux_amd64.deb; U=https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$V
	T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
	curl -fsSL -o "$T/$D" "$U/$D"; WANT=$(curl -fsSL "$U/$D.sha256" | awk '{print $1; exit}')
	[ -n "$WANT" ] && [ "$(sha256sum "$T/$D" | awk '{print $1}')" = "$WANT" ] || { echo "SHA256 check failed for $D"; exit 1; }
	DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$T/$D" >/dev/null
fi

# read access to the logs it ships
usermod -aG adm otelcol-contrib
usermod -aG bizzsec otelcol-contrib
for f in /var/log/pine-firstboot.log /var/log/pine-erpnext.log; do [ -f "$f" ] && chgrp adm "$f" && chmod 640 "$f"; done
install -d -o otelcol-contrib -g otelcol-contrib -m 750 /var/lib/otelcol-contrib/storage

umask 027
cat > $CONF/config.yaml.new <<YAML
# bizz.otel.sh - do not edit by hand (tofu rewrites it)
extensions:
  file_storage:
    directory: /var/lib/otelcol-contrib/storage
receivers:
  hostmetrics:
    collection_interval: 60s
    scrapers:
      cpu: {}
      load: {}
      memory: {}
      paging: {}
      disk: {}
      network: {}
      processes: {}
      filesystem:
        exclude_fs_types: {fs_types: [tmpfs, devtmpfs, overlay, squashfs, proc, sysfs, cgroup2, autofs], match_type: strict}
      process:
        include:
          names: [asterisk, cloudflared, squid, nginx, mariadbd, redis-server, apache2, fail2ban-server, supervisord]
          match_type: strict
        mute_process_name_error: true
        mute_process_exe_error: true
        mute_process_io_error: true
        mute_process_user_error: true
  httpcheck:
    collection_interval: 60s
    targets:
      - {endpoint: http://127.0.0.1/admin/config.php, method: GET}
      - {endpoint: http://127.0.0.1:8090/, method: GET}
$( [ -d /home/frappe/frappe-bench ] && echo "      - {endpoint: http://127.0.0.1:8080/login, method: GET}" || true )
  filelog/setup:
    include: [/var/log/pine-firstboot.log, /var/log/pine-erpnext.log]
    start_at: beginning
    storage: file_storage
    resource: {service.name: bizz-setup}
  filelog/fail2ban:
    include: [/var/log/fail2ban.log]
    start_at: end
    storage: file_storage
    resource: {service.name: fail2ban}
  filelog/updates:
    include: [/var/log/unattended-upgrades/unattended-upgrades.log]
    start_at: beginning
    storage: file_storage
    resource: {service.name: unattended-upgrades}
  filelog/backup:
    include: [/var/log/bizz-backup.log]
    start_at: beginning
    storage: file_storage
    resource: {service.name: bizz-backup}
processors:
  memory_limiter: {check_interval: 2s, limit_mib: 200, spike_limit_mib: 50}
  resourcedetection: {detectors: [system], system: {hostname_sources: [os]}}
  resource:
    attributes:
      - {key: bizz.unit, value: "$UNIT", action: upsert}
      - {key: service.namespace, value: bizz, action: upsert}
  batch: {}
exporters:
  otlp_http:
    endpoint: http://$GW:4318
    headers: {Authorization: "Bearer \${env:BIZZ_OTEL_TOKEN}"}
    sending_queue: {storage: file_storage}
    retry_on_failure: {enabled: true, max_elapsed_time: 0s}
service:
  extensions: [file_storage]
  pipelines:
    metrics:
      receivers: [hostmetrics, httpcheck]
      processors: [memory_limiter, resourcedetection, resource, batch]
      exporters: [otlp_http]
    logs:
      receivers: [filelog/setup, filelog/fail2ban, filelog/updates, filelog/backup]
      processors: [memory_limiter, resourcedetection, resource, batch]
      exporters: [otlp_http]
YAML
grep -v '^OTELCOL_OPTIONS=\|^BIZZ_OTEL_TOKEN=' $CONF/otelcol-contrib.conf 2>/dev/null > $CONF/otelcol-contrib.conf.new || true
printf 'OTELCOL_OPTIONS="--config=%s/config.yaml"\n' "$CONF" >> $CONF/otelcol-contrib.conf.new
chgrp otelcol-contrib $CONF/config.yaml.new $CONF/otelcol-contrib.conf.new
chmod 640 $CONF/config.yaml.new $CONF/otelcol-contrib.conf.new
# token from OpenBao at start, as user otelcol-contrib (SPIFFE ID .../w/otel)
install -d -m 755 /etc/systemd/system/otelcol-contrib.service.d
cat > /etc/systemd/system/otelcol-contrib.service.d/bizz.conf <<'U'
[Unit]
After=spire-agent.service openbao.service
Wants=spire-agent.service openbao.service
[Service]
SupplementaryGroups=bizzsec
ExecStart=
ExecStart=/usr/local/bin/bizz.secret exec otel/gateway token BIZZ_OTEL_TOKEN -- /usr/bin/otelcol-contrib $OTELCOL_OPTIONS
U
systemctl daemon-reload
BIZZ_OTEL_TOKEN=x /usr/bin/otelcol-contrib validate --config=$CONF/config.yaml.new || { echo "collector config invalid"; exit 1; }
mv $CONF/config.yaml.new $CONF/config.yaml; mv $CONF/otelcol-contrib.conf.new $CONF/otelcol-contrib.conf
systemctl enable otelcol-contrib >/dev/null 2>&1; systemctl restart otelcol-contrib; sleep 3
systemctl is-active --quiet otelcol-contrib || { journalctl -u otelcol-contrib -n 30 --no-pager; exit 1; }
if curl -s -o /dev/null -m 5 "http://$GW:4318/"; then R=reachable; else R="NOT reachable yet (data waits in the queue; the SSH tunnel from pingala connects within a minute)"; fi
echo "monitoring: collector running; gateway $GW:4318 $R"
