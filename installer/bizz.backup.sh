#!/bin/bash
# Nightly backup of a unit: FreePBX (databases + config + voicemail/recordings) and ERPNext (site database + files).
# Writes /var/backups/bizz/<UTC date>/ and keeps the last 3 days on the unit. The operator's machine pulls
# the folder over SSH (user pbxadmin, read-only access through group pbxadmin). Log: /var/log/bizz-backup.log
# Usage (as root): bizz.backup.sh            run a backup now
#                  bizz.backup.sh --install  install the nightly timer (02:30 unit time) and run once
set -euo pipefail
DEST=/var/backups/bizz; KEEP=3; LOG=/var/log/bizz-backup.log
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }

if [ "${1:-}" = --install ]; then
	install -m 755 "$0" /usr/local/sbin/bizz.backup 2>/dev/null || true
	cat > /etc/systemd/system/bizz.backup.service <<'U'
[Unit]
Description=bizz.ing nightly backup (FreePBX, ERPNext)
After=mariadb.service
[Service]
Type=oneshot
Nice=10
IOSchedulingClass=idle
ExecStart=/usr/local/sbin/bizz.backup
U
	cat > /etc/systemd/system/bizz.backup.timer <<'U'
[Unit]
Description=bizz.ing nightly backup
[Timer]
OnCalendar=*-*-* 02:30:00
RandomizedDelaySec=15m
Persistent=true
[Install]
WantedBy=timers.target
U
	systemctl daemon-reload; systemctl enable --now bizz.backup.timer >/dev/null 2>&1
	touch "$LOG"; chgrp adm "$LOG"; chmod 640 "$LOG"
	echo "backup timer installed: $(systemctl show -p NextElapseUSecRealtime --value bizz.backup.timer 2>/dev/null || true)"
	[ -d "$DEST" ] && ls "$DEST" | grep -q . && { echo "backups present: $(ls "$DEST" | tr '\n' ' ')"; exit 0; }
	exec /usr/local/sbin/bizz.backup
fi

exec > >(tee -a "$LOG") 2>&1
D=$(date -u +%Y-%m-%d); OUT=$DEST/$D; TMP=$DEST/.work-$D
echo "$(date -u +%FT%TZ) backup start $D"
fail() { echo "$(date -u +%FT%TZ) backup FAILED: $*"; rm -rf "$TMP"; exit 1; }
trap 'fail "line $LINENO"' ERR
umask 027; rm -rf "$TMP"; mkdir -p "$TMP"

# FreePBX: its databases, then config, sounds, voicemail and recordings
for db in asterisk asteriskcdrdb; do
	mysql -N -e "SHOW DATABASES LIKE '$db'" | grep -q . || continue
	mysqldump --single-transaction --quick --routines --events "$db" | gzip -6 > "$TMP/freepbx-$db.sql.gz"
done
tar -czf "$TMP/freepbx-files.tar.gz" --ignore-failed-read --warning=no-file-changed \
	/etc/freepbx.conf /etc/amportal.conf /etc/asterisk /var/lib/asterisk/agi-bin /var/lib/asterisk/sounds/custom \
	/var/lib/asterisk/moh /var/spool/asterisk/voicemail /var/spool/asterisk/monitor 2>/dev/null || [ $? -eq 1 ]

# ERPNext: bench's own backup (database + public/private files), copied out of the site
BENCH=/home/frappe/frappe-bench
if [ -d "$BENCH/sites/erp.local" ]; then
	S=$(date +%s)
	sudo -u frappe -H bash -c "cd $BENCH && /home/frappe/.local/bin/bench --site erp.local backup --with-files" >/dev/null
	find "$BENCH/sites/erp.local/private/backups" -type f -newermt "@$S" -exec cp {} "$TMP/" \;
	ls "$TMP" | grep -q database || fail "ERPNext backup produced no database file"
	# keep bench's own copies small
	find "$BENCH/sites/erp.local/private/backups" -type f -mtime +2 -delete
fi

# what was built, for restoring onto a fresh unit of the same build
{ echo "unit: $(hostname -s)"; echo "date: $(date -u +%FT%TZ)"; cat /root/unit-record.txt 2>/dev/null || true; } > "$TMP/MANIFEST.txt"
(cd "$TMP" && sha256sum * > SHA256SUMS)

rm -rf "$OUT"; mv "$TMP" "$OUT"
chgrp -R pbxadmin "$DEST"; chmod 750 "$DEST" "$OUT"; chmod 640 "$OUT"/*
ls -1d "$DEST"/20* | head -n -$KEEP | xargs -r rm -rf
trap - ERR
echo "$(date -u +%FT%TZ) backup ok $D $(du -sh "$OUT" | cut -f1)"
