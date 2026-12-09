#!/bin/bash
# Put the complete corresponding source of the installed free software on the unit itself
# (GPLv2 s.3(a) / GPLv3 s.6(a)), so no written offer is needed.
# Output: /usr/src/bizzing.sources/ with INDEX.txt. Safe to re-run; downloads only what is missing.
set -uo pipefail
OUT=/usr/src/bizzing.sources
LOG=/var/log/bizzing.sources.log
exec > >(tee -a "$LOG") 2>&1
mkdir -p "$OUT"/{debian,asterisk,freepbx,erpnext,identity,installer}
export DEBIAN_FRONTEND=noninteractive
echo "== $(date -u +%FT%TZ) collecting sources into $OUT"

# 1) Debian source packages for everything installed from Debian
# Add deb-src only if the system has none (avoids apt's "configured multiple times" warnings)
if grep -qhs '^deb-src' /etc/apt/sources.list $(ls /etc/apt/sources.list.d/*.list 2>/dev/null | grep -v bizzing.deb-src); then
	rm -f /etc/apt/sources.list.d/bizzing.deb-src.list
else
cat > /etc/apt/sources.list.d/bizzing.deb-src.list <<'L'
deb-src http://deb.debian.org/debian bookworm main contrib non-free non-free-firmware
deb-src http://deb.debian.org/debian bookworm-updates main contrib non-free non-free-firmware
deb-src http://security.debian.org/debian-security bookworm-security main contrib non-free non-free-firmware
L
fi
apt-get update -qq
dpkg-query -W -f='${source:Package} ${source:Version}\n' | sort -u > "$OUT/debian/installed-sources.txt"
: > "$OUT/debian/missing.txt"
cd "$OUT/debian"
while read -r src ver; do
	ls "${src}_${ver#*:}".dsc >/dev/null 2>&1 && continue
	apt-get source -qq --download-only "$src=$ver" >/dev/null 2>&1 || echo "$src $ver" >> missing.txt
done < installed-sources.txt
echo "Debian: $(ls *.dsc 2>/dev/null | wc -l) source packages, $(wc -l < missing.txt) not from Debian (see missing.txt)"

# 2) Asterisk: upstream release tarball for the exact running version
AV=$(asterisk -V 2>/dev/null | awk '{print $2}')
if [ -n "$AV" ] && [ ! -f "$OUT/asterisk/asterisk-$AV.tar.gz" ]; then
	curl -fsSL -o "$OUT/asterisk/asterisk-$AV.tar.gz" \
		"https://downloads.asterisk.org/pub/telephony/asterisk/releases/asterisk-$AV.tar.gz" ||
	curl -fsSL -o "$OUT/asterisk/asterisk-$AV.tar.gz" \
		"https://github.com/asterisk/asterisk/archive/refs/tags/$AV.tar.gz" ||
	echo "Asterisk $AV source download FAILED"
fi
# Sangoma's Debian packaging of Asterisk/FreePBX, where their repo publishes source
(cd "$OUT/freepbx" && for p in $(dpkg-query -W -f='${Package} ${Maintainer}\n' | awk '/[Ss]angoma/{print $1}'); do
	apt-get source -qq --download-only "$p" >/dev/null 2>&1 || echo "$p" >> sangoma-no-source.txt; done)

# 3) FreePBX: the open-source modules are shipped as source; archive them as installed
fwconsole ma list > "$OUT/freepbx/modules.txt" 2>/dev/null || true
tar -C /var/www/html -czf "$OUT/freepbx/freepbx-admin-modules.tar.gz" admin 2>/dev/null || true
[ -d /var/lib/asterisk/agi-bin ] && tar -C /var/lib/asterisk -czf "$OUT/freepbx/agi-bin.tar.gz" agi-bin

# 4) ERPNext / Frappe: app sources at the installed commits
if [ -d /home/frappe/frappe-bench/apps ]; then
	for app in /home/frappe/frappe-bench/apps/*; do
		n=$(basename "$app"); c=$(git -C "$app" rev-parse HEAD 2>/dev/null)
		echo "$n $(git -C "$app" describe --tags 2>/dev/null) $c" >> "$OUT/erpnext/versions.txt"
		tar --exclude=node_modules --exclude='*.pyc' -C /home/frappe/frappe-bench/apps -czf "$OUT/erpnext/$n-$c.tar.gz" "$n"
	done
fi

# 5) Workload identity: SPIRE (Apache-2.0) and OpenBao (MPL-2.0), upstream source for the installed versions
gh_src() {   # name version repo
	[ -n "$2" ] || return 0
	[ -f "$OUT/identity/$1-$2.tar.gz" ] && return 0
	curl -fsSL -o "$OUT/identity/$1-$2.tar.gz" "https://github.com/$3/archive/refs/tags/v$2.tar.gz" ||
		{ rm -f "$OUT/identity/$1-$2.tar.gz"; echo "$1 $2 source download FAILED"; }
}
gh_src spire "$(cat /usr/local/lib/bizz/spire.version 2>/dev/null)" spiffe/spire
gh_src openbao "$(dpkg-query -W -f='${Version}' openbao 2>/dev/null | sed 's/^v//')" openbao/openbao

# 6) This installer (the public build scripts)
tar --exclude=pine/unit.env --exclude=pine/preseed.cfg -C /opt -czf "$OUT/installer/bizzing.installer.tar.gz" pine
[ -f /opt/pine/pub-src.tar.gz ] && cp /opt/pine/pub-src.tar.gz "$OUT/installer/"
[ -f /opt/pine/NOTICE ] && cp /opt/pine/NOTICE "$OUT/installer/"

# Index
{
	echo "Source code for the free software installed on this unit ($(hostname -f))"
	echo "Generated $(date -u +%FT%TZ). See NOTICE in installer/ for licences."
	echo
	echo "debian/    Debian source packages (.dsc + tarballs) for every installed Debian package"
	echo "asterisk/  Asterisk $AV upstream source"
	echo "freepbx/   FreePBX open-source modules as installed, module list, Sangoma packaging where published"
	echo "erpnext/   Frappe/ERPNext app sources at the installed commits (versions.txt)"
	echo "identity/  SPIRE and OpenBao upstream source for the installed versions (if installed)"
	echo "installer/ The scripts that built this unit"
	echo
	du -sh "$OUT"/* 2>/dev/null
} > "$OUT/INDEX.txt"
chmod -R a+rX "$OUT"
echo "== done: $(du -sh "$OUT" | cut -f1) in $OUT"
