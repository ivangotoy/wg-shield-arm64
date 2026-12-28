#!/usr/bin/env bash
# route_return.sh - run from the repository root. 0 = right, 1 = the fault, 2 = could not run
# An IPv6 server, kill switch on errors: mobile data loses its IPv6 default for a
# moment during restart 2. The recovery goes on when the route is back.
fail() { echo "Cannot test $*" >&2; exit 2; }
[ -f tests/harness.sh ] && [ -f sh/net.sh ] || fail "outside repository"
if [ "$1" != inner ]; then
    unshare -rn -m true || fail namespaces
    unshare -rn -m bash "$0" inner
    exit $?
fi
umask 077
RUN=$(mktemp -d "${WD_TMP:-${TMPDIR:-/tmp}}/phone.XXXXXXXX") || fail scratch
wd= clk=
cleanup() {
    for p in "$wd" "$clk"; do
        [ -z "$p" ] || { kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; }
    done
    rm -rf "$RUN"
}
trap cleanup EXIT
REPO=$PWD
[ -n "$TSH" ] || TSH=$(command -v bash)      # may be two words: "busybox sh"
FAKES="$RUN/fakes"
mkdir "$FAKES" || fail fakes
sed -n '/^# ---- fakes /,/^# ---- the fake network:/p; /^conf() {/,/^}/p' tests/harness.sh > "$RUN/fixtures"
. "$RUN/fixtures" || fail fixture
[ "$STATE" = "$RUN/data/state" ] && [ -f "$MOD/ctl.sh" ] && declare -F conf >/dev/null || fail layout
unset WGS_HEAL_WAIT
export RUN WGS_STATE="$STATE" WGS_IP=/bin/false WGS_RESETPROP="$RUN/no-resetprop" WGS_INOTIFYD="$FAKES/inotifyd"
mkdir -p "$STATE" "$WGS_SYSNET" || fail state
ctl() { $TSH "$MOD/ctl.sh" "$@"; }
st() { sed -n "s/^$1=//p" "$STATE/status" 2>/dev/null; }
# The same on-disk phone as tests/watchdog.sh, also usable on the earlier release.
export WGS_IP="$FAKES/ip"
cat > "$WGS_IP" <<'IP'
#!/bin/bash
case "$1" in
 monitor|-) exec 7<>"$RUN/${0##*/}.events"; while IFS= read -r msg <&7; do printf '%s\n' "$msg"; done; exit ;;
 -6) fam=6; shift ;;
 -4) fam=4; shift ;;
esac
fam=${fam:-4}
link="$WGS_SYSNET/wgs0"
case "$*" in
 'link show wgs0') [ -d "$link" ] || exit 1; echo '10: wgs0: <UP,LOWER_UP>' ;;
 'link add wgs0 '*) mkdir "$link" ;;
 'link del wgs0') rm -rf "$link" ;;
 'rule') [ "$fam" = 4 ] && cat "$RUN/netd"
    awk -v f="-$fam" '$1==f {print $5 ": from all " substr($0,index($0,"iif lo"))}' "$WGS_STATE/rules.want" 2>/dev/null; exit 0 ;;
 'rule del '*) exit 2 ;;
 'route show table 1028 default') [ "$fam" = 6 ] && cat "$RUN/ra" 2>/dev/null ;;
 'route show table 51820') if [ "$fam" = 4 ]; then
    [ ! -d "$link" ] || echo 'default dev wgs0'
    echo 'unreachable default metric 4096'
    fi ;;
esac
IP
cp "$WGS_IP" "$WGS_INOTIFYD" && chmod 755 "$WGS_IP" "$WGS_INOTIFYD" || fail feeds
mkfifo "$RUN/ip.events" "$RUN/inotifyd.events" || fail fifo
printf '%s\n' '16000: from all fwmark 0x10064/0x1ffff iif lo lookup wlan0' '31000: from all fwmark 0x0/0xffff iif lo lookup wlan0' > "$RUN/netd"
date +%s > "$STATE/fake_hs"
start_watch() {
    $TSH "$MOD/service.sh" </dev/null > "$RUN/watch.log" 2>&1 & wd=$!
    for ((i=0;i<80;i++)); do
        if [ -s "$STATE/tick" ] && [ -s "$STATE/monitor.pid" ]; then return; fi
        sleep 0.1
    done
    fail startup
}
check_watch() {
    kill -0 "$wd" && kill -0 "$(cat "$STATE/monitor.pid")" || fail watchdog
    if grep -q '^on_event()' service.sh; then [ -f "$STATE/ev_ok" ] || fail events; fi
}
# A brief loss of the IPv6 default on the same mobile network during restart 2.
sed -i s/wlan0/rmnet0/g "$RUN/netd" "$WGS_RT_TABLES"
sed -i 's/Transports: WIFI/Transports: CELLULAR/' "$WGS_DUMPSYS"
echo '100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED&NOT_SUSPENDED' > "$RUN/networks"
echo 0 > "$WGS_PROC6/all/disable_ipv6"
route='default dev rmnet0 table rmnet0 metric 1024 pref medium'
echo "$route" > "$RUN/ra"
conf "$WGS_DL/T.conf" '[2001:db8::1]:51820'
ctl set checks off >/dev/null && ctl set ks_error 1 >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl import T.conf >/dev/null && ctl up T >/dev/null && [ "$(st state)" = up ] || fail tunnel
echo 0 > "$STATE/fake_hs"
echo $(( $(cut -d. -f1 /proc/uptime) - 200 )) > "$STATE/up_since"
ctl status >/dev/null && [ "$(st recover)" = "restart 1/2" ] || fail restart1
sed -i "s/^at=.*/at=$(( $(cut -d. -f1 /proc/uptime) - 12 ))/" "$STATE/heal"
ctl status >/dev/null && [ "$(st recover)" = "restart 2/2" ] || fail restart2
rm "$RUN/ra" || fail loss
start_watch
# Wait for the second startup pass so it cannot hide a missed event.
first=$(cat "$STATE/tick")
for ((i=0;i<60;i++)); do
    [ "$(cat "$STATE/tick")" -gt "$first" ] 2>/dev/null && break
    sleep 0.1
done
check_watch
[ "$i" -lt 60 ] && [ "$(st reason)" = endpoint_needs_ipv6 ] &&
    grep -qx 'done=0' "$STATE/heal" && [ ! -e "$STATE/loaded" ] || fail error
echo "$route" > "$RUN/ra"
back=$SECONDS
if [ -f "$STATE/ev_ok" ]; then printf '%s\n' "$route" > "$RUN/ip.events"; fi
# A working peer answers one second after the interface is loaded again.
for ((i=0;i<145;i++)); do [ -s "$STATE/loaded" ] && break; sleep 0.1; done
[ -s "$STATE/loaded" ] || fail reload
delay=$((SECONDS-back))
sleep 1
date +%s > "$STATE/fake_hs"
sleep 3
check_watch
log="$WGS_DATA/logs/wg-shield.log"
printf 'Route return to reload %ss, state=%s recover=%s\n' "$delay" "$(st state)" "$(st recover)"
grep -E 'recovery: (nothing helped|T answers again)|notification:' "$log"
if grep -q 'recovery: nothing helped' "$log" && grep -q 'notification: T does not answer' "$log"; then exit 1; fi
[ "$(st state)" = up ] && [ ! -e "$STATE/heal" ] || fail recovery
exit 0
