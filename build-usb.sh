#!/bin/bash
# Build an appliance install stick (FAT32, MBR) for one unit.
# Usage: bash build-usb.sh <stick root> <unit.env> <secrets env>
#   unit.env    : per-unit settings (see unit.env.example), kept in your private repo
#   secrets env : sets PBXADMIN_HASH (from: openssl passwd -6), kept outside git
# The stick root must already hold debian-12.15.0-amd64-netinst.iso, vmlinuz and initrd.gz (or initrd)
# from Debian's bookworm hd-media installer images.
set -euo pipefail
export COPYFILE_DISABLE=1   # macOS: no ._ resource files
command -v python3 >/dev/null || { echo "python3 is needed (macOS: xcode-select --install)"; exit 1; }
USB=${1:?stick root}; UNIT=${2:?unit.env}; SECRETS=${3:?secrets env file}
SRC=$(cd "$(dirname "$0")" && pwd)
. "$UNIT"; . "$SECRETS"
for v in HOSTNAME DOMAIN IP NETMASK GATEWAY DNS TIMEZONE PBXADMIN_HASH; do
	[ -n "${!v:-}" ] || { echo "$v is not set"; exit 1; }
done
ISO=debian-12.15.0-amd64-netinst.iso
SUM=cd4462c06aa8892e692c0c4b9c17802f38c8ab8690e85cbfb5ccaa5956e9af17
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
INITRD=initrd.gz; [ -f "$USB/initrd.gz" ] || INITRD=initrd   # Safari may unpack it to "initrd"
# Safety: only ever write to a mounted volume named BIZZ (checked on macOS with diskutil)
[ "$(basename "$USB")" = BIZZ ] || { echo "Refusing: $USB is not a volume named BIZZ"; exit 1; }
if command -v diskutil >/dev/null; then
	INFO=$(diskutil info "$USB" 2>/dev/null) || { echo "Refusing: $USB is not a mounted volume"; exit 1; }
	echo "$INFO" | grep -Eq '^ *Volume Name: +BIZZ$' || { echo "Refusing: the volume at $USB is not labelled BIZZ"; exit 1; }
	echo "$INFO" | grep -Eq '^ *Mount Point: +'"$USB"'$' || { echo "Refusing: $USB is not a mount point"; exit 1; }
	echo "$INFO" | grep -Eq '^ *(Device Location: +External|Removable Media: +(Removable|Yes))' || { echo "Refusing: $USB is not an external/removable disk"; exit 1; }
fi
for f in "$ISO" vmlinuz "$INITRD"; do [ -f "$USB/$f" ] || { echo "Missing $USB/$f"; exit 1; }; done

echo "== Checking ISO checksum"
# sha256sum on Linux, shasum on macOS
if command -v sha256sum >/dev/null; then echo "$SUM  $USB/$ISO" | sha256sum -c -; else echo "$SUM  $USB/$ISO" | shasum -a 256 -c -; fi
file "$USB/vmlinuz" "$USB/$INITRD" || true

echo "== Extracting EFI boot files from the ISO"
python3 -I "$SRC/iso_extract.py" "$USB/$ISO" "$WORK/iso" EFI boot/grub .disk

echo "== Making the preseed for $HOSTNAME"
mkdir -p "$WORK/add/pine"
cp "$SRC"/installer/*.sh "$SRC"/installer/*.service "$WORK/add/pine/"
cp "$UNIT" "$WORK/add/pine/unit.env"
cp -r "$SRC/site" "$SRC/tools" "$SRC/NOTICE" "$WORK/add/pine/"
(cd "$SRC" && COPYFILE_DISABLE=1 tar --exclude=.git --exclude=._* --exclude=.DS_Store -czf "$WORK/add/pine/pub-src.tar.gz" .)
python3 -I - "$SRC/installer/preseed.template.cfg" "$WORK/add/preseed.cfg" <<PY
import sys
src, dst = sys.argv[1:]
s = open(src).read()
for k, v in {"__HOSTNAME__": "$HOSTNAME", "__DOMAIN__": "$DOMAIN", "__IP__": "$IP", "__NETMASK__": "$NETMASK",
             "__GATEWAY__": "$GATEWAY", "__DNS__": "$DNS", "__TIMEZONE__": "$TIMEZONE",
             "__PBXADMIN_HASH__": r'''$PBXADMIN_HASH'''}.items():
    s = s.replace(k, v)
assert "__" not in s.replace("__PLACEHOLDER_OK__", ""), "unfilled placeholder"
open(dst, "w").write(s)
PY
cp "$WORK/add/preseed.cfg" "$WORK/add/pine/preseed.cfg"
(cd "$WORK/add" && find . | cpio -o -H newc --quiet | gzip -9) > "$WORK/extra.gz"

echo "== Writing to the stick"
mkdir -p "$USB/pine-boot" "$USB/pine"
cat "$USB/$INITRD" "$WORK/extra.gz" > "$USB/pine-boot/initrd.gz"
cp "$USB/vmlinuz" "$USB/pine-boot/vmlinuz"
cp -R "$WORK/iso/EFI" "$WORK/iso/boot" "$WORK/iso/.disk" "$USB/" 2>/dev/null || true
cp "$SRC/grub.cfg" "$USB/boot/grub/grub.cfg.new" && mv -f "$USB/boot/grub/grub.cfg.new" "$USB/boot/grub/grub.cfg"
cp -r "$WORK"/add/pine/* "$USB/pine/"
sync
echo "== Done: stick for $HOSTNAME ($IP)"
