# Mac mini phone + business appliance installer

Unattended installer that turns an Intel Mac mini (Late 2014, Macmini7,1) into an appliance running
Debian 12, FreePBX 17 (Asterisk 22, open-source modules only), a LAN-only Squid proxy and, on 8 GB+ units, ERPNext 15.

## What it does
- Boot menu with a 30-second countdown; refuses to install on anything but a Mac mini 7,1.
- Debian installer preseeded from a per-unit file; installs to the internal disk only (never USB).
- First boot: Mac fixes (auto power-on after outage, Wi-Fi/Bluetooth off, sensors), FreePBX 17 via Sangoma's
  installer with `--opensourceonly`, Squid, ERPNext 15 (nginx :8080), iptables firewall, fail2ban, SSH hardening
  (keys only when the unit file lists SSH keys; then sudo needs no password), unattended Debian security updates.
- Workload identity instead of passwords: SPIRE (server + agent, trust domain `<unit>.<domain>`) gives local
  programs short-lived SPIFFE IDs, and OpenBao (on a unix socket, auto-unsealed) hands each one only its own
  secrets. ERPNext's MariaDB admin account is made by OpenBao for the install only. No secrets in this repo.

## Layout
- `build-usb.sh` builds the FAT32 install stick for one unit
- `iso_extract.py` pulls the UEFI boot files out of the Debian ISO (Python stdlib only)
- `grub.cfg` boot menu
- `installer/` preseed template, model and disk checks, first-boot service and scripts, plus the tools
  installed on each unit:
  - `bizz.resume.sh` resume or redo first-boot steps; `bizz.console.sh` the console screen
  - `bizz.identity.sh` SPIRE + OpenBao (install, identities, policies, MariaDB accounts); `bizz.secret.sh` how
    programs and admins read secrets with their SPIFFE identity (`bizz.secret get|put|gen|exec|whoami`)
  - `bizz.oss.sh` keeps FreePBX to open-source modules only
  - `bizz.tunnel.sh` Cloudflare tunnel (cloudflared) and the unit's home page
  - `bizz.erpbrand.sh` ERPNext branding; `bizz.erp2fa.sh` ERPNext two-factor login (authenticator app)
  - `bizz.otel.sh` OpenTelemetry Collector (health, service checks, logs)
  - `bizz.phones.sh` FreePBX extensions, voicemail, ring groups, calls between units (site codes), provisioning files for Cisco 3PCC phones and QR set-up of the Linphone softphone app
  - `bizz.backup.sh` nightly FreePBX + ERPNext backup
  - `collect-sources.sh` copies the source of everything installed to /usr/src/bizzing.sources
- `site/source.html` template for the public source and licences page, https://bizz.ing/source
- `tools/package-release-sources.sh` builds the source archives for a release
- `unit.env.example` per-unit settings (keep real ones private)

## Build a stick
1. Format a 2 GB+ stick: MS-DOS (FAT), Master Boot Record, named BIZZ. `build-usb.sh` refuses to write
   to anything but a mounted external volume labelled BIZZ, and never formats it.
2. Put on its top level `debian-12.15.0-amd64-netinst.iso`, and `vmlinuz` + `initrd.gz` from
   https://deb.debian.org/debian/dists/bookworm/main/installer-amd64/current/images/hd-media/
3. Create a secrets file outside git: `PBXADMIN_HASH='<output of openssl passwd -6>'` (console password only,
   if `ADMIN_SSH_KEY` is set in the unit file)
4. `bash build-usb.sh /Volumes/BIZZ path/to/unit.env path/to/secrets.env`

## Licences and source code
See NOTICE and https://bizz.ing/source. Source archives per release: GitHub Releases of this repo
(`tools/package-release-sources.sh` builds them). Requests: code@bizz.ing. `installer/sng_freepbx_debian_install.sh` is Sangoma's GPLv3+ FreePBX installer, included unmodified
as an offline fallback.
