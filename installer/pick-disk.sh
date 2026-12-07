#!/bin/sh
# Pick the first internal, non-removable, non-USB disk as the install target
DISK=""
for d in /sys/block/sd* /sys/block/nvme*n1; do
	[ -e "$d" ] || continue
	[ "$(cat $d/removable 2>/dev/null)" = 0 ] || continue
	readlink -f "$d" | grep -q /usb && continue
	DISK=/dev/${d##*/}; break
done
if [ -z "$DISK" ]; then
	logger -t pine "No internal disk found"; echo "pine installer: no internal disk found" > /dev/tty1; sleep 60; poweroff -f
fi
logger -t pine "Installing to $DISK"
debconf-set partman-auto/disk "$DISK"
debconf-set grub-installer/bootdev "$DISK"
