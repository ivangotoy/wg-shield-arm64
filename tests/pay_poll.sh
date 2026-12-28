#!/usr/bin/env bash
# pay_poll.sh - run from the repository root. 0 = right, 1 = the fault, 2 = could not run
# No resetprop, so the screen is asked for: the screen comes on and the Google Pay
# addresses, never looked up before, come within some seconds.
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
# No resetprop. Battery checks every 5 s. A lookup is due when the
# screen comes on, and live_due really does see the screen come on.
[ "$(cut -d. -f1 /proc/uptime)" -gt 120 ] || fail "needs uptime over two minutes"
printf '#!/bin/sh\ncase "$1" in sys.boot_completed) echo 1;; debug.tracing.screen_state) cat "$RUN/screen";; esac\n' > "$WGS_GETPROP"
printf 'echo "package:com.google.android.gms uid:10123"\n' >> "$WGS_PM"
cat > "$WGS_PING" <<'PING'
#!/bin/sh
case "$*" in
    *payments-pa*) echo "PING payments-pa.googleapis.com (192.0.2.11) 56(84) bytes of data." ;;
    *) echo answer >> "$RUN/live" ;;
esac
exit 0
PING
echo 1 > "$RUN/screen"
conf "$WGS_DL/T.conf" 203.0.113.10:51820
ctl import T.conf >/dev/null && ctl set checks 5 >/dev/null &&
    ctl up T >/dev/null && [ "$(st state)" = up ] || fail tunnel
start_watch
sleep 8
check_watch
[ -s "$STATE/gpay_uid" ] && [ -f "$STATE/live_paused" ] && [ ! -e "$STATE/gpay_at" ] &&
    [ ! -e "$RUN/live" ] || fail "Battery profile"
echo 2 > "$RUN/screen"
sleep 17
check_watch
[ "$(st state)" = up ] && [ ! -e "$STATE/live_paused" ] && [ -s "$RUN/live" ] || fail "screen on"
echo "Screen on for 17 s, successful checks $(wc -l < "$RUN/live")"
fresh() { grep -q 'pref 5015 .*192.0.2.11/' "$STATE/rules.want"; }
if fresh; then echo "Lookup completed"; exit 0; fi
[ ! -e "$STATE/gpay_at" ] && ctl status >/dev/null && fresh || fail control
echo "No lookup until manual status"
exit 1
