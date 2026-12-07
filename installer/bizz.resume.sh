#!/bin/bash
# bizz.resume: resume first-boot setup after a failure and follow its log.
# Installed on each unit as /usr/local/sbin/bizz.resume.
#
#   sudo bizz.resume               resume from the first unfinished step, then follow the log
#   sudo bizz.resume --status      show which steps are done
#   sudo bizz.resume --redo STEP   run STEP again (and anything after it that is not done)
#   sudo bizz.resume --no-follow   start without following the log
# Ctrl+C only stops following the log; setup keeps running.
set -u
[ "$(id -u)" = 0 ] || exec sudo "$0" "$@"
STATE=/var/lib/pine; LOG=/var/log/pine-firstboot.log; follow=yes

status() {
	echo "Setup steps (done = finished, skipped on resume):"
	while IFS=: read -r name title; do
		if [ -f "$STATE/done/$name" ]; then printf '  done     %-11s %s\n' "$name" "$(cat "$STATE/done/$name")"
		else printf '  pending  %-11s %s\n' "$name" "$title"; fi
	done < "$STATE/steps"
	printf 'Service: %s' "$(systemctl show -p ActiveState --value pine-firstboot)"
	[ -f $STATE/provisioned ] && printf ', setup finished'
	printf '\nSources: %s\n' "$(systemctl is-active bizzing.sources 2>/dev/null || true)"
}

while [ $# -gt 0 ]; do
	case "$1" in
		--status) [ -f $STATE/steps ] || { echo "No step list yet: setup has not started with this version."; exit 1; }
			status; exit 0 ;;
		--redo) [ -n "${2:-}" ] || { echo "--redo needs a step name (see --status)"; exit 2; }
			grep -q "^$2:" $STATE/steps 2>/dev/null || { echo "Unknown step '$2' (see --status)"; exit 2; }
			rm -f "$STATE/done/$2" $STATE/provisioned
			[ "$2" = freepbx ] && rm -f $STATE/freepbx-installed
			shift ;;
		--no-follow) follow=no ;;
		-h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "Unknown option '$1' (try --help)"; exit 2 ;;
	esac
	shift
done

start=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
# The service is a oneshot with RemainAfterExit, so "active" also means "finished"; running = activating
if [ "$(systemctl show -p ActiveState --value pine-firstboot)" = activating ]; then
	echo "Setup is already running; following the log."
elif [ -f $STATE/provisioned ]; then
	echo "Setup already finished. Use --redo STEP to run a step again, --status to see the steps."; exit 0
else
	systemctl reset-failed pine-firstboot 2>/dev/null || true
	systemctl restart --no-block pine-firstboot
	echo "Setup resumed. Following new log lines (Ctrl+C stops watching, setup keeps running)."
	[ -f $STATE/steps ] && status
fi
[ "$follow" = yes ] && exec tail -c +"$((start + 1))" -F "$LOG"
