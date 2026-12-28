#!/usr/bin/env bash
# Kill switch on, "also on errors" on, a server with an IPv6 address. A call
# suspends mobile data, then a Wi-Fi without IPv6 becomes the default network:
# state error. The watchdog has to check at its slow pace there (10 s).
# 0 = it does, 1 = a full pass every 2 s without end, 2 = could not run
[ -f service.sh ] && [ -f tests/harness.sh ] || { echo "run from the top folder of a copy"; exit 2; }
T="tests/.chk-error.$$.sh"; trap 'rm -f "$T"' EXIT
sed '/^# ---- cases/,$d' tests/harness.sh > "$T"
cat >> "$T" <<'CASE'
printf '#!/bin/sh\nexec sleep 100000\n' > "$FAKES/inotifyd"; chmod 755 "$FAKES/inotifyd"
export WGS_INOTIFYD="$FAKES/inotifyd" WGS_LIVE_EVERY=2
echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 1 > "$WGS_PROC6/wgs0/disable_ipv6"
# mobile data (netId 101) is the default network, with IPv6
echo "1030 rmnet_data0" >> "$WGS_RT_TABLES"
ip link add rmnet_data0 type veth peer name rmp && ip link set rmp up && ip link set rmnet_data0 up
ip addr add 10.9.0.2/24 dev rmnet_data0; ip route add default via 10.9.0.1 dev rmnet_data0 table 1030
ip -6 route add default dev rmnet_data0 table 1030 || { echo "no IPv6 here"; exit 2; }
ip rule del pref 31000; ip rule del pref 16000
ip rule add pref 16000 fwmark 0x10065/0x1ffff iif lo lookup 1030
ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1030
C="INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED"
echo "101 $C&NOT_SUSPENDED" > "$RUN/networks"
mkdir -p "$STATE"; conf "$WGS_DL/T.conf" '[2001:db8::7]:51820'
ctl import T.conf >/dev/null; date +%s > "$STATE/fake_hs"
ctl set ks_error 1 >/dev/null; ctl up T >/dev/null
[ "$(st state)" = up ] || { echo "no tunnel: $(st state) $(st reason)"; exit 2; }
WGS_FAST=0 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 & wd=$!
fin() { kill "$wd" 2>/dev/null; wait "$wd" 2>/dev/null; exit "$1"; }
sleep 5
echo "101 $C" > "$RUN/networks"; echo $(( $(date +%s) - 200 )) > "$STATE/fake_hs"     # the call
i=0; while [ "$i" -lt 40 ] && [ "$(st reason)" != suspended ] && ! grep -q '^done=1' "$STATE/heal" 2>/dev/null; do ctl poll >/dev/null; sleep 1; i=$((i + 1)); done
echo "during the call: $(st state) $(st reason)"
echo "101 $C
100 $C&NOT_SUSPENDED" > "$RUN/networks"
ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
ip rule del pref 31000; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
ip rule del pref 16000 lookup 1030
echo "100 $C&NOT_SUSPENDED" > "$RUN/networks"
sleep 25
echo "on the Wi-Fi: $(st state) $(st reason)"
[ "$(st state) $(st reason)" = "error endpoint_needs_ipv6" ] || fin 2
n=0; o=$(stat -c %i.%Y "$STATE/status"); e=$((SECONDS + 30))
while [ "$SECONDS" -lt "$e" ]; do c=$(stat -c %i.%Y "$STATE/status" 2>/dev/null); [ "$c" = "$o" ] || { n=$((n + 1)); o=$c; }; sleep 0.1; done
echo "full passes in 30 s: $n; left in state/: $(cd "$STATE" && ls -d suspended resumed_at heal 2>/dev/null | tr '\n' ' ')"
if [ "$n" -gt 6 ]; then echo "FAULT: a full pass every 2 s"; fin 1; fi
fin 0
CASE
bash "$T"
