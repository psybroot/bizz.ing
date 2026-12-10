#!/bin/bash
# bizz.phones: internal calling on a unit. FreePBX extensions (one per desk phone or softphone), calls between
# bizz units, and provisioning files for Cisco 3PCC/MPP phones (e.g. 8865). No outside phone provider.
#
#   bizz.phones apply             read the wanted state (JSON, from tofu) on stdin and make the unit match it
#   bizz.phones show <ext>        print the SIP login for one extension, for setting up a phone by hand
#   bizz.phones status            registered phones and unit links
#   bizz.phones rotate <ext>      new SIP password for one extension, e.g. after it leaked
#   bizz.phones qr <ext>          QR code (in the terminal) that sets up the Linphone app for a softphone extension
#
# SIP passwords are generated on the unit and kept in its OpenBao (bizz/phones/<ext>: secret, admin), so they
# are never in git or in tofu. Unit-to-unit passwords (bizz/trunk/<peer>: secret) are put there by tofu.
# Softphones (extensions with no MAC): `bizz.phones qr <ext>` makes a one-time Linphone settings file (LAN only,
# deleted once fetched or after 15 min) and shows its QR code; the free Linphone app sets itself up from it.
# Only extensions this script created are changed or removed; ones made in the FreePBX web pages are left alone.
#
# Voicemail: on by default for each extension ("voicemail": false turns it off). Dial *97 from the phone to
# listen; the first PIN is in OpenBao (phones/<ext> vmpin, `bizz.phones show <ext>`); a PIN changed on the
# phone is kept. Ring groups ("ring_groups": {"6000": {"name","members":[...],"seconds"}}) ring their members
# together; unanswered calls go to the first member's voicemail. Only groups this script made are changed.
# Conference rooms ("conferences": {"7000": {"name": "Conference"}}): everyone who dials the number talks
# together (Asterisk ConfBridge). Cisco phones get line keys 2-5 as speed dials for ring groups, then rooms.
#
# Numbering: extensions are 4 digits (1000-8999). Each unit has a 2-digit site code (10-79); from any unit,
# dial <site><ext> to reach an extension on another unit (pine = 11, so pine's 1001 is 111001 from elsewhere).
# Calls arriving from another unit show the caller as <their site><ext>, so call-back works.
#
# Wanted state on stdin (no secrets):
#   {"unit":"pine","ip":"192.168.1.151","lan_cidr":"192.168.1.0/24","site":11,
#    "phone_tz":"GMT-08:00","phone_dst":"start=3/8/7/2;end=11/1/7/2;save=1",
#    "extensions":{"1001":{"name":"Desk","mac":"aabbccddeeff","voicemail":true}},
#    "ring_groups":{"6000":{"name":"Everyone","members":["1001","1002"],"seconds":20}},
#    "conferences":{"7000":{"name":"Conference"}},
#    "peers":{"oak":{"site":12,"ip":"192.168.2.20"}}}
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }
STATE=/var/lib/bizz/phones.managed
RGSTATE=/var/lib/bizz/phones.ringgroups.managed
PROV=/var/www/html/bizz-prov
AST=/etc/asterisk
die() { echo "bizz.phones: $*" >&2; exit 1; }
command -v bizz.secret >/dev/null || die "needs bizz.identity (SPIRE + OpenBao) first"

php_core() { # run PHP with FreePBX loaded; the script comes on stdin, arguments in $argv
	local f; f=$(mktemp /run/bizz.phones.XXXXXX.php); chmod 600 "$f"
	{ echo '<?php'; echo '$bootstrap_settings["freepbx_auth"] = false; include "/etc/freepbx.conf"; $core = \FreePBX::Core(); $db = \FreePBX::Database();'
		# FreePBX turns PHP warnings into fatal errors; module hooks warn about form fields we do not send
		echo 'error_reporting(E_ALL & ~E_WARNING & ~E_NOTICE & ~E_DEPRECATED);'; cat; } > "$f"
	local rc=0; php "$f" "$@" || rc=$?; rm -f "$f"; return $rc
}

cmd_show() {
	local e=${1:?usage: bizz.phones show <ext>}
	grep -qx "$e" "$STATE" 2>/dev/null || die "extension $e is not managed by bizz.phones"
	echo "Server (proxy): $(. /opt/pine/unit.env; echo "$IP")  port 5060 UDP"
	echo "User ID / auth ID: $e"
	echo "Password: $(bizz.secret get "phones/$e" secret)"
	echo "Phone web page admin password: $(bizz.secret get "phones/$e" admin 2>/dev/null || echo '(not set)')"
	echo "Voicemail (*97) first PIN: $(bizz.secret get "phones/$e" vmpin 2>/dev/null || echo '(no voicemail)')"
}

cmd_qr() {
	# A one-time Linphone settings file at a new unguessable address: deleted as soon as a phone has fetched it,
	# or after 15 minutes, so the address (and the password in it) cannot be reused.
	local e=${1:?usage: bizz.phones qr <ext>} W=/var/lib/bizz/phones.want.json
	grep -qx "$e" "$STATE" 2>/dev/null || die "extension $e is not managed by bizz.phones"
	[ -s $W ] || die "run ./tofu.sh apply once first"
	[ -z "$(jq -r --arg e "$e" '.extensions[$e].mac // ""' $W)" ] || die "extension $e has a MAC: it is a desk phone, provisioned by its own file"
	command -v qrencode >/dev/null || die "qrencode missing: run ./tofu.sh apply again"
	local IP name pw t f u
	IP=$(jq -r .ip $W)
	name=$(jq -r --arg e "$e" '.extensions[$e].name' $W | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"//g')
	pw=$(bizz.secret get "phones/$e" secret)
	t=$(head -c 96 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 20)
	rm -f "$PROV"/linphone-"$e"-*.xml
	f="$PROV/linphone-$e-$t.xml"; u="http://$IP/bizz-prov/linphone-$e-$t.xml"
	umask 027
	cat > "$f" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<config xmlns="http://www.linphone.org/xsds/lpconfig.xsd">
  <section name="proxy_0">
    <entry name="reg_proxy" overwrite="true">&lt;sip:$IP;transport=udp&gt;</entry>
    <entry name="reg_identity" overwrite="true">&quot;$name&quot; &lt;sip:$e@$IP&gt;</entry>
    <entry name="reg_expires" overwrite="true">600</entry>
    <entry name="reg_sendregister" overwrite="true">1</entry>
    <entry name="publish" overwrite="true">0</entry>
    <entry name="dial_escape_plus" overwrite="true">0</entry>
    <entry name="push_notification_allowed" overwrite="true">0</entry>
    <entry name="remote_push_notification_allowed" overwrite="true">0</entry>
  </section>
  <section name="auth_info_0">
    <entry name="username" overwrite="true">$e</entry>
    <entry name="userid" overwrite="true">$e</entry>
    <entry name="passwd" overwrite="true">$pw</entry>
    <entry name="domain" overwrite="true">$IP</entry>
  </section>
</config>
EOF
	chown asterisk:asterisk "$f"; chmod 640 "$f"; unset pw
	systemctl stop "bizz-linphone-$e" 2>/dev/null || true
	systemd-run --quiet --collect --unit="bizz-linphone-$e" /bin/bash -c \
		"timeout 900 tail -n0 -F /var/log/apache2/access.log | grep -q -m1 'GET /bizz-prov/linphone-$e-$t.xml HTTP[^\"]*\" 200'; rm -f '$f'"
	echo "In Linphone: Use SIP account > Fetch remote configuration, and scan with Linphone's own scanner"
	echo "(not the Camera app). The phone must be on the unit's Wi-Fi. Works once, for 15 minutes:"
	qrencode -t ANSIUTF8 -m 2 "$u"
	echo "or type the address: $u"
}

cmd_rotate() {
	local e=${1:?usage: bizz.phones rotate <ext>}
	grep -qx "$e" "$STATE" 2>/dev/null || die "extension $e is not managed by bizz.phones"
	[ -s /var/lib/bizz/phones.want.json ] || die "run ./tofu.sh apply once first"
	head -c 96 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 24 | bizz.secret put "phones/$e" secret
	cmd_apply < /var/lib/bizz/phones.want.json
	echo "extension $e has a new password; set the phone up again (desk phones re-sync within the hour)"
}

cmd_status() {
	asterisk -rx 'pjsip show contacts' | sed -n '/Contact:/,$p'
	echo; echo "Unit links:"; asterisk -rx 'pjsip show endpoints' | grep -E '^ Endpoint: +bizz-' || echo " (none)"
}

cmd_apply() {
	local J; J=$(cat)
	[ -n "$J" ] || die "no wanted state on stdin"
	jq -e . >/dev/null <<<"$J" || die "wanted state is not JSON"
	local UNIT IP LAN SITE TZ DST
	UNIT=$(jq -r .unit <<<"$J"); IP=$(jq -r .ip <<<"$J"); LAN=$(jq -r .lan_cidr <<<"$J")
	SITE=$(jq -r .site <<<"$J"); TZ=$(jq -r '.phone_tz // "GMT+00:00"' <<<"$J"); DST=$(jq -r '.phone_dst // ""' <<<"$J")
	[[ "$SITE" =~ ^[1-7][0-9]$ ]] || die "site must be 10-79 (got $SITE)"
	jq -r '.extensions | keys[]' <<<"$J" | grep -vxE '[1-8][0-9]{3}' && die "extensions must be 1000-8999" || true
	local rg
	for rg in $(jq -r '(.ring_groups // {}) | keys[]' <<<"$J"); do
		[[ "$rg" =~ ^[1-8][0-9]{3}$ ]] || die "ring group $rg must be 1000-8999"
		jq -e --arg g "$rg" '.extensions | has($g)' <<<"$J" >/dev/null && die "ring group $rg uses an extension's number"
		for e in $(jq -r --arg g "$rg" '.ring_groups[$g].members[]' <<<"$J"); do
			jq -e --arg e "$e" '.extensions | has($e)' <<<"$J" >/dev/null || die "ring group $rg: $e is not an extension in phones.tf"
		done
	done
	local cf
	for cf in $(jq -r '(.conferences // {}) | keys[]' <<<"$J"); do
		[[ "$cf" =~ ^[1-8][0-9]{3}$ ]] || die "conference $cf must be 1000-8999"
		jq -e --arg c "$cf" '(.extensions | has($c)) or ((.ring_groups // {}) | has($c))' <<<"$J" >/dev/null && die "conference $cf uses an extension's or ring group's number"
	done
	install -d -m 755 /var/lib/bizz; touch "$STATE" "$RGSTATE"
	printf '%s\n' "$J" > /var/lib/bizz/phones.want.json # no secrets; lets `rotate` re-apply on its own

	# 1. passwords in OpenBao (generated once, kept on re-runs)
	local e
	for e in $(jq -r '.extensions | keys[]' <<<"$J"); do
		bizz.secret gen "phones/$e" secret 24
		bizz.secret gen "phones/$e" admin 16
		if [ "$(jq -r --arg e "$e" '.extensions[$e].voicemail | if . == null then true else . end' <<<"$J")" = true ] && ! bizz.secret get "phones/$e" vmpin >/dev/null 2>&1; then
			printf '%06d' $(( $(od -An -N4 -tu4 /dev/urandom) % 1000000 )) | bizz.secret put "phones/$e" vmpin
		fi
	done

	# 2. FreePBX extensions: create, update name/password, remove ones we created that are no longer wanted
	local W; W=$(mktemp /run/bizz.phones.XXXXXX.json); chmod 600 "$W"
	local want='{}'
	for e in $(jq -r '.extensions | keys[]' <<<"$J"); do
		want=$(N=$(jq -r --arg e "$e" '.extensions[$e].name' <<<"$J") S=$(bizz.secret get "phones/$e" secret) \
			V=$(jq -r --arg e "$e" '.extensions[$e].voicemail | if . == null then true else . end' <<<"$J") P=$(bizz.secret get "phones/$e" vmpin 2>/dev/null || true) \
			jq -c --arg e "$e" '. + {($e): {name: env.N, secret: env.S, vm: (env.V == "true"), vmpin: env.P}}' <<<"$want")
	done
	jq -n --argjson want "$want" --rawfile m "$STATE" --rawfile r "$RGSTATE" --argjson rg "$(jq -c '.ring_groups // {}' <<<"$J")" \
		'{want: $want, managed: ($m | split("\n") | map(select(. != ""))), rg: $rg, rgmanaged: ($r | split("\n") | map(select(. != "")))}' > "$W"
	unset want
	local M MR; M=$(mktemp /run/bizz.phones.XXXXXX.txt); MR=$(mktemp /run/bizz.phones.XXXXXX.txt)
	php_core "$W" "$M" "$MR" <<'PHP'
$in = json_decode(file_get_contents($argv[1]), true);
$keep = [];
foreach ($in["want"] as $ext => $w) {
	$ext = (string)$ext;
	$u = $core->getUser($ext);
	if (empty($u)) {
		$r = $core->processQuickCreate("pjsip", $ext, ["name" => $w["name"], "secret" => $w["secret"],
			"outboundcid" => "", "allow" => "g722&ulaw&alaw", "disallow" => "all",
			"vm" => "no", "vmpwd" => "", "email" => "", "um" => "no"]);
		if (empty($r["status"])) { fwrite(STDERR, "extension $ext: " . ($r["message"] ?? "not created") . "\n"); exit(1); }
		echo "added extension $ext ({$w['name']})\n";
		$keep[] = $ext;
	} elseif (in_array($ext, $in["managed"], true)) {
		$db->prepare("UPDATE sip SET data=? WHERE id=? AND keyword='secret'")->execute([$w["secret"], $ext]);
		$db->prepare("UPDATE devices SET description=? WHERE id=?")->execute([$w["name"], $ext]);
		$db->prepare("UPDATE users SET name=? WHERE extension=?")->execute([$w["name"], $ext]);
		$db->prepare("UPDATE sip SET data=? WHERE id=? AND keyword='callerid'")->execute([$w["name"] . " <$ext>", $ext]);
		// the dialplan reads the caller name from AstDB, not from the tables above
		\FreePBX::create()->astman->database_put("AMPUSER", "$ext/cidname", $w["name"]);
		$keep[] = $ext;
	} else {
		fwrite(STDERR, "extension $ext already exists and was made by hand; leaving it alone\n");
	}
}
foreach ($in["managed"] as $ext) {
	if ($ext !== "" && !isset($in["want"][$ext])) { $core->delUser($ext); $core->delDevice($ext); echo "removed extension $ext\n"; }
}
file_put_contents($argv[2], $keep ? implode("\n", $keep) . "\n" : "");

// voicemail for the extensions we manage (added once; a PIN changed on the phone is kept)
$vm = \FreePBX::Modules()->checkStatus("voicemail") ? \FreePBX::Voicemail() : null;
foreach ($keep as $ext) {
	$w = $in["want"][$ext];
	if (!$vm) { if ($w["vm"]) fwrite(STDERR, "voicemail module not installed; no voicemail for $ext\n"); continue; }
	$has = !empty($vm->getMailbox($ext, false));
	if ($w["vm"] && !$has) {
		$vm->addMailbox($ext, ["vm" => "enabled", "name" => $w["name"], "vmpwd" => $w["vmpin"], "pwd" => $w["vmpin"], "email" => "",
			"passlogin" => "passlogin=no", "attach" => "attach=no", "envelope" => "envelope=no", "vmdelete" => "vmdelete=no", "saycid" => "saycid=no"], false);
		$db->prepare("UPDATE users SET voicemail = 'default' WHERE extension = ?")->execute([$ext]);
		\FreePBX::create()->astman->database_put("AMPUSER", "$ext/voicemail", "default");
		$vm->mapMailBox($ext);
		echo "voicemail on for $ext\n";
	} elseif (!$w["vm"] && $has) {
		$vm->delMailbox($ext, false);
		$db->prepare("UPDATE users SET voicemail = 'novm' WHERE extension = ?")->execute([$ext]);
		\FreePBX::create()->astman->database_put("AMPUSER", "$ext/voicemail", "novm");
		echo "voicemail off for $ext\n";
	}
}

// ring groups: ours are rewritten from the wanted state; ones made by hand are left alone
$rgkeep = [];
if (!empty($in["rg"]) || !empty($in["rgmanaged"])) {
	if (!\FreePBX::Modules()->checkStatus("ringgroups")) { fwrite(STDERR, "ringgroups module not installed\n"); exit(1); }
	$rgm = \FreePBX::Ringgroups();
	foreach ($in["rg"] as $num => $g) {
		$num = (string)$num;
		$exists = !empty($rgm->get($num));
		if ($exists && !in_array($num, $in["rgmanaged"], true)) { fwrite(STDERR, "ring group $num was made by hand; leaving it alone\n"); continue; }
		$first = (string)$g["members"][0];
		$post = (!empty($in["want"][$first]["vm"])) ? "ext-local,vmu$first,1" : "app-blackhole,hangup,1";
		if ($exists) $rgm->delete($num);
		$rgm->add($num, "ringall", (string)($g["seconds"] ?? 20), implode("-", $g["members"]), $post, $g["name"],
			"", "0", "", "", "", "", "Ring", "", "", "default", "", "", "dontcare", "yes", "", "", 1);
		echo ($exists ? "updated" : "added") . " ring group $num ({$g['name']}: " . implode(" ", $g["members"]) . ")\n";
		$rgkeep[] = $num;
	}
	foreach ($in["rgmanaged"] as $num) {
		if (!isset($in["rg"][$num])) { $rgm->delete($num); echo "removed ring group $num\n"; }
	}
}
file_put_contents($argv[3], $rgkeep ? implode("\n", $rgkeep) . "\n" : "");
PHP
	rm -f "$W"; mv "$M" "$STATE"; mv "$MR" "$RGSTATE"; chmod 644 "$STATE" "$RGSTATE"

	# 3. links to other bizz units (Asterisk custom files, which FreePBX keeps across reloads)
	local P="$AST/bizz_units.conf" D="$AST/bizz_dialplan.conf" peer psite pip
	umask 027
	{
		echo "; bizz.phones - links to other bizz units. Do not edit (tofu rewrites it)."
		for peer in $(jq -r '.peers | keys[]' <<<"$J"); do
			psite=$(jq -r --arg p "$peer" '.peers[$p].site' <<<"$J"); pip=$(jq -r --arg p "$peer" '.peers[$p].ip' <<<"$J")
			local sec; sec=$(bizz.secret get "trunk/$peer" secret) || die "no unit-link password for $peer in OpenBao (tofu puts it there)"
			cat <<EOF

[bizz-$peer]
type=endpoint
context=from-bizz-unit
disallow=all
allow=g722,ulaw,alaw
aors=bizz-$peer
auth=bizz-$peer-in
outbound_auth=bizz-$peer-out
from_user=$UNIT
direct_media=no
set_var=BIZZ_PEER_SITE=$psite

[bizz-$peer]
type=aor
contact=sip:$pip:5060
qualify_frequency=60

[bizz-$peer]
type=identify
endpoint=bizz-$peer
match=$pip

[bizz-$peer-in]
type=auth
auth_type=userpass
username=$peer
password=$sec

[bizz-$peer-out]
type=auth
auth_type=userpass
username=$UNIT
password=$sec
EOF
		done
	} > "$P.new"
	{
		echo "; bizz.phones - dialling between bizz units. Do not edit (tofu rewrites it)."
		echo "[from-internal-custom]"
		echo "exten => _${SITE}XXXX,1,Goto(from-internal,\${EXTEN:2},1) ; own site code"
		for peer in $(jq -r '.peers | keys[]' <<<"$J"); do
			psite=$(jq -r --arg p "$peer" '.peers[$p].site' <<<"$J")
			echo "exten => _${psite}XXXX,1,Dial(PJSIP/\${EXTEN:2}@bizz-$peer,60)"
			echo " same => n,Hangup()"
		done
		for cf in $(jq -r '(.conferences // {}) | keys[]' <<<"$J"); do
			echo "exten => $cf,1,Answer() ; conference: $(jq -r --arg c "$cf" '.conferences[$c].name' <<<"$J")"
			echo " same => n,ConfBridge(bizz-$cf)"
			echo " same => n,Hangup()"
		done
		cat <<'EOF'

[from-bizz-unit]
exten => _XXXX,1,Set(CALLERID(num)=${BIZZ_PEER_SITE}${CALLERID(num)})
 same => n,Goto(ext-local,${EXTEN},1)
exten => _X.,1,Hangup(21)
EOF
	} > "$D.new"
	chown asterisk:asterisk "$P.new" "$D.new"; chmod 640 "$P.new" "$D.new"
	mv "$P.new" "$P"; mv "$D.new" "$D"
	touch "$AST/pjsip_custom.conf" "$AST/extensions_custom.conf"
	grep -qxF '#include bizz_units.conf' "$AST/pjsip_custom.conf" || echo '#include bizz_units.conf' >> "$AST/pjsip_custom.conf"
	grep -qxF '#include bizz_dialplan.conf' "$AST/extensions_custom.conf" || echo '#include bizz_dialplan.conf' >> "$AST/extensions_custom.conf"
	chown asterisk:asterisk "$AST/pjsip_custom.conf" "$AST/extensions_custom.conf"

	# 4. provisioning files for Cisco 3PCC phones (extensions with a MAC address), LAN only
	install -d -o asterisk -g asterisk -m 750 "$PROV"
	find "$PROV" -name '*.xml' -delete
	local mac name pw admin keys="" k=2 num kn
	# speed-dial line keys on Cisco phones: ring groups, then conference rooms (8865: keys 2-5)
	while IFS=$'\t' read -r num kn; do
		[ -n "$num" ] && [ $k -le 5 ] || continue
		kn=$(printf '%s' "$kn" | tr -d ';=&<>"')
		keys="$keys  <Extension_${k}_ ua=\"na\">Disabled</Extension_${k}_>
  <Extended_Function_${k}_ ua=\"na\">fnc=sd;ext=$num@$IP;nme=$kn</Extended_Function_${k}_>
"
		k=$((k + 1))
	done < <(jq -r '((.ring_groups // {}) | to_entries[] | [.key, .value.name]), ((.conferences // {}) | to_entries[] | [.key, .value.name]) | @tsv' <<<"$J")
	for e in $(jq -r '.extensions | to_entries[] | select((.value.mac // "") != "") | .key' <<<"$J"); do
		mac=$(jq -r --arg e "$e" '.extensions[$e].mac' <<<"$J" | tr -d ':.-' | tr 'A-F' 'a-f')
		[[ "$mac" =~ ^[0-9a-f]{12}$ ]] || die "extension $e: bad MAC address"
		name=$(jq -r --arg e "$e" '.extensions[$e].name' <<<"$J" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
		pw=$(bizz.secret get "phones/$e" secret); admin=$(bizz.secret get "phones/$e" admin)
		cat > "$PROV/$mac.xml" <<EOF
<flat-profile>
  <Station_Name ua="na">$e</Station_Name>
  <Station_Display_Name ua="na">$name</Station_Display_Name>
  <Line_Enable_1_ ua="na">Yes</Line_Enable_1_>
  <Proxy_1_ ua="na">$IP</Proxy_1_>
  <Register_1_ ua="na">Yes</Register_1_>
  <SIP_Transport_1_ ua="na">UDP</SIP_Transport_1_>
  <Display_Name_1_ ua="na">$name</Display_Name_1_>
  <User_ID_1_ ua="na">$e</User_ID_1_>
  <Password_1_ ua="na">$pw</Password_1_>
  <Use_Auth_ID_1_ ua="na">No</Use_Auth_ID_1_>
  <Preferred_Codec_1_ ua="na">G722</Preferred_Codec_1_>
  <Voice_Mail_Number ua="na">*97</Voice_Mail_Number>
  <Dial_Plan_1_ ua="na">(*xx.|[1-8]xxx|[1-7]x[1-8]xxx|xx.)</Dial_Plan_1_>
$keys  <Admin_Passwd ua="na">$admin</Admin_Passwd>
  <Primary_NTP_Server ua="na">time.cloudflare.com</Primary_NTP_Server>
  <Time_Zone ua="na">$TZ</Time_Zone>
  <Daylight_Saving_Time_Rule ua="na">$DST</Daylight_Saving_Time_Rule>
  <Daylight_Saving_Time_Enable ua="na">$([ -n "$DST" ] && echo Yes || echo No)</Daylight_Saving_Time_Enable>
  <Profile_Rule ua="na">http://$IP/bizz-prov/\$MA.xml</Profile_Rule>
  <Resync_Periodic ua="na">3600</Resync_Periodic>
</flat-profile>
EOF
		chown asterisk:asterisk "$PROV/$mac.xml"; chmod 640 "$PROV/$mac.xml"
		echo "provisioning file for extension $e: http://$IP/bizz-prov/$mac.xml"
	done
	# softphones (no MAC): Linphone files are made one at a time by `bizz.phones qr <ext>`, see cmd_qr
	command -v qrencode >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q qrencode >/dev/null || true
	cat > /etc/apache2/conf-available/bizz-prov.conf.new <<EOF
# bizz.phones - phone provisioning files, local network only
<Directory $PROV>
    Options -Indexes
    AllowOverride None
    Require ip $LAN 127.0.0.1
</Directory>
EOF
	if ! cmp -s /etc/apache2/conf-available/bizz-prov.conf.new /etc/apache2/conf-available/bizz-prov.conf; then
		mv /etc/apache2/conf-available/bizz-prov.conf.new /etc/apache2/conf-available/bizz-prov.conf
		a2enconf -q bizz-prov; apache2ctl configtest; systemctl reload apache2
	else rm -f /etc/apache2/conf-available/bizz-prov.conf.new; fi

	# 5. never ban the unit's own LAN in fail2ban (units installed before this was in first boot)
	local F=/etc/fail2ban/jail.d/pine.local
	if [ -f $F ] && ! grep -qxF "ignoreip = 127.0.0.1/8 $LAN" $F; then
		sed -i "s|^ignoreip = .*|ignoreip = 127.0.0.1/8 $LAN|" $F && systemctl restart fail2ban
		echo "fail2ban: $LAN is never banned"
	fi

	fwconsole reload >/dev/null
	echo "phones applied on $UNIT (site $SITE): extensions $(paste -sd' ' "$STATE"), ring groups: $(paste -sd' ' "$RGSTATE"), conferences: $(jq -r '(.conferences // {}) | keys | join(" ")' <<<"$J"), unit links: $(jq -r '.peers | keys | join(" ")' <<<"$J")"
}

case "${1:-}" in
apply) cmd_apply ;;
show) shift; cmd_show "$@" ;;
status) cmd_status ;;
qr) shift; cmd_qr "$@" ;;
rotate) shift; cmd_rotate "$@" ;;
*) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
