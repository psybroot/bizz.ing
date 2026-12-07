#!/bin/sh
# Stop the installer unless this is a Mac mini 7,1 (create /pine/ANY_MODEL to override)
M=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
[ "$M" = "Macmini7,1" ] && exit 0
[ -f /pine/ANY_MODEL ] && exit 0
logger -t pine "Refusing to install on '$M'"
for t in /dev/tty1 /dev/console; do echo "pine installer: this is '$M', not a Mac mini 7,1. NOT installing. Powering off in 60 s." > $t 2>/dev/null; done
sleep 60; poweroff -f
