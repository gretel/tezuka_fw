#!/bin/sh
# Smoke-test the IPv6 and hostile-LAN hardening toggles on a live tezuka board.
#
#   BOARD_IP=10.0.23.149 TEZUKA_ROOT_PASSWORD=... tools/test_ipv6_hardening.sh
#
# Uses the board's MQTT control topics (cmd/network/ipv6, cmd/hardening/enabled)
# and verifies the effect over SSH. The hardening test arms a board-side
# watchdog first so the firewall is always reverted, even if the host loses
# connectivity mid-test. Set SKIP_HARDENING=1 to run only the IPv6 checks.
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
ssh_open() { nc -z -w2 "$IP" 22 >/dev/null 2>&1; }

v6_saved=$(sshb 'fw_printenv -n enable_ipv6 2>/dev/null')
wg_saved=$(sshb 'fw_printenv -n wireguard_enabled 2>/dev/null')

restore_env() {
	case "$v6_saved" in
		yes) sshb 'fw_setenv enable_ipv6 yes; /usr/sbin/ipv6_apply.sh on' ;;
		no)  sshb 'fw_setenv enable_ipv6 no; /usr/sbin/ipv6_apply.sh off' ;;
		*)   sshb 'fw_setenv enable_ipv6; /usr/sbin/ipv6_apply.sh off' ;;
	esac
	if [ -n "$wg_saved" ]; then
		sshb "fw_setenv wireguard_enabled $wg_saved"
	fi
}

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

if [ "${SKIP_HARDENING:-0}" = "1" ]; then
	echo "SKIP_HARDENING=1: IPv6 checks only"
	restore_env
	echo "== $PASS passed, $FAIL failed"
	[ "$FAIL" -eq 0 ]
	exit $?
fi

echo "== hardening refused without WireGuard"
sshb 'fw_setenv wireguard_enabled 0'
mqtt_pub cmd/hardening/enabled on
sleep 3
h=$(sshb 'fw_printenv -n hardening_enabled 2>/dev/null')
if [ "$h" = "1" ]; then bad "hardening refused: env stayed 1"; else ok "hardening refused: env not 1"; fi
check "hardening refused: state topic" "$(mqtt_state state/hardening/enabled)" off
check "hardening refused: policy" "$(sshb 'iptables -S INPUT | head -1')" "-P INPUT ACCEPT"
if [ -n "$wg_saved" ]; then
	sshb "fw_setenv wireguard_enabled $wg_saved"
fi

echo "== hardening on/off (watchdog-protected)"
sshb 'fw_setenv enable_ipv6; /usr/sbin/ipv6_apply.sh off
cat > /tmp/hardening_wd.sh <<"EOF"
#!/bin/sh
sleep 30
{
	echo ==iptables
	iptables -S
	echo ==ip6tables
	ip6tables -S
	echo ==sysctl
	cat /proc/sys/net/ipv6/conf/all/disable_ipv6
} > /tmp/hardening_check.txt 2>&1
/etc/init.d/S36hardening stop
fw_setenv hardening_enabled 0
EOF
chmod 755 /tmp/hardening_wd.sh
nohup /tmp/hardening_wd.sh >/dev/null 2>&1 </dev/null &'

mqtt_pub cmd/hardening/enabled on
sleep 3
if ssh_open; then
	bad "hardening on: LAN ssh blocked"
else
	ok "hardening on: LAN ssh blocked"
fi

echo "waiting for board watchdog revert..."
sleep 35
if ssh_open; then
	ok "hardening off: LAN reachable after revert"
else
	bad "hardening off: LAN unreachable after revert"
fi
sleep 2
n=$(sshb "grep -c -- '-P INPUT DROP' /tmp/hardening_check.txt 2>/dev/null")
check "hardening on: IPv4+IPv6 INPUT DROP applied" "$n" 2
check "hardening on: implicit IPv6 default on" "$(sshb "tail -1 /tmp/hardening_check.txt 2>/dev/null")" 0
check "hardening off: env" "$(sshb 'fw_printenv -n hardening_enabled 2>/dev/null')" 0
check "hardening off: IPv4 policy" "$(sshb 'iptables -S INPUT | head -1')" "-P INPUT ACCEPT"
check "hardening off: IPv6 policy" "$(sshb 'ip6tables -S INPUT | head -1')" "-P INPUT ACCEPT"
sshb 'rm -f /tmp/hardening_wd.sh /tmp/hardening_check.txt'

restore_env
echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
