#!/usr/bin/env bash
# A pause has to end about when its time is over, also when the phone slept
# meanwhile. In sleep /proc/uptime goes on and the timer of "read -t" does not:
# played here with a file over /proc/uptime that jumps forward.
# 0 = ends within 25 s of awake time, 1 = goes on, 2 = could not run
[ -f service.sh ] && [ -f tests/harness.sh ] || { echo "run from the top folder of a copy"; exit 2; }
T="tests/.chk-pause.$$.sh"; trap 'rm -f "$T"' EXIT
sed '/^# ---- cases/,$d' tests/harness.sh > "$T"
cat >> "$T" <<'CASE'
UP="$RUN/uptime"; echo 0 > "$RUN/off"
upt() { local e=${EPOCHREALTIME/[.,]/}; printf '%d.%02d 1000.00\n' $(( 500000 + (e - U0) / 1000000 + $(<"$RUN/off") )) $(( (e - U0) / 10000 % 100 )); }
U0=${EPOCHREALTIME/[.,]/}; upt > "$UP"
mount --bind "$UP" /proc/uptime 2>/dev/null || { echo "cannot replace /proc/uptime here"; exit 2; }
( while :; do upt 1<> "$UP"; sleep 0.05; done ) & clk=$!
printf '#!/bin/sh\nexec sleep 100000\n' > "$FAKES/inotifyd"; chmod 755 "$FAKES/inotifyd"
export WGS_INOTIFYD="$FAKES/inotifyd"
mkdir -p "$STATE"; conf "$WGS_DL/T.conf" 203.0.113.7:51820
ctl import T.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up T >/dev/null
WGS_FAST=0 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 & wd=$!
fin() { kill "$wd" "$clk" 2>/dev/null; wait "$wd" 2>/dev/null; exit "$1"; }
sleep 6; [ "$(st state)" = up ] || { echo "no tunnel: $(st state) $(st reason)"; fin 2; }
ctl pause 3 >/dev/null; sleep 6
[ "$(st state)" = paused ] || { echo "no pause: $(st state)"; fin 2; }
echo "paused, sleeping 172 s of the 180"; echo 172 > "$RUN/off"
sleep 4; i=0
while [ "$i" -lt 25 ] && [ "$(st state)" = paused ]; do sleep 1; i=$((i + 1)); done
read -r now _ < /proc/uptime; end=$(cat "$STATE/pause_until" 2>/dev/null)
echo "after $i s: state $(st state), an app goes over $(route_of)${end:+, the pause was over $(( ${now%.*} - end )) s ago}"
if [ "$(st state)" = paused ]; then echo "FAULT: the pause goes on"; fin 1; fi
echo "the pause ended"; fin 0
CASE
if unshare -n -m --map-auto --map-root-user true 2>/dev/null; then
    WGS_IN_NS=1 WGS_UIDS=1 unshare -n -m --map-auto --map-root-user bash "$T"
elif unshare -rn -m true 2>/dev/null; then WGS_IN_NS=1 unshare -rn -m bash "$T"
else echo "no namespaces here"; exit 2; fi
