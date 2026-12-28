#!/usr/bin/env bash
# Checks off: a handshake that ran out while the phone slept is noticed soon after
# it wakes. In sleep /proc/uptime goes on and the timer of "read -t" does not:
# played here with a file over /proc/uptime that jumps forward.
# 0 = right, 1 = the fault is there, 2 = could not run
fail_setup() { printf 'Cannot test: %s\n' "$*" >&2; exit 2; }
[ -f tests/harness.sh ] && [ -f sh/net.sh ] || fail_setup 'run at repository root'
RUN=$(mktemp -d "${WD_TMP:-${TMPDIR:-/tmp}}/case.XXXXXXXX") || fail_setup scratch
trap 'rm -rf "$RUN"' EXIT
REPO=$PWD
# Reuse the project's fake Android tools, environment and sample config.
# As in the harness, isolate the CLI in a user and network namespace.
[ -n "$TSH" ] || TSH=$(command -v bash)
if [ "$1" != inner ]; then
    unshare -rn -m true || fail_setup unshare
    unshare -rn -m bash "$0" inner
    exit $?
fi
FAKES="$RUN/fakes"
mkdir -p "$FAKES" || fail_setup 'fakes'
sed -n '/^# ---- fakes /,/^# ---- the fake network:/p; /^conf() {/,/^}/p' tests/harness.sh > "$RUN/fixtures"
. "$RUN/fixtures" || fail_setup 'harness'
[ -x "$WGS_DUMPSYS" ] && [ -f "$MOD/ctl.sh" ] && [ "$STATE" = "$RUN/data/state" ] || fail_setup 'fixture layout'
unset WGS_HEAL_WAIT
export RUN WGS_STATE="$STATE" WGS_IP="$FAKES/ip" WGS_RESETPROP="$RUN/no-resetprop" WGS_INOTIFYD="$FAKES/inotifyd"
mkdir -p "$STATE" "$WGS_SYSNET" || fail_setup 'state'
ctl() { $TSH "$MOD/ctl.sh" "$@"; }
st() { sed -n "s/^$1=//p" "$STATE/status" 2>/dev/null; }
conf "$WGS_DL/wg-BG-1.conf" 203.0.113.10:51820
# Model netd's listing and link lifetime on disk. No host routing operations.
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
cp "$WGS_IP" "$WGS_INOTIFYD"
chmod 755 "$WGS_IP" "$WGS_INOTIFYD"
mkfifo "$RUN/ip.events" "$RUN/inotifyd.events" || fail_setup fifo
printf '%s\n' '16000: from all fwmark 0x10064/0x1ffff iif lo lookup wlan0' '31000: from all fwmark 0x0/0xffff iif lo lookup wlan0' > "$RUN/netd"
date +%s > "$STATE/fake_hs"
wd=
cleanup() {
    if [ -n "$wd" ]; then
        kill "$wd" 2>/dev/null
        wait "$wd" 2>/dev/null
    fi
    if [ -n "$clk" ]; then kill "$clk"; wait "$clk" 2>/dev/null; fi
    rm -rf "$RUN"
}
trap cleanup EXIT
start_watch() {
    rm -f "$STATE/tick"
    $TSH "$MOD/service.sh" </dev/null > "$RUN/watch.log" 2>&1 & wd=$!
    for ((i=0;i<80;i++)); do
        if [ -s "$STATE/tick" ] && [ -s "$STATE/monitor.pid" ]; then return 0; fi
        sleep 0.1
    done
    fail_setup 'watchdog startup'
}
check_watch() {
    kill -0 "$wd" && kill -0 "$(cat "$STATE/monitor.pid")" || fail_setup 'watchdog stopped'
}

# Model sleep as tests/pause_sleep.sh does, with matching wall-clock time.
UP="$RUN/uptime"
echo 0 > "$RUN/off"
upt() { local e=${EPOCHREALTIME/[.,]/}; printf '%d.%02d 1000.00\n' $(( 500000 + (e-U0)/1000000 + $(<"$RUN/off") )) $(( (e-U0)/10000%100 )); }
[ -n "$EPOCHREALTIME" ] || fail_setup 'needs bash with EPOCHREALTIME'
U0=${EPOCHREALTIME/[.,]/}; upt > "$UP"
mount --bind "$UP" /proc/uptime || fail_setup 'clock in private mount namespace'
( while :; do upt 1<> "$UP"; sleep 0.05; done ) & clk=$!
mkdir "$RUN/bin"
cat > "$RUN/bin/date" <<'CLOCK'
#!/bin/bash
if [ "$1" = +%s ]; then echo $(( $(/bin/date +%s) + $(<"$RUN/off") )); else exec /bin/date "$@"; fi
CLOCK
chmod 755 "$RUN/bin/date"
export PATH="$RUN/bin:$PATH"
sed -i '/^DNS =/d' "$WGS_DL/wg-BG-1.conf"
ctl set checks off >/dev/null || fail_setup settings
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'

start_watch
sleep 6
check_watch
[ "$(st state)" = up ] && [ "$(st checks)" = off ] || fail_setup 'initial state'
echo 240 > "$RUN/new"; mv "$RUN/new" "$RUN/off"
sleep 15
check_watch
age=$(( $(date +%s) - $(cat "$STATE/fake_hs") ))
[ "$age" -ge 260 ] && [ "$(cut -d. -f1 /proc/uptime)" -ge 500260 ] || fail_setup 'sleep'
echo "15 s after waking, handshake age $age s, state=$(st state) recovery=$(st recover)"
restarted() { grep -q 'recovery: .*restart 1 of' "$WGS_DATA/logs/wg-shield.log"; }
restarted && exit 0
[ "$(st state)" = up ] && ctl status >/dev/null && restarted || fail_setup 'manual check'
echo 'Manual status starts recovery'
exit 1
