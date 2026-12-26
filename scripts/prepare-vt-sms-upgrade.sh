#!/bin/sh
# Run on the old image before an upgrade WITH settings. Does not flash or
# restart anything. By default report coverage only. --keep adds missing DBs.
set -eu
umask 077
case "$#" in 0) mode=check ;; 1) [ "$1" = --keep ] || exit 2; mode=keep ;; *) exit 2 ;; esac
[ "$(cat /tmp/sysinfo/board_name)" = vertell,vt-mt7621d ] || exit 1
[ ! -L /etc/5gmodem ] && [ ! -L /etc/sysupgrade.conf ] || exit 1
list=$(mktemp /tmp/vt-sms-check.XXXXXX)
trap 'rm -f "$list"' EXIT
sysupgrade -l > "$list"
covered() { grep -Fxq "$1" "$list" || grep -Fxq "$(echo "$1" | cut -c2-)" "$list"; }
count=0
missing=0
for db in /etc/5gmodem/sms_arch*.db; do
	[ -f "$db" ] || continue
	[ ! -L "$db" ] || exit 1
	case "$db" in *[!a-zA-Z0-9_./]*) echo 'Unexpected archive name' >&2; exit 1 ;; esac
	count=$((count+1))
	if ! covered "$db"; then
		missing=$((missing+1))
		if [ "$mode" = keep ]; then
			if ! grep -Fxq "$db" /etc/sysupgrade.conf 2>/dev/null; then
				printf '\n%s\n' "$db" >> /etc/sysupgrade.conf
			fi
		fi
	fi
done
printf '5G Modem archive files: %s\n' "$count"
if [ "$missing" -gt 0 ] && [ "$mode" = check ]; then
	echo "Missing from backup: $missing. Run with --keep before upgrading with saved settings." >&2
	exit 3
fi
if [ "$missing" -gt 0 ]; then
	sysupgrade -l > "$list"
	for db in /etc/5gmodem/sms_arch*.db; do
		[ -f "$db" ] || continue
		covered "$db" || { echo 'Archive still missing from backup' >&2; exit 1; }
	done
fi
echo 'VT_SMS_BACKUP_LIST_OK'
