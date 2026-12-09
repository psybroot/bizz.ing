#!/bin/bash
# bizz.secret: read and write this unit's secrets in OpenBao. The caller is identified by SPIFFE
# (SPIRE agent, by Linux user), never by a password or a stored token.
#
#   bizz.secret get <name> <field>             print one value          e.g. bizz.secret get erpnext/admin password
#   bizz.secret put <name> <field>             store a value from stdin (other fields of <name> are kept)
#   bizz.secret gen <name> <field> [length]    store a random value unless there already is one
#   bizz.secret exec <name> <field> <VAR> -- <command...>
#                                              run <command> with the value in environment variable VAR
#                                              (nothing written to disk; used by systemd units)
#   bizz.secret token                          print a short-lived OpenBao token for this identity
#   bizz.secret whoami                         show the SPIFFE ID and OpenBao role used
#
# Identity: root -> .../w/admin; other users -> .../w/<user name>, if bizz.identity registered one.
# Installed as /usr/local/bin/bizz.secret by bizz.identity.sh.
set -euo pipefail
export BAO_ADDR=unix:///run/openbao/openbao.sock
SOCK=/run/spire-agent/public/api.sock
ROLE=$([ "$(id -u)" = 0 ] && echo admin || id -un)
die() { echo "bizz.secret: $*" >&2; exit 1; }

jwt() { /usr/local/bin/spire-agent api fetch jwt -audience openbao -socketPath $SOCK 2>/dev/null |
	awk '/^token\(/ { getline; gsub(/[ \t]/, ""); print; exit }'; }

# Waits up to about two minutes, so services that start at boot before SPIRE/OpenBao are ready still work.
login() {
	[ -n "${BAO_TOKEN:-}" ] && return 0
	local j t i
	for i in $(seq 1 40); do
		j=$(jwt || true)
		if [ -n "$j" ]; then
			t=$(printf '%s' "$j" | bao write -field=token auth/spiffe/login role="$ROLE" jwt=- 2>/dev/null || true)
			[ -n "$t" ] && { export BAO_TOKEN=$t; return 0; }
		fi
		sleep 3
	done
	[ -n "${j:-}" ] || die "no SPIFFE identity for user $(id -un) (is spire-agent running, and is the user registered?)"
	die "OpenBao refused role '$ROLE' (is openbao running and unsealed?)"
}

get() { bao kv get -mount=bizz -field="$2" "$1" 2>/dev/null; }

put() { # name field, value on stdin
	local v; v=$(cat)
	[ -n "$v" ] || die "empty value for $1 $2"
	if bao kv get -mount=bizz "$1" >/dev/null 2>&1; then
		printf '%s' "$v" | bao kv patch -mount=bizz "$1" "$2=-" >/dev/null
	else
		printf '%s' "$v" | bao kv put -mount=bizz "$1" "$2=-" >/dev/null
	fi
}

CMD=${1:-}; shift || true
case "$CMD" in
get)  [ $# -eq 2 ] || die "usage: get <name> <field>"; login; get "$1" "$2" || die "no $2 in $1"; echo ;;
put)  [ $# -eq 2 ] || die "usage: put <name> <field> < value"; login; put "$1" "$2" ;;
gen)
	[ $# -ge 2 ] || die "usage: gen <name> <field> [length]"; login
	if [ -z "$(get "$1" "$2" || true)" ]; then
		head -c 96 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c "${3:-24}" | put "$1" "$2"
	fi ;;
exec)
	[ $# -ge 5 ] && [ "$4" = -- ] || die "usage: exec <name> <field> <VAR> -- <command...>"
	login; V=$(get "$1" "$2") || die "no $2 in $1"
	VAR=$3; shift 4
	unset BAO_TOKEN; export "$VAR=$V"; unset V
	exec "$@" ;;
token) login; printf '%s\n' "$BAO_TOKEN" ;;
whoami)
	j=$(jwt || true); [ -n "$j" ] || die "no SPIFFE identity for user $(id -un)"
	sub=$(printf '%s' "$j" | cut -d. -f2 | tr '_-' '/+' | { b=$(cat); while [ $(( ${#b} % 4 )) -ne 0 ]; do b="$b="; done; printf '%s' "$b"; } | base64 -d 2>/dev/null | jq -r .sub)
	echo "SPIFFE ID: $sub"; echo "OpenBao role: $ROLE" ;;
*) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
