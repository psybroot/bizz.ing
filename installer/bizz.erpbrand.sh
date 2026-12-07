#!/bin/bash
# Brand ERPNext as bizz.ing: app name (login page, emails, page titles), logo, favicon, splash, footer.
# Usage (as root): bizz.erpbrand.sh [app name]   default: bizz.ing. Idempotent.
# Only settings and files under the site are changed; Frappe/ERPNext code and licence notices stay as they are.
set -euo pipefail
BENCH=/home/frappe/frappe-bench; SITE=erp.local; NAME=${1:-bizz.ing}
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }
[ -d "$BENCH/sites/$SITE" ] || { echo "ERPNext is not installed here; nothing to do"; exit 0; }
FILES=$BENCH/sites/$SITE/public/files
install -d -o frappe -g frappe "$FILES"

# Logo: green "b" on a black rounded square (#28FE14, the console green)
cat > "$FILES/bizz-logo.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="64" height="64">
  <rect width="64" height="64" rx="14" fill="#0b0f0b"/>
  <path fill="#28FE14" d="M19 12h8v14.2c2.3-2.1 5.2-3.2 8.6-3.2C43.6 23 50 29.6 50 38s-6.4 15-14.4 15c-3.6 0-6.6-1.2-8.9-3.4V52h-7.7V12zm16 18.4c-4.4 0-8 3.4-8 7.6s3.6 7.6 8 7.6 7.9-3.4 7.9-7.6-3.5-7.6-7.9-7.6z"/>
</svg>
SVG
chown frappe:frappe "$FILES/bizz-logo.svg"

sudo -u frappe -H bash -c "cd $BENCH/sites && ../env/bin/python - \"\$@\"" _ "$NAME" "$FILES" <<'PY'
import sys, frappe
name, files = sys.argv[1], sys.argv[2]
# PNG favicon / splash from the same shape, drawn with Pillow (part of Frappe's environment)
from PIL import Image, ImageDraw
def png(size, path):
    s = size / 64
    im = Image.new("RGBA", (size, size), (0, 0, 0, 0)); d = ImageDraw.Draw(im)
    d.rounded_rectangle([0, 0, size - 1, size - 1], radius=int(14 * s), fill=(11, 15, 11, 255))
    g = (40, 254, 20, 255)
    d.rectangle([19 * s, 12 * s, 27 * s, 52 * s], fill=g)                 # stem
    d.ellipse([20 * s, 23 * s, 50 * s, 53 * s], fill=g)                   # bowl
    d.ellipse([27 * s, 30.4 * s, 43 * s, 45.6 * s], fill=(11, 15, 11, 255))  # counter
    im.save(path)
png(192, f"{files}/bizz-icon.png"); png(512, f"{files}/bizz-splash.png")
frappe.init(site="erp.local", sites_path="."); frappe.connect()
logo = "/files/bizz-logo.svg"
frappe.db.set_single_value("Website Settings", {"app_name": name, "app_logo": logo,
    "favicon": "/files/bizz-icon.png", "splash_image": "/files/bizz-splash.png",
    "footer_powered": name, "hide_footer_signup": 1})
frappe.db.set_single_value("System Settings", "app_name", name)
frappe.db.set_single_value("Navbar Settings", "app_logo", logo)
frappe.db.commit(); frappe.clear_cache()
print("ok")
PY
echo "ERPNext branding: $NAME (logo, favicon, splash, login page). Reload the page to see it."
