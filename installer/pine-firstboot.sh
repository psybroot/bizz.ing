#!/bin/bash
# First boot on the installed Debian 12: Mac mini fixes, FreePBX 17, firewall, hardening, ERPNext.
# Runs from pine-firstboot.service. Log: /var/log/pine-firstboot.log
#
# Resumable: each step that succeeds leaves a marker in /var/lib/pine/done/<step> and is skipped
# on the next run. If a step fails, setup stops there; fix the cause, then run: sudo bizz.resume
set -uo pipefail
exec > >(tee -a /var/log/pine-firstboot.log) 2>&1
. /opt/pine/unit.env
export DEBIAN_FRONTEND=noninteractive
STATE=/var/lib/pine; DONE_DIR=$STATE/done
mkdir -p "$DONE_DIR"
say() { echo; echo "==> [pine] $*"; echo "[pine] $*" > /dev/tty1 2>/dev/null || true; }
ip1() { hostname -I | awk '{print $1}'; }

# The resume helper goes in first, so it is there even if a later step fails.
install -m 755 /opt/pine/bizz.resume.sh /usr/local/sbin/bizz.resume 2>/dev/null || true

# Run one step in a subshell with set -e. Skip it if already done; stop setup if it fails.
run_step() {
	local name=$1 title=$2
	if [ -f "$DONE_DIR/$name" ]; then echo "--- [pine] $title: done earlier, skipping"; return 0; fi
	say "$title"
	( set -e; "step_$name" ); local rc=$?
	if [ $rc -ne 0 ]; then
		say "FAILED at step '$name' ($title), exit code $rc. Log: /var/log/pine-firstboot.log"
		say "Fix the cause, then run: sudo bizz.resume   (finished steps are skipped)"
		exit 1
	fi
	date -u +%FT%TZ > "$DONE_DIR/$name"
}

step_mac() {
	# Power on automatically after a power cut
	cat > /etc/systemd/system/mac-autopoweron.service <<'U'
[Unit]
Description=Mac mini: power on after AC loss
[Service]
Type=oneshot
ExecStart=/usr/bin/setpci -s 00:1f.0 0xa4.b=0
[Install]
WantedBy=multi-user.target
U
	systemctl enable --now mac-autopoweron.service
	# Wired only: Broadcom BCM4360 Wi-Fi and Bluetooth off
	printf 'blacklist %s\n' b43 bcma ssb brcmsmac wl btusb bluetooth > /etc/modprobe.d/pine-blacklist.conf
	printf 'applesmc\ncoretemp\n' > /etc/modules-load.d/pine-sensors.conf
	modprobe applesmc 2>/dev/null || true; modprobe coretemp 2>/dev/null || true
	update-initramfs -u
}

step_internet() {
	for i in $(seq 1 90); do curl -fsS -o /dev/null https://deb.debian.org/ && return 0; sleep 5; done
	echo "No internet after 7.5 minutes: check the cable, gateway and DNS in /opt/pine/unit.env"; return 1
}

# Sangoma's --opensourceonly aborts the whole install if any single commercial module fails to
# remove (seen on pine, 2026-12-07). So run the full install, then remove commercial modules ourselves.
OSS=no; case " $FREEPBX_FLAGS " in *" --opensourceonly "*) OSS=yes ;; esac
step_freepbx() {
	# Marker from earlier builds of this script
	if [ -f $STATE/freepbx-installed ]; then echo "FreePBX already installed"; return 0; fi
	local flags; flags=$(echo " $FREEPBX_FLAGS " | sed 's/ --opensourceonly / /g')
	cd /tmp
	if curl -fsSL -o sng_freepbx_debian_install.sh \
		https://github.com/FreePBX/sng_freepbx_debian_install/raw/master/sng_freepbx_debian_install.sh; then
		cp sng_freepbx_debian_install.sh /opt/pine/sng_freepbx_debian_install.downloaded.sh
	else
		echo "Download failed, using the copy from the USB stick"
		cp /opt/pine/sng_freepbx_debian_install.sh .
		flags="$flags --skipversion"
	fi
	bash sng_freepbx_debian_install.sh $flags || { echo "Sangoma installer failed, see /var/log/pbx/"; return 1; }
	touch $STATE/freepbx-installed
}

step_opensource() {
	[ "$OSS" = yes ] || { echo "FREEPBX_FLAGS has no --opensourceonly, keeping commercial modules"; return 0; }
	local mods left
	for pass in 1 2 3 4; do
		mods=$(fwconsole ma list 2>/dev/null | awk '/Commercial/ {print $2}') || true
		[ -z "$mods" ] && break
		echo "pass $pass: $mods"
		for m in $mods; do fwconsole ma -f remove "$m" || echo "could not remove $m (will retry)"; done
	done
	fwconsole ma -f remove firewall || true
	left=$(fwconsole ma list 2>/dev/null | awk '/Commercial/ {print $2}') || true
	if [ -n "$left" ]; then
		echo "WARNING: commercial modules still present: $left (ionCube loader kept so they keep working)"
	else
		apt-get purge -y sysadmin17 ioncube-loader-82 || true
	fi
	fwconsole reload || true
	fwconsole restart || true
	systemctl restart apache2 || true
}

step_squid() {
	apt-get install -y squid >/dev/null
	cat > /etc/squid/conf.d/pine.conf <<U
# pine: caching forward proxy for the LAN only
acl pine_lan src $LAN_CIDR
http_access allow pine_lan
http_access deny all
cache_mem 256 MB
maximum_object_size 512 MB
cache_dir ufs /var/spool/squid 20000 16 256
visible_hostname $(hostname)
U
	# Squid's default config allows only localhost; our conf.d file is read first.
	systemctl stop squid || true; squid -z -N 2>/dev/null || true
	systemctl enable --now squid
}

step_firewall() {
	apt-get install -y iptables-persistent >/dev/null 2>&1 || true
	iptables -F; iptables -X
	iptables -P INPUT DROP; iptables -P FORWARD DROP; iptables -P OUTPUT ACCEPT
	iptables -A INPUT -i lo -j ACCEPT
	iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
	iptables -A INPUT -p icmp -j ACCEPT
	for src in $LAN_CIDR; do
		iptables -A INPUT -s "$src" -p tcp -m multiport --dports 22,80,443,3128,8001,8003,8080 -j ACCEPT
	done
	for src in $LAN_CIDR $TRUNK_IPS; do
		iptables -A INPUT -s "$src" -p udp --dport 5060 -j ACCEPT
		iptables -A INPUT -s "$src" -p tcp -m multiport --dports 5060,5061 -j ACCEPT
	done
	iptables -A INPUT -p udp --dport 10000:20000 -j ACCEPT
	ip6tables -F
	ip6tables -P INPUT DROP; ip6tables -A INPUT -i lo -j ACCEPT
	ip6tables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
	ip6tables -A INPUT -p ipv6-icmp -j ACCEPT
	netfilter-persistent save
}

step_fail2ban() {
	mkdir -p /etc/fail2ban/jail.d
	cat > /etc/fail2ban/jail.d/pine.local <<'U'
[DEFAULT]
bantime = 1d
findtime = 10m
maxretry = 5
ignoreip = 127.0.0.1/8
[sshd]
enabled = true
backend = systemd
[asterisk]
enabled = true
logpath = /var/log/asterisk/full
port = 5060,5061
U
	systemctl restart fail2ban || true
}

step_ssh() {
	mkdir -p /etc/ssh/sshd_config.d
	{ echo "PermitRootLogin no"; echo "AllowUsers pbxadmin"; } > /etc/ssh/sshd_config.d/10-pine.conf
	if [ -n "$ADMIN_SSH_KEY" ]; then
		install -d -m 700 -o pbxadmin -g pbxadmin /home/pbxadmin/.ssh
		grep -qxF "$ADMIN_SSH_KEY" /home/pbxadmin/.ssh/authorized_keys 2>/dev/null ||
			echo "$ADMIN_SSH_KEY" >> /home/pbxadmin/.ssh/authorized_keys
		chown pbxadmin:pbxadmin /home/pbxadmin/.ssh/authorized_keys; chmod 600 /home/pbxadmin/.ssh/authorized_keys
		echo "PasswordAuthentication no" >> /etc/ssh/sshd_config.d/10-pine.conf
	fi
	sshd -t
	systemctl restart ssh
}

step_updates() {
	apt-get install -y unattended-upgrades >/dev/null
	echo 'APT::Periodic::Update-Package-Lists "1"; APT::Periodic::Unattended-Upgrade "1";' > /etc/apt/apt.conf.d/20auto-upgrades
}

MEM_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
step_erpnext() {
	if [ "${INSTALL_ERPNEXT:-yes}" != yes ]; then
		echo "ERPNext: skipped (INSTALL_ERPNEXT=no)" > $STATE/erpnext-note
	elif [ "$MEM_KB" -lt 7500000 ]; then
		echo "ERPNext: SKIPPED - only $((MEM_KB/1024)) MB RAM, needs 8 GB" > $STATE/erpnext-note
	else
		bash /opt/pine/erpnext-install.sh || { echo "ERPNext install failed, see /var/log/pine-erpnext.log"; return 1; }
		echo "ERPNext: http://$(ip1):8080  (logins in /root/erpnext-credentials.txt)" > $STATE/erpnext-note
	fi
	cat $STATE/erpnext-note
}

step_record() {
	{
		echo "Unit:     $UNIT_NAME"
		echo "Built:    $(date -u +%FT%TZ)"
		echo "Model:    $(cat /sys/class/dmi/id/product_name)"
		echo "Serial:   $(cat /sys/class/dmi/id/product_serial)"
		echo "MAC:      $(cat /sys/class/net/$(ip route | awk '/default/{print $5; exit}')/address)"
		echo "Debian:   $(cat /etc/debian_version)"
		echo "Asterisk: $(asterisk -rx 'core show version' 2>/dev/null | head -1)"
		echo "FreePBX:  $(fwconsole -V 2>/dev/null | head -1)"
		echo "RAM:      $((MEM_KB/1024)) MB"
		cat $STATE/erpnext-note 2>/dev/null || true
		echo "Squid:    $(ip1):3128 (LAN only)"
	} > /root/unit-record.txt
}

step_console() {
	# The mini's own screen in fluorescent green on black (like macOS Terminal's Homebrew profile).
	cat > /usr/local/sbin/bizz.console <<'U'
#!/bin/sh
# Linux console: palette green (2) and bright green (A) = #28FE14, then green-on-black as default.
for t in 1 2 3 4 5 6; do
	[ -e /dev/tty$t ] || continue
	printf '\033]P228FE14\033]PA28FE14' > /dev/tty$t
	TERM=linux setterm --foreground green --background black --bold on --store < /dev/tty$t > /dev/tty$t 2>/dev/null || true
done
U
	chmod 755 /usr/local/sbin/bizz.console
	cat > /etc/systemd/system/bizz.console.service <<'U'
[Unit]
Description=Green-on-black console colours
After=systemd-vconsole-setup.service
Before=getty.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bizz.console
[Install]
WantedBy=multi-user.target
U
	systemctl daemon-reload
	systemctl enable --now bizz.console.service
}

STEPS="mac:Mac mini fixes
console:Green console colours
internet:Waiting for internet
freepbx:Installing FreePBX 17 (30-60 minutes, do not power off)
opensource:Removing Sangoma commercial modules (open-source only build)
squid:Squid caching proxy (LAN only, port 3128)
firewall:Firewall
fail2ban:fail2ban jails
ssh:SSH hardening
updates:Automatic security updates (Debian packages only)
erpnext:ERPNext 15 (accounting/ERP) - needs 8 GB RAM
record:Unit record"
echo "$STEPS" > $STATE/steps
say "Setup run started $(date -u +%FT%TZ)"
while IFS=: read -r name title; do run_step "$name" "$title"; done <<< "$STEPS"

touch $STATE/provisioned
systemctl disable pine-firstboot.service
if ! systemctl is-active --quiet bizzing.sources; then
	say "Collecting GPL source code onto the unit (runs in the background, 1-2 hours)"
	systemctl reset-failed bizzing.sources 2>/dev/null || true
	systemd-run --unit=bizzing.sources --description="Collect GPL sources" /bin/bash /opt/pine/collect-sources.sh || true
fi
say "DONE. Open http://$(ip1) in a browser to create the FreePBX admin account."
