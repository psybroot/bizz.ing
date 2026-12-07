#!/bin/bash
# First boot on the installed Debian 12: Mac mini fixes, FreePBX 17, firewall, hardening.
# Runs once from pine-firstboot.service. Log: /var/log/pine-firstboot.log
set -uo pipefail
exec > >(tee -a /var/log/pine-firstboot.log) 2>&1
. /opt/pine/unit.env
step() { echo; echo "==> [pine] $*"; echo "[pine] $*" > /dev/tty1 2>/dev/null || true; }
export DEBIAN_FRONTEND=noninteractive

step "Mac mini fixes"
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
cat > /etc/modprobe.d/pine-blacklist.conf <<'U'
blacklist b43
blacklist bcma
blacklist ssb
blacklist brcmsmac
blacklist wl
blacklist btusb
blacklist bluetooth
U
printf 'applesmc\ncoretemp\n' > /etc/modules-load.d/pine-sensors.conf
modprobe applesmc 2>/dev/null; modprobe coretemp 2>/dev/null
update-initramfs -u

step "Waiting for internet"
for i in $(seq 1 90); do curl -fsS -o /dev/null https://deb.debian.org/ && break; sleep 5; done

step "Installing FreePBX 17 (30-60 minutes, do not power off)"
# Sangoma's --opensourceonly aborts the whole install if any single commercial module fails to
# remove (seen on pine, 2026-12-07). So run the full install, then remove commercial modules ourselves.
OSS=no; case " $FREEPBX_FLAGS " in *" --opensourceonly "*) OSS=yes ;; esac
SNG_FLAGS=$(echo " $FREEPBX_FLAGS " | sed 's/ --opensourceonly / /g')
if [ -f /var/lib/pine/freepbx-installed ]; then
	echo "FreePBX install already completed earlier, skipping"
else
	cd /tmp
	if curl -fsSL -o sng_freepbx_debian_install.sh \
		https://github.com/FreePBX/sng_freepbx_debian_install/raw/master/sng_freepbx_debian_install.sh; then
		cp sng_freepbx_debian_install.sh /opt/pine/sng_freepbx_debian_install.downloaded.sh
	else
		echo "Download failed, using the copy from the USB stick"
		cp /opt/pine/sng_freepbx_debian_install.sh .
		SNG_FLAGS="$SNG_FLAGS --skipversion"
	fi
	if ! bash sng_freepbx_debian_install.sh $SNG_FLAGS; then
		step "FreePBX install FAILED - see /var/log/pbx/ and /var/log/pine-firstboot.log. Re-run: systemctl restart pine-firstboot"
		exit 1
	fi
	mkdir -p /var/lib/pine && touch /var/lib/pine/freepbx-installed
fi

if [ "$OSS" = yes ]; then
	step "Removing Sangoma commercial modules (open-source only build)"
	for pass in 1 2 3 4; do
		mods=$(fwconsole ma list 2>/dev/null | awk '/Commercial/ {print $2}')
		[ -z "$mods" ] && break
		echo "pass $pass: $mods"
		for m in $mods; do fwconsole ma -f remove "$m" || echo "could not remove $m (will retry)"; done
	done
	fwconsole ma -f remove firewall || true
	left=$(fwconsole ma list 2>/dev/null | awk '/Commercial/ {print $2}')
	if [ -n "$left" ]; then
		echo "WARNING: commercial modules still present: $left (ionCube loader kept so they keep working)"
	else
		apt-get purge -y sysadmin17 ioncube-loader-82 || true
	fi
	fwconsole reload || true
	fwconsole restart || true
	systemctl restart apache2 || true
fi

step "Squid caching proxy (LAN only, port 3128)"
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
systemctl stop squid; squid -z -N 2>/dev/null || true
systemctl enable --now squid

step "Firewall"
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
ip6tables -P INPUT DROP; ip6tables -A INPUT -i lo -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A INPUT -p ipv6-icmp -j ACCEPT
netfilter-persistent save

step "fail2ban jails"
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

step "SSH hardening"
mkdir -p /etc/ssh/sshd_config.d
{ echo "PermitRootLogin no"; echo "AllowUsers pbxadmin"; } > /etc/ssh/sshd_config.d/10-pine.conf
if [ -n "$ADMIN_SSH_KEY" ]; then
	install -d -m 700 -o pbxadmin -g pbxadmin /home/pbxadmin/.ssh
	echo "$ADMIN_SSH_KEY" >> /home/pbxadmin/.ssh/authorized_keys
	chown pbxadmin:pbxadmin /home/pbxadmin/.ssh/authorized_keys; chmod 600 /home/pbxadmin/.ssh/authorized_keys
	echo "PasswordAuthentication no" >> /etc/ssh/sshd_config.d/10-pine.conf
fi
systemctl restart ssh

step "Automatic security updates (Debian packages only)"
apt-get install -y unattended-upgrades >/dev/null
echo 'APT::Periodic::Update-Package-Lists "1"; APT::Periodic::Unattended-Upgrade "1";' > /etc/apt/apt.conf.d/20auto-upgrades

step "ERPNext 15 (accounting/ERP) - needs 8 GB RAM"
MEM_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
ERP_NOTE=""
if [ "${INSTALL_ERPNEXT:-yes}" != yes ]; then
	ERP_NOTE="ERPNext: skipped (INSTALL_ERPNEXT=no)"
elif [ "$MEM_KB" -lt 7500000 ]; then
	ERP_NOTE="ERPNext: SKIPPED - only $((MEM_KB/1024)) MB RAM, needs 8 GB"
else
	if bash /opt/pine/erpnext-install.sh; then
		ERP_NOTE="ERPNext: http://$(hostname -I | awk '{print $1}'):8080  (logins in /root/erpnext-credentials.txt)"
	else
		ERP_NOTE="ERPNext: install FAILED - see /var/log/pine-erpnext.log. Re-run: bash /opt/pine/erpnext-install.sh"
	fi
fi
echo "$ERP_NOTE"

step "Unit record"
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
	echo "$ERP_NOTE"
	echo "Squid:    $(hostname -I | awk '{print $1}'):3128 (LAN only)"
} > /root/unit-record.txt
mkdir -p /var/lib/pine && touch /var/lib/pine/provisioned
systemctl disable pine-firstboot.service
step "Collecting GPL source code onto the unit (runs in the background, 1-2 hours)"
systemd-run --unit=bizzing-sources --description="Collect GPL sources" /bin/bash /opt/pine/collect-sources.sh || true

step "DONE. Open http://$(hostname -I | awk '{print $1}') in a browser to create the FreePBX admin account."
