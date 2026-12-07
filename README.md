# Mac mini phone + business appliance installer

Unattended installer that turns an Intel Mac mini (Late 2014, Macmini7,1) into an appliance running
Debian 12, FreePBX 17 (Asterisk 22, open-source modules only), a LAN-only Squid proxy and, on 8 GB+ units, ERPNext 15.

## What it does
- Boot menu with a 30-second countdown; refuses to install on anything but a Mac mini 7,1.
- Debian installer preseeded from a per-unit file; installs to the internal disk only (never USB).
- First boot: Mac fixes (auto power-on after outage, Wi-Fi/Bluetooth off, sensors), FreePBX 17 via Sangoma's
  installer with `--opensourceonly`, Squid, ERPNext 15 (nginx :8080), iptables firewall, fail2ban, SSH hardening,
  unattended Debian security updates.

## Layout
- `build-usb.sh` builds the FAT32 install stick for one unit
- `iso_extract.py` pulls the UEFI boot files out of the Debian ISO (Python stdlib only)
- `grub.cfg` boot menu
- `installer/` preseed template, model and disk checks, first-boot service and scripts
- `unit.env.example` per-unit settings (keep real ones private)

## Build a stick
1. Format a 2 GB+ stick: MS-DOS (FAT), Master Boot Record, named BIZZ (the name is not required by the scripts).
2. Put on its top level `debian-12.15.0-amd64-netinst.iso`, and `vmlinuz` + `initrd.gz` from
   https://deb.debian.org/debian/dists/bookworm/main/installer-amd64/current/images/hd-media/
3. Create a secrets file outside git: `PBXADMIN_HASH='<output of openssl passwd -6>'`
4. `bash build-usb.sh /Volumes/BIZZ path/to/unit.env path/to/secrets.env`

## Licences and source code
See NOTICE and https://bizz.ing/source. Source archives per release: GitHub Releases of this repo
(`tools/package-release-sources.sh` builds them). Requests: code@bizz.ing. `installer/sng_freepbx_debian_install.sh` is Sangoma's GPLv3+ FreePBX installer, included unmodified
as an offline fallback.
