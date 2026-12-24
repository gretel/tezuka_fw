#!/bin/sh
# Smoke-test the IPv6 toggle on a live tezuka board.
#
#   BOARD_IP=10.0.23.149 TEZUKA_ROOT_PASSWORD=... tools/test_ipv6.sh
#
# Uses the board's MQTT control topic (cmd/network/ipv6) and verifies the
# effect over SSH.
set -u

IP=${BOARD_IP:?set BOARD_IP to the board address}
PASS=0
FAIL=0

ok()  { PASS=$((PASS + 1)); echo "ok   - $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $*"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

if [ -n "${TEZUKA_ROOT_PASSWORD:-}" ]; then
	sshb() { sshpass -p "$TEZUKA_ROOT_PASSWORD" ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR -o ConnectTimeout=8 "root@$IP" "$@"; }
else
	sshb() { ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR -o ConnectTimeout=8 "root@$IP" "$@"; }
fi
mqtt_pub() { mosquitto_pub -h "$IP" -t "$1" -m "$2"; }
mqtt_state() { mosquitto_sub -h "$IP" -t "$1" -C 1 -W 5 2>/dev/null; }
v4_dns() { sshb "grep '^nameserver ' /etc/resolv.conf | grep -v ':' | sort"; }

v6_saved=$(sshb 'fw_printenv -n enable_ipv6 2>/dev/null')

restore_env() {
	case "$v6_saved" in
		yes) sshb 'fw_setenv enable_ipv6 yes; /usr/sbin/ipv6_apply.sh on' ;;
		no)  sshb 'fw_setenv enable_ipv6 no; /usr/sbin/ipv6_apply.sh off' ;;
		*)   sshb 'fw_setenv enable_ipv6; /usr/sbin/ipv6_apply.sh off' ;;
	esac
}

echo "== default.script6 DNS tagging (isolated)"
if sshb 'sh -s' <<'EOF'
set -e
TMP=$(mktemp)
printf "nameserver 192.0.2.1\n" > "$TMP"
for _ in 1 2; do
	RESOLV_CONF="$TMP" interface=eth0 search=example.test dns="2001:db8::53 2001:db8::54" /usr/share/udhcpc/default.script6 renew
done
grep -qx "nameserver 192.0.2.1" "$TMP"
grep -qx "search example.test" "$TMP"
grep -qx "nameserver 2001:db8::53" "$TMP"
grep -qx "nameserver 2001:db8::54" "$TMP"
[ "$(grep -c "2001:db8::53" "$TMP")" = 1 ]
RESOLV_CONF="$TMP" interface=eth0 /usr/share/udhcpc/default.script6 deconfig
grep -qx "nameserver 192.0.2.1" "$TMP"
! grep -q "2001:db8" "$TMP"
! grep -q "example.test" "$TMP"
! grep -q "eth0:v6" "$TMP"
rm -f "$TMP"
EOF
then
	ok "default.script6: adds, deduplicates and removes tagged DHCPv6 DNS only"
else
	bad "default.script6: isolated tagging test failed"
fi

echo "== IPv6 toggle"
v4_before=$(v4_dns)

mqtt_pub cmd/network/ipv6 on
sleep 3
check "ipv6 on: sysctl" "$(sshb 'cat /proc/sys/net/ipv6/conf/all/disable_ipv6')" 0
check "ipv6 on: env" "$(sshb 'fw_printenv -n enable_ipv6 2>/dev/null')" yes
check "ipv6 on: state topic" "$(mqtt_state state/network/ipv6)" on
if sshb 'ps | grep -q "[u]dhcpc6 .*default.script6"'; then
	ok "ipv6 on: udhcpc6 running with default.script6"
else
	bad "ipv6 on: udhcpc6 not running with default.script6"
fi
check "ipv6 on: IPv4 DNS preserved" "$(v4_dns)" "$v4_before"

mqtt_pub cmd/network/ipv6 off
sleep 3
check "ipv6 off: sysctl" "$(sshb 'cat /proc/sys/net/ipv6/conf/all/disable_ipv6')" 1
check "ipv6 off: env" "$(sshb 'fw_printenv -n enable_ipv6 2>/dev/null')" no
check "ipv6 off: state topic" "$(mqtt_state state/network/ipv6)" off
if sshb 'ps | grep -q "[u]dhcpc6"'; then
	bad "ipv6 off: udhcpc6 still running"
else
	ok "ipv6 off: udhcpc6 stopped"
fi
check "ipv6 off: IPv4 DNS preserved" "$(v4_dns)" "$v4_before"

restore_env
echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
