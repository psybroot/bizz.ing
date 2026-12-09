#!/bin/bash
# Package the corresponding source collected on a built unit into GitHub-Release-sized archives,
# plus SHA256SUMS, a manifest and the bizz.ing/source page for that release.
# Run as root on a unit after first boot finished collecting sources:
#   bash package-release-sources.sh <release tag, e.g. v1.0.0> [output dir]
# Then upload from any machine (nothing here uploads or publishes):
#   gh release create <tag> --repo psybroot/bizz.ing --notes-file <out>/RELEASE-NOTES.md <out>/*.tar* <out>/SHA256SUMS
set -euo pipefail
TAG=${1:?release tag}; OUT=${2:-/root/release-$TAG}
SRC=/usr/src/bizzing.sources
REPO_URL="https://github.com/psybroot/bizz.ing/releases/download/$TAG"
PART=1900M      # GitHub release assets must be under 2 GiB
[ -f "$SRC/INDEX.txt" ] || { echo "No $SRC/INDEX.txt - has collect-sources.sh finished? (systemctl status bizzing.sources)"; exit 1; }
mkdir -p "$OUT"; cd "$OUT"

echo "== Packaging"
tar -C "$SRC" -cf - debian | split -b $PART -d -a 2 - "bizzing.$TAG-debian-sources.tar.part"
for c in asterisk freepbx erpnext identity installer; do
	[ -d "$SRC/$c" ] && tar -C "$SRC" -czf "bizzing.$TAG-$c-sources.tar.gz" "$c"
done
cp "$SRC/INDEX.txt" "bizzing.$TAG-INDEX.txt"

AV=$(asterisk -V 2>/dev/null | awk '{print $2}')
FV=$(fwconsole -V 2>/dev/null | awk '{print $NF}' | head -1)
EV=$(awk '$1=="erpnext"{print $2}' "$SRC/erpnext/versions.txt" 2>/dev/null || true)
FRV=$(awk '$1=="frappe"{print $2}' "$SRC/erpnext/versions.txt" 2>/dev/null || true)
SV=$(dpkg-query -W -f='${Version}' squid 2>/dev/null || true)
KV=$(uname -r)
DV=$(cat /etc/debian_version)

cat > manifest.tsv <<M
component	version	licence	source
Debian GNU/Linux	$DV	Various (mostly GPL); per-package in debian/copyright	bizzing.$TAG-debian-sources.tar.partNN (join with cat)
Linux kernel	$KV	GPL-2.0	in Debian sources (linux_*)
Asterisk	$AV	GPL-2.0	bizzing.$TAG-asterisk-sources.tar.gz
FreePBX open-source modules	$FV	GPL-3.0+ / AGPL-3.0	bizzing.$TAG-freepbx-sources.tar.gz
Squid	$SV	GPL-2.0+	in Debian sources (squid_*)
ERPNext	${EV:-not installed}	GPL-3.0	bizzing.$TAG-erpnext-sources.tar.gz
Frappe Framework	${FRV:-not installed}	MIT	bizzing.$TAG-erpnext-sources.tar.gz
Appliance installer	$TAG	see repository	bizzing.$TAG-installer-sources.tar.gz
M
sha256sum bizzing.* > SHA256SUMS

echo "== Source page"
ROWS=$(tail -n +2 manifest.tsv | awk -F'\t' -v u="$REPO_URL" '{f=$4; link=f; if (f ~ /^bizzing\./) { split(f,a," "); link="<a href=\"" u "/" a[1] "\">" f "</a>" } printf "      <tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n",$1,$2,$3,link}')
TPL=$(dirname "$0")/../site/source.html
[ -f "$TPL" ] || TPL=/opt/pine/site/source.html
python3 -I - "$TPL" source.html "$TAG" "$ROWS" <<'PY'
import sys, datetime
tpl, out, tag, rows = sys.argv[1:]
s = open(tpl).read()
s = s.replace("{{RELEASE}}", tag).replace("{{DATE}}", datetime.date.today().isoformat()).replace("{{ROWS}}", rows)
open(out, "w").write(s)
PY

cat > RELEASE-NOTES.md <<N
Corresponding source code for appliance release $TAG (Debian $DV, Asterisk $AV, FreePBX $FV).
Debian sources are split into parts: \`cat bizzing.$TAG-debian-sources.tar.part* | tar -x\`.
Checksums in SHA256SUMS. Licences and details: https://bizz.ing/source. Questions: code@bizz.ing
N
ls -lh "$OUT"
