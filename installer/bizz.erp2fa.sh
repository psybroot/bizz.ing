#!/bin/bash
# ERPNext two-factor login with an authenticator app (TOTP), for Administrator and System Managers.
# Usage (as root):  bizz.erp2fa.sh --on <unit>   turn it on (idempotent; keeps the existing secret)
#                   bizz.erp2fa.sh --show        show the QR code to scan with an authenticator app
#                   bizz.erp2fa.sh --off         turn it off (e.g. if the phone with the app is lost)
# The unit has no outgoing email, so the Administrator secret is created here and shown with --show,
# not emailed by ERPNext. The otpauth URI is kept in OpenBao (bizz.secret erpnext/2fa uri), not in a file.
set -euo pipefail
BENCH=/home/frappe/frappe-bench; SITE=erp.local; OLD=/root/erpnext-2fa.txt
MODE=${1:---on}; UNIT=${2:-$(hostname -s)}
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }
[ -d "$BENCH/sites/$SITE" ] || { echo "ERPNext is not installed here; nothing to do"; exit 0; }

py() {
	sudo -u frappe -H bash -c "cd $BENCH/sites && ../env/bin/python - \"\$@\"" _ "$@" <<'PY'
import sys, frappe
frappe.init(site="erp.local", sites_path=".")
frappe.connect()
from frappe.twofactor import get_otpsecret_for_, get_default, set_default
mode = sys.argv[1]
if mode == "on":
    issuer = sys.argv[2]
    frappe.db.set_single_value("System Settings", {"enable_two_factor_auth": 1,
        "two_factor_method": "OTP App", "otp_issuer_name": issuer})
    for role in ("Administrator", "System Manager"):
        if frappe.db.exists("Role", role):
            frappe.db.set_value("Role", role, "two_factor_auth", 1)
    secret = get_otpsecret_for_("Administrator")          # reuses the stored secret if there is one
    if not get_default("Administrator_otplogin"):
        set_default("Administrator_otplogin", 1)           # registered: no QR email needed
    frappe.db.commit(); frappe.clear_cache()
    import pyotp
    print(pyotp.TOTP(secret).provisioning_uri(name="Administrator", issuer_name=issuer))
elif mode == "off":
    frappe.db.set_single_value("System Settings", "enable_two_factor_auth", 0)
    frappe.db.commit(); frappe.clear_cache()
    print("off")
PY
}

case "$MODE" in
--on)
	command -v qrencode >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q qrencode >/dev/null
	URI=$(py on "bizz $UNIT" | tail -n 1)
	case "$URI" in otpauth://*) ;; *) echo "could not turn on two-factor login"; exit 1 ;; esac
	printf '%s' "$URI" | bizz.secret put erpnext/2fa uri
	[ -f "$OLD" ] && shred -u "$OLD"
	echo "ERPNext two-factor login: on (Administrator and System Managers, authenticator app)."
	echo "Scan the code once with an authenticator app:  sudo bizz.erp2fa --show" ;;
--show)
	URI=$(bizz.secret get erpnext/2fa uri 2>/dev/null || cat "$OLD" 2>/dev/null || true)
	[ -n "$URI" ] || { echo "not set up yet: sudo bizz.erp2fa --on"; exit 1; }
	qrencode -t ansiutf8 -m 2 "$URI"
	echo "Account: Administrator   Issuer: $(printf '%s' "$URI" | sed -n 's/.*issuer=\([^&]*\).*/\1/p' | sed 's/%20/ /g')"
	echo "Manual key: $(printf '%s' "$URI" | sed -n 's/.*secret=\([^&]*\).*/\1/p')" ;;
--off)
	py off >/dev/null && echo "ERPNext two-factor login: off" ;;
*) echo "usage: bizz.erp2fa.sh --on [unit] | --show | --off"; exit 1 ;;
esac
