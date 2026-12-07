#!/bin/bash
# bizz.oss: keep FreePBX open-source only. Removes Sangoma's commercial modules (and the firewall module,
# which needs them; the unit uses its own iptables rules). Safe to re-run; prints what it did.
# Run by first boot and by tofu on every configure, so modules added later (e.g. by activation) go again.
set -uo pipefail
command -v fwconsole >/dev/null || { echo "bizz.oss: FreePBX not installed"; exit 0; }
commercial() { fwconsole ma list 2>/dev/null | awk -F'|' '$5 ~ /Commercial/ && $4 !~ /Not Installed/ {gsub(/ /,"",$2); print $2}'; }
changed=no
for pass in 1 2 3 4 5; do
	mods=$(commercial)
	[ -z "$mods" ] && break
	echo "bizz.oss pass $pass: $(echo $mods)"
	for m in $mods; do
		fwconsole ma -f uninstall "$m" >/dev/null 2>&1 || true
		fwconsole ma -f remove "$m" >/dev/null 2>&1 && changed=yes || echo "  could not remove $m yet"
	done
done
if fwconsole ma list 2>/dev/null | awk -F'|' '{gsub(/ /,"",$2)} $2=="firewall" && $4 !~ /Not Installed/' | grep -q .; then
	fwconsole ma -f remove firewall >/dev/null 2>&1 && changed=yes || true
fi
left=$(commercial)
if [ -n "$left" ]; then
	echo "bizz.oss: WARNING, still present: $(echo $left)"
	exit 1
fi
if dpkg -l sysadmin17 ioncube-loader-82 2>/dev/null | grep -q '^ii'; then
	apt-get purge -y sysadmin17 ioncube-loader-82 >/dev/null 2>&1 && changed=yes || true
fi
if [ "$changed" = yes ]; then
	fwconsole reload >/dev/null 2>&1 || true
	fwconsole restart >/dev/null 2>&1 || true
	systemctl restart apache2 || true
	echo "bizz.oss: commercial modules removed"
else
	echo "bizz.oss: already open-source only"
fi
