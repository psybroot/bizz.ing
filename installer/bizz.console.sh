#!/bin/sh
# bizz.console: the mini's own screen in fluorescent green on black (like macOS Terminal's Homebrew profile).
#   sudo sh bizz.console.sh --install   install as /usr/local/sbin/bizz.console + bizz.console.service
#   bizz.console                        apply the colours now (run at boot by the service)
if [ "${1:-}" = --install ]; then
	install -m 755 "$0" /usr/local/sbin/bizz.console
	cat > /etc/systemd/system/bizz.console.service <<'U'
[Unit]
Description=Green-on-black console colours
After=systemd-vconsole-setup.service
Before=getty.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bizz.console
[Install]
WantedBy=multi-user.target
U
	systemctl daemon-reload
	systemctl enable --now bizz.console.service
	exit
fi
# Palette green (2) and bright green (A) = #28FE14, then green-on-black as the default rendition.
for t in 1 2 3 4 5 6; do
	[ -e /dev/tty$t ] || continue
	printf '\033]P228FE14\033]PA28FE14' > /dev/tty$t
	TERM=linux setterm --foreground green --background black --bold on --store < /dev/tty$t > /dev/tty$t 2>/dev/null || true
done
