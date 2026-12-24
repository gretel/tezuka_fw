#!/bin/sh
#
# Enable or disable IPv6 at runtime and manage the DHCPv6 client on
# interfaces configured with DHCP in /etc/network/interfaces.
#

IFAC=/etc/network/interfaces

iface_is_dhcp () {
	# true when iface is configured as DHCP in /etc/network/interfaces
	[ -r "$IFAC" ] && awk -v i="$1" '$1 == "iface" && $2 == i && $3 == "inet" && $4 == "dhcp" { found = 1 } END { exit !found }' "$IFAC"
}

udhcpc6_running () {
	pidfile="/var/run/udhcpc6.$1.pid"
	[ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null
}

start_dhcp6 () {
	iface="$1"
	[ -d "/sys/class/net/$iface" ] || return 0
	iface_is_dhcp "$iface" || return 0
	udhcpc6_running "$iface" && return 0
	udhcpc6 -i "$iface" -s /usr/share/udhcpc/default.script6 -l -b -p "/var/run/udhcpc6.$iface.pid" >/dev/null 2>&1 &
}

case "$1" in
  on)
	if [ -d /proc/sys/net/ipv6 ]; then
		echo 0 > /proc/sys/net/ipv6/conf/all/disable_ipv6
		echo 0 > /proc/sys/net/ipv6/conf/default/disable_ipv6
		for iface in eth0 wlan0; do
			start_dhcp6 "$iface"
		done
	fi
	;;
  off)
	killall udhcpc6 > /dev/null 2>&1
	i=0
	while pgrep -x udhcpc6 > /dev/null 2>&1 && [ "$i" -lt 50 ]; do
		sleep 0.1
		i=$((i + 1))
	done
	killall -9 udhcpc6 > /dev/null 2>&1
	rm -f /var/run/udhcpc6.*.pid
	for iface in eth0 wlan0; do
		[ -x /usr/share/udhcpc/default.script6 ] && interface="$iface" /usr/share/udhcpc/default.script6 deconfig
	done
	if [ -d /proc/sys/net/ipv6 ]; then
		echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6
		echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6
	fi
	;;
  *)
	echo "Usage: $0 {on|off}"
	exit 1
	;;
esac

exit 0
