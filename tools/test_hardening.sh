#!/bin/sh
# Smoke-test the hostile-LAN hardening toggle on a live tezuka board.
#
#   BOARD_IP=10.0.23.149 TEZUKA_ROOT_PASSWORD=... tools/test_hardening.sh
#
# Uses the board's MQTT control topic (cmd/hardening/enabled) and verifies
# the effect over SSH. The hardening test arms a board-side watchdog first
# so the firewall is always reverted, even if the host loses connectivity
# mid-test; it is skipped unless the board has a WireGuard handshake younger
# than 180 s (the runtime enable gate).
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
port_open() { nc -z -w2 "$IP" "$1" >/dev/null 2>&1; }
ssh_open() { port_open 22; }

wg_saved=$(sshb 'fw_printenv -n wireguard_enabled 2>/dev/null')

restore_wg_env() {
	if [ -n "$wg_saved" ]; then
		sshb "fw_setenv wireguard_enabled $wg_saved"
	else
		sshb 'fw_setenv wireguard_enabled'
	fi
}

echo "== hardening refused without WireGuard"
sshb 'fw_setenv wireguard_enabled 0'
mqtt_pub cmd/hardening/enabled on
sleep 3
h=$(sshb 'fw_printenv -n hardening_enabled 2>/dev/null')
if [ "$h" = "1" ]; then bad "hardening refused: env stayed 1"; else ok "hardening refused: env not 1"; fi
check "hardening refused: state topic" "$(mqtt_state state/hardening/enabled)" off
check "hardening refused: policy" "$(sshb 'iptables -S INPUT | head -1')" "-P INPUT ACCEPT"
restore_wg_env

echo "== hardening on/off (watchdog-protected)"
if ! sshb 'n=$(date +%s); hs=$(wg show wg0 dump 2>/dev/null | tail -n +2 | head -1 | cut -f5); [ -n "$hs" ] && [ "$hs" -gt 0 ] && [ $((n - hs)) -le 180 ]'; then
	echo "SKIP hardening on/off: no WireGuard handshake within 180s (runtime enable would be refused)"
	restore_wg_env
	echo "== $PASS passed, $FAIL failed"
	[ "$FAIL" -eq 0 ]
	exit $?
fi
sshb 'cat > /tmp/hardening_wd.sh <<"EOF"
#!/bin/sh
sleep 30
{
	echo ==iptables
	iptables -S
	echo ==ip6tables
	ip6tables -S
} > /tmp/hardening_check.txt 2>&1
/etc/init.d/S36hardening stop
fw_setenv hardening_enabled 0
[ -x /usr/sbin/ipv6_apply.sh ] && [ -z "$(fw_printenv -n enable_ipv6 2>/dev/null)" ] && /usr/sbin/ipv6_apply.sh off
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
if port_open 80; then
	bad "hardening on: LAN HTTP blocked"
else
	ok "hardening on: LAN HTTP blocked"
fi
if port_open 1883; then
	bad "hardening on: LAN MQTT blocked"
else
	ok "hardening on: LAN MQTT blocked"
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
ports_bad=$(sshb 'sh -s' <<'EOF'
for p in 22 80 443 1883 9001 9002 30431 8080 8765 8766; do
	n=$(grep -cE -- "-A INPUT -i wg0 .*--dport $p .*-j ACCEPT" /tmp/hardening_check.txt 2>/dev/null)
	[ "$n" = 2 ] || printf "%s=%s " "$p" "$n"
done
EOF
)
check "hardening on: wg0 allowlist ports in IPv4+IPv6" "$ports_bad" ""
check "hardening off: env" "$(sshb 'fw_printenv -n hardening_enabled 2>/dev/null')" 0
check "hardening off: IPv4 policy" "$(sshb 'iptables -S INPUT | head -1')" "-P INPUT ACCEPT"
check "hardening off: IPv6 policy" "$(sshb 'ip6tables -S INPUT | head -1')" "-P INPUT ACCEPT"
sshb 'rm -f /tmp/hardening_wd.sh /tmp/hardening_check.txt'

restore_wg_env
echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
