#!/usr/bin/env bash
# watchdog.sh CASE - one case of the watchdog (service.sh) and the import with a
# modelled network: stand-ins for ip, inotifyd and dumpsys, no real routing.
# Run from the repository root (tests/harness.sh -k watchdog runs them all).
# 0 = right, 1 = the fault is there, 2 = could not run
fail_setup() { printf 'Cannot test: %s\n' "$*" >&2; exit 2; }
[ -f tests/harness.sh ] && [ -f sh/net.sh ] || fail_setup 'run at repository root'
RUN=$(mktemp -d "${WD_TMP:-${TMPDIR:-/tmp}}/case.XXXXXXXX") || fail_setup scratch
trap 'rm -rf "$RUN"' EXIT
REPO=$PWD
# Reuse the project's fake Android tools, environment and sample config.
# As in the harness, isolate the CLI in a user and network namespace.
[ -n "$TSH" ] || TSH=$(command -v bash)
unshare -rn true || fail_setup unshare
FAKES="$RUN/fakes"
mkdir -p "$FAKES" || fail_setup 'fakes'
sed -n '/^# ---- fakes /,/^# ---- the fake network:/p; /^conf() {/,/^}/p' tests/harness.sh > "$RUN/fixtures"
. "$RUN/fixtures" || fail_setup 'harness'
[ -x "$WGS_DUMPSYS" ] && [ -f "$MOD/ctl.sh" ] && [ "$STATE" = "$RUN/data/state" ] || fail_setup 'fixture layout'
unset WGS_HEAL_WAIT
export RUN WGS_STATE="$STATE" WGS_IP="$FAKES/ip" WGS_RESETPROP="$RUN/no-resetprop" WGS_INOTIFYD="$FAKES/inotifyd"
mkdir -p "$STATE" "$WGS_SYSNET" || fail_setup 'state'
ctl() { unshare -rn $TSH "$MOD/ctl.sh" "$@"; }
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
case "$1" in
answer-after-failure)
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
# A tunnel that has answered before. Two restarts gave no traffic.
ctl set checks 5 >/dev/null || fail_setup checks
echo wg-BG-1 > "$STATE/pingable"
echo "$(( $(date +%s) - 300 ))" > "$STATE/fake_hs"
for step in 1 2; do
    ctl status >/dev/null
    [ "$(st recover)" = "restart $step/2" ] || fail_setup "restart $step"
    # Advance only the saved recovery step's age past its 10-second budget.
    sed -i "s/^at=.*/at=$(( $(cut -d. -f1 /proc/uptime) - 12 ))/" "$STATE/heal"
done
ctl status >/dev/null
[ "$(st recover)" = failed ] || fail_setup 'no failed recovery'
date +%s > "$STATE/fake_hs"
ctl status >/dev/null
[ "$(st reason)" = no_answer ] && [ ! -e "$STATE/dead_at" ] || fail_setup 'waiting for traffic'
cat > "$WGS_PING" <<'PING'
#!/bin/sh
[ -f "$RUN/answers" ] || exit 1
echo replied >> "$RUN/replies"
PING
start_watch
sleep 13
[ "$(st recover)" = failed ] || fail_setup 'recovered without a reply'
touch "$RUN/answers"
for ((i=0;i<220;i++)); do [ -s "$STATE/alive_at" ] && break; sleep 0.1; done
[ -s "$RUN/replies" ] && [ -s "$STATE/alive_at" ] || fail_setup 'no successful live probe'
# Longer than an old 10-second maintenance pass. No manual tick or page.
sleep 13
check_watch
printf '13 seconds after the answer: %s %s %s\n' "$(st state)" "$(st reason)" "$(st recover)"
[ "$(st state)" = up ] && [ ! -f "$STATE/heal" ] && exit 0
[ "$(st recover)" = failed ] && [ "$(st reason)" = no_answer ] || fail_setup 'unexpected result'
ctl status >/dev/null && [ "$(st state)" = up ] && [ ! -f "$STATE/heal" ] || fail_setup 'manual check'
echo 'Manual check cleared failed recovery'
exit 1
;;
call-recovery)
sed -i 's/wlan0/rmnet0/g' "$RUN/netd" "$WGS_RT_TABLES"
mobile() {
    printf '100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED%s\n' "$1" > "$RUN/networks"
}
mobile '&NOT_SUSPENDED'
sed -i 's/Transports: WIFI/Transports: CELLULAR/' "$WGS_DUMPSYS"
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
# A restart is in progress when a voice call suspends the same data network.
# No change of radio type, no resetprop, no further actions from the page.
echo "$(( $(date +%s) - 300 ))" > "$STATE/fake_hs"
ctl status >/dev/null
[ "$(st recover)" = 'restart 1/2' ] || fail_setup 'first recovery step'
mobile ''
start_watch
if grep -q '^susp_tick()' sh/recover.sh; then
    [ "$(st reason)" = suspended ] || fail_setup 'call not detected'
fi
# Restore data and a fresh handshake. Both the ping and handshake now work.
printf '#!/bin/sh\nexit 0\n' > "$WGS_PING"
mobile '&NOT_SUSPENDED'
date +%s > "$STATE/fake_hs"
before=$(cat "$STATE/tick")
sleep 13
check_watch
[ "$(( $(cat "$STATE/tick") - before ))" -ge 8 ] || fail_setup 'not enough watchdog passes'
printf 'After hangup: state=%s reason=%s recovery=%s\n' "$(st state)" "$(st reason)" "$(st recover)"
if [ -f "$STATE/suspended" ] && [ -f "$STATE/heal" ] && [ "$(st reason)" = suspended ]; then exit 1; fi
[ "$(st state)" = up ] && [ -z "$(st reason)" ] && [ ! -f "$STATE/heal" ] || fail_setup 'unexpected recovery result'
exit 0
;;
dns-owner)
# A supported tunnel without DNS= uses the phone's resolver.
sed -i '/^DNS =/d' "$WGS_DL/wg-BG-1.conf"
mkdir -p "$WGS_MODULES/dnscrypt-proxy-android" "$RUN/adb/dnscrypt-proxy/state" "$WGS_IPT_DIR"
export WGS_XTLOCK="$RUN/xtables.lock"
touch "$WGS_XTLOCK"
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
[ "$(st dns)" = network ] || fail_setup 'initial resolver'
start_watch
sleep 5
# The sibling takes over DNS. Send both events service.sh watches.
echo '-A OUTPUT -p udp --dport 53 -j DNAT --to-destination 127.0.0.1:53' > "$WGS_IPT_DIR/nat"
if [ -e "$STATE/ev_ok" ]; then
    printf 'w\t%s\nd\t%s\tpaused_until\n' "$WGS_XTLOCK" "$RUN/adb/dnscrypt-proxy/state" > "$STATE/events"
fi
sleep 13
check_watch
ctl poll > "$RUN/poll" || fail_setup 'poll'
grep -qx 'watchdog=running' "$RUN/poll" && grep -qx 'state=up' "$RUN/poll" || fail_setup 'poll state'
echo "Poll and status file before manual check: $(grep '^dns=' "$RUN/poll") $(st dns)"
ctl status >/dev/null && [ "$(st dns)" = dnscrypt ] || fail_setup 'full check must detect DNSCrypt'
echo "After manual check: dns=$(st dns)"
grep -qx 'dns=dnscrypt' "$RUN/poll" && exit 0
grep -qx 'dns=network' "$RUN/poll" || fail_setup 'unexpected resolver'
exit 1
;;
dns-retry)
# The phone briefly refuses an iptables append. Reads, cleanup and
# the event feeds work throughout. Afterward nothing changes in the table
# until the module tries again.
mv "$WGS_IPT" "$WGS_IPT.real" || fail_setup 'iptables fixture'
cat > "$WGS_IPT" <<'IPT'
#!/bin/sh
case "$*" in *'-A OUTPUT -j wgs_dns')
    if [ -e "$RUN/busy" ]; then echo failed >> "$RUN/tries"; exit 1; fi
    echo retry >> "$RUN/tries" ;;
esac
exec "$0.real" "$@"
IPT
chmod +x "$WGS_IPT"
touch "$RUN/busy"
export WGS_XTLOCK="$RUN/xtables.lock"
touch "$WGS_XTLOCK"
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
start_watch
sleep 6
check_watch
[ "$(st dns)" = network ] && [ -s "$STATE/dns.bad" ] &&
    [ "$(grep -c failed "$RUN/tries")" -ge 2 ] || fail_setup 'initial redirect failure'
rm "$RUN/busy"
if [ -f "$STATE/ev_ok" ]; then
    printf 'w\t%s\n' "$WGS_XTLOCK" > "$STATE/events"
fi
sleep 14
check_watch
[ "$(st state)" = up ] || fail_setup state
echo "After the tool recovered: dns=$(st dns) retries=$(grep -c retry "$RUN/tries")"
redirected() { [ "$(st dns)" = tunnel ] && grep -qx -- '-A OUTPUT -j wgs_dns' "$WGS_IPT_DIR/nat"; }
redirected && exit 0
[ "$(st dns)" = network ] && ! grep -q retry "$RUN/tries" || fail_setup 'unexpected retry result'
ctl status >/dev/null && redirected || fail_setup 'control pass'
echo 'Manual status installed the redirect'
exit 1
;;
locked-start)
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
# ctl restart starts the service even if it could not take the lock.
[ "$(cut -d'|' -f5 "$STATE/rules.key")" = 1 ] || fail_setup 'kill switch'
mkdir "$STATE/lock" && echo $$ > "$STATE/lock/pid" || fail_setup 'hold lock'
rm -f "$STATE/tick"
$TSH "$MOD/service.sh" </dev/null > "$RUN/watch.log" 2>&1 & wd=$!
sleep 3
[ "$(cat "$STATE/watchdog.pid")" = "$wd" ] && kill -0 "$wd" || fail_setup 'startup'
rule='16000: from all fwmark 0x10065/0x1ffff iif lo lookup rmnet0'
echo '1029 rmnet0' >> "$WGS_RT_TABLES"
echo '101 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED' >> "$RUN/networks"
echo "$rule" >> "$RUN/netd"
# As with an event arriving before ip monitor subscribes, no backlog.
exec 8<>"$RUN/ip.events"
echo "$rule" >&8
exec 8>&-
sleep 3
[ -f "$STATE/lock/pid" ] && [ ! -f "$STATE/tick" ] || fail_setup 'lock lost'
both() {
    grep -q '^-4 rule add pref 5022 .*0x65/0xffff' "$1" 2>/dev/null &&
    grep -q '^-6 rule add pref 5022 .*0x65/0xffff' "$1" 2>/dev/null
}
if both "$STATE/rules.fast"; then echo 'Both captures requested under lock'; rc=0
elif [ ! -s "$STATE/monitor.pid" ]; then echo 'No monitor and no capture under lock'; rc=1
else fail_setup 'monitor present but no event processed'; fi
rm -rf "$STATE/lock"
for ((i=0;i<80;i++)); do
    if [ -s "$STATE/tick" ] && [ -s "$STATE/monitor.pid" ] && both "$STATE/rules.want"; then
        check_watch; echo 'Both captures requested after unlock'; exit "$rc"
    fi
    sleep 0.1
done
fail_setup 'normal pass after unlock'
;;
lost-router)
# An already connected dual-stack Wi-Fi loses only its IPv6 router.
# Same netId, same IPv4 default, no change to the phone's IPv6 setting.
echo 0 > "$WGS_PROC6/all/disable_ipv6"
echo 'default via fe80::1 dev wlan0 proto ra metric 1024 pref medium' > "$RUN/ra"
conf "$WGS_DL/wg-BG-1.conf" '[2001:db8::1]:51820'
ctl set checks off >/dev/null && ctl set ks_error 1 >/dev/null || fail_setup settings
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
start_watch
sleep 5
check_watch
[ "$(st state)" = up ] && [ "$(st endpoint)" = '[2001:db8::1]:51820' ] || fail_setup 'IPv6 endpoint'
rm "$RUN/ra"
if [ -f "$STATE/ev_ok" ]; then
    printf '%s\n' 'Deleted default via fe80::1 dev wlan0 table wlan0 proto ra metric 1024 pref medium' > "$RUN/ip.events"
fi
sleep 14
check_watch
ctl poll > "$RUN/poll" || fail_setup poll
echo "After loss: state=$(st state) reason=$(st reason) poll=$(grep '^state=' "$RUN/poll")"
if [ "$(st state)" = error ] && [ "$(st reason)" = endpoint_needs_ipv6 ]; then exit 0; fi
[ "$(st state)" = up ] && grep -qx 'state=up' "$RUN/poll" || fail_setup 'unexpected state'
ctl status >/dev/null && [ "$(st reason)" = endpoint_needs_ipv6 ] || fail_setup 'full check'
echo 'Manual status detects endpoint_needs_ipv6'
exit 1
;;
monitor-retry)
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
# A file watcher that exits on startup, as in netchange, and a working
# network monitor. The latter exits only once, well after startup.
printf '#!/bin/sh\necho try >> "$RUN/ino"\nexit 1\n' > "$WGS_INOTIFYD"
ctl set checks off >/dev/null || fail_setup checks
start_watch
sleep 6
check_watch
m=$(cat "$STATE/monitor.pid")
tr '\0' ' ' < "/proc/$m/cmdline" | grep -qF "$WGS_IP monitor " || fail_setup 'monitor identity'
echo "File watcher attempts: $(grep -c try "$RUN/ino" 2>/dev/null || echo 0)"
before=$(cat "$STATE/tick")
kill "$m" || fail_setup 'simulate one monitor exit'
# Wait longer than the ordinary fallback interval as well.
sleep 14
kill -0 "$wd" && [ "$(cat "$STATE/tick")" -gt "$before" ] || fail_setup 'no maintenance pass'
current=$(cat "$STATE/monitor.pid" 2>/dev/null)
if [ -n "$current" ] && [ "$current" != "$m" ]; then
    check_watch
    echo 'Network monitor restarted'
    exit 0
fi
if [ -s "$RUN/ino" ] && [ "$(wc -l < "$RUN/ino")" -ge 3 ] && ! kill -0 "$m" 2>/dev/null; then
    echo 'No replacement network monitor after 14s despite maintenance'
    exit 1
fi
fail_setup 'monitor exit or file watcher failures not observed'
;;
screen-pay)
# Battery, checks off, Google Pay on. Event feeds work, resetprop is absent.
printf '#!/bin/sh\ncase "$1" in sys.boot_completed) echo 1;; debug.tracing.screen_state) cat "$RUN/screen";; esac\n' > "$WGS_GETPROP"
printf 'echo "package:com.google.android.gms uid:10123"\n' >> "$WGS_PM"
cat > "$WGS_PING" <<'PING'
#!/bin/sh
echo "$*" >> "$RUN/pings"
echo "PING payments-pa.googleapis.com (192.0.2.10) 56(84) bytes of data."
PING
echo 1 > "$RUN/screen"
ctl import wg-BG-1.conf >/dev/null && ctl set checks off >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
start_watch
sleep 5
[ -s "$STATE/gpay_uid" ] && [ ! -f "$RUN/pings" ] || fail_setup 'expected screen off and Pay installed'
echo 2 > "$RUN/screen"
# Keep the real 60 s refresh and leave room for an old timer tick.
sleep 73
check_watch
[ "$(st state)" = up ] && [ "$(st gpay)" = 1 ] && [ "$(st checks)" = off ] || fail_setup 'settings'
echo "Pay lookups with screen on: $(grep -c payments-pa "$RUN/pings" 2>/dev/null || true)"
grep -q 'pref 5015 .*192.0.2.10/' "$STATE/rules.want" && exit 0
[ ! -s "$RUN/pings" ] || fail_setup 'unexpected ping result'
# A full pass on exactly this phone must produce the missing rule.
ctl status >/dev/null && grep -q 'pref 5015 .*192.0.2.10/' "$STATE/rules.want" || fail_setup 'control pass'
echo 'The first manual status immediately installed 5015'
exit 1
;;
wifi-validation)
# Mobile data default, a newly joined Wi-Fi still being validated by Android.
# Use the DHCP-domain example from the project's netchange fixture.
printf '%s\n' '16000: from all fwmark 0x10064/0x1ffff iif lo lookup wlan0' \
 '16000: from all fwmark 0x10065/0x1ffff iif lo lookup rmnet0' \
 '31000: from all fwmark 0x0/0xffff iif lo lookup rmnet0' > "$RUN/netd"
echo "1029 rmnet0" >> "$WGS_RT_TABLES"
cat > "$WGS_DUMPSYS" <<'DUMP'
#!/bin/sh
[ "$1" = connectivity ] || exit 0
echo '  NetworkAgentInfo{network{101}  handle{1}  ni{X CONNECTED} lp{{InterfaceName: rmnet0 Domains: null}} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_SUSPENDED&VALIDATED ]}}'
echo "  NetworkAgentInfo{network{100}  handle{1}  ni{X CONNECTED} lp{{InterfaceName: wlan0 Domains: $(cat "$RUN/domain") MTU: 1500}} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_SUSPENDED ]}}"
DUMP
echo null > "$RUN/domain"
ctl set landns 1 >/dev/null || fail_setup landns
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
[ "$(st dns_lan)" = rmnet0 ] && [[ "$(st nets)" == *wlan0/checking* ]] || fail_setup 'Wi-Fi control'
echo "Ordinary domain: $(st nets) LAN DNS=$(st dns_lan)"
# Repeat the initial classification, changing only the domain field.
echo 'Capabilities: MMS' > "$RUN/domain"
rm -f "$STATE/nets"
ctl status >/dev/null && [ "$(st state)" = up ] && [ "$(st dns)" = tunnel ] || fail_setup 'status'
echo "Other domain: $(st nets) LAN DNS=$(st dns_lan)"
if grep -q '^-A wgs_dns -o wlan0 .*--dport 53 -j DNAT' "$WGS_IPT_DIR/nat"; then
    grep -q '^-A wgs_dns -m mark --mark 0x64/0xffff -j RETURN' "$WGS_IPT_DIR/nat" && exit 0
    echo 'LAN DNS includes the unvalidated Wi-Fi, with no RETURN for its mark'
    exit 1
fi
[ "$(st dns_lan)" = rmnet0 ] || fail_setup 'unexpected LAN DNS state'
exit 0
;;
empty-s4)
# Compare one profile from cold and after a same-type switch.
# Model just S4, like tests/harness.sh tunfile. v3.1.20260812 in
# amneziawg-tools src/config.c and src/ipc-linux.h rejects a bare S4=
# and sends S4 only if present. In the corresponding kernel src/netlink.c
# only WGDEVICE_A_S4 updates transport_padding. Link deletion clears it.
unset WGS_LINKTYPE
export WGS_AWG_SYS="$RUN/awgsys" WGS_AWG="$FAKES/awg"
mkdir "$WGS_AWG_SYS" || fail_setup 'module directory'
cat > "$WGS_AWG" <<'AWG'
#!/bin/sh
case "$1" in
  setconf)
    f="$WGS_SYSNET/$2/s4"
    [ -d "$WGS_SYSNET/$2" ] || exit 1
    line=$(sed -n '/^S4[[:space:]]*=/p' "$3")
    if [ -n "$line" ]; then
        val=$(printf '%s' "${line#*=}" | tr -d '[:space:]')
        case "$val" in '') echo 'empty' >> "$RUN/refused"; exit 1 ;; *[!0-9]*) exit 1 ;; esac
        echo "$val" > "$f"
    fi ;;
  show) [ "$3" != latest-handshakes ] || echo "peer $(date +%s)" ;;
esac
exit 0
AWG
chmod 755 "$WGS_AWG"
for n in 1 2; do
    conf "$WGS_DL/wg-BG-$n.conf" "203.0.113.1$n:51820"
    value=16; [ "$n" = 1 ] || value=""
    sed -i "/^Address/a Jc = 4\nJmin = 40\nJmax = 70\nS1 = 50\nS2 = 60\nS4 = $value" "$WGS_DL/wg-BG-$n.conf"
    ctl import "wg-BG-$n.conf" >/dev/null || fail_setup 'import'
done
result() {
    if [ "$(st state)" = up ] && [ "$(st type)" = amneziawg ]; then
        cat "$WGS_SYSNET/wgs0/s4" 2>/dev/null || echo default
    elif [ "$(st reason)" = awg_setconf_failed ] && [ -s "$RUN/refused" ]; then echo rejected
    else echo unexpected; fi
}
ctl up wg-BG-2 >/dev/null || fail_setup cold
cold=$(result)
ctl down >/dev/null && ctl up wg-BG-1 >/dev/null && [ "$(result)" = 16 ] || fail_setup 'first profile'
ctl switch wg-BG-2 >/dev/null || fail_setup switch
warm=$(result)
echo "Profile 2 S4 from cold=$cold after switch=$warm"
case "$cold/$warm" in
    default/16|0/16) exit 1 ;;
    rejected/rejected) [ "$(wc -l < "$RUN/refused")" -eq 2 ] || fail_setup 'rejection'; exit 0 ;;
    default/default|0/0|default/0|0/default) exit 0 ;;
    *) fail_setup 'unrecognized comparison' ;;
esac
;;
large-import)
# The documented command-line import accepts a path in Download.
# A rejected import must not install a tunnel. If accepted, the file
# must be deletable by the CLI as the success message requests.
file="$WGS_DL/wg-BG-1.conf"
awk 'BEGIN { for (i=0;i<16384;i++) printf "# %064d\n",i }' >> "$file" || fail_setup 'large sample'
[ "$(stat -c %s "$file")" -gt 1048576 ] || fail_setup size
conf "$WGS_DL/small.conf" 203.0.113.20:51820
ctl files | grep -q '|small.conf$' && ctl delfile small.conf >/dev/null || fail_setup 'small control'
ctl files | grep -q '|wg-BG-1.conf$' && echo 'Listed in Download' || echo 'Hidden in Download'
if ! ctl import "$file" > "$RUN/result"; then
    grep -qx 'ok=0' "$RUN/result" && [ ! -e "$WGS_DATA/tunnels/wg-BG-1.conf" ] && exit 0
    fail_setup import
fi
cmp -s "$file" "$WGS_DATA/tunnels/wg-BG-1.conf" && grep -q '^note=delete the export' "$RUN/result" || fail_setup 'import confirmation'
echo 'Imported whole file and requested deletion'
ctl delfile wg-BG-1.conf > "$RUN/delete"
[ ! -e "$file" ] && grep -qx 'ok=1' "$RUN/delete" && exit 0
grep -q '^error=not a tunnel export' "$RUN/delete" && [ -f "$file" ] || fail_setup deletion
echo 'Deletion refused, export remains in Download'
exit 1
;;
call-grace)
# Recovery restart 2 is interrupted by a normal-length voice call.
sed -i 's/wlan0/rmnet0/g' "$RUN/netd" "$WGS_RT_TABLES"
sed -i 's/Transports: WIFI/Transports: CELLULAR/' "$WGS_DUMPSYS"
mobile() { printf '100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED%s\n' "$1" > "$RUN/networks"; }
mobile '&NOT_SUSPENDED'
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
echo wg-BG-1 > "$STATE/pingable"
echo 0 > "$STATE/fake_hs"
echo $(( $(cut -d. -f1 /proc/uptime) - 200 )) > "$STATE/up_since"
ctl status >/dev/null && [ "$(st recover)" = "restart 1/2" ] || fail_setup 'first restart'
# Like the project's answer-after-failure case, age only the previous step.
sed -i "s/^at=.*/at=$(( $(cut -d. -f1 /proc/uptime) - 12 ))/" "$STATE/heal"
ctl status >/dev/null && [ "$(st recover)" = "restart 2/2" ] || fail_setup 'second restart'
mobile ''
start_watch
if ! grep -q '^susp_tick()' sh/recover.sh; then
    echo "No suspension feature on this version. Ordinary recovery step $(st recover)"
    [ "$(st recover)" = "restart 2/2" ] || fail_setup 'baseline'
    exit 0
fi
[ "$(st reason)" = suspended ] || fail_setup 'no suspension'
sleep 16
check_watch
[ "$(st reason)" = suspended ] && grep -qx 'done=0' "$STATE/heal" || fail_setup 'call'
echo "Age of step at hangup = $(( $(cut -d. -f1 /proc/uptime) - $(sed -n 's/^at=//p' "$STATE/heal") )) s"
# Mobile data works again. Even the single packet sent by live_due gets a reply.
printf '#!/bin/sh\necho "$*" >> "$RUN/replies"\nexit 0\n' > "$WGS_PING"
date +%s > "$STATE/fake_hs"
mobile '&NOT_SUSPENDED'
for ((i=0;i<100;i++)); do
    [ -s "$STATE/resumed_at" ] && [ "$(st reason)" != suspended ] && break
    sleep 0.1
done
check_watch
[ -s "$STATE/resumed_at" ] && [ -s "$RUN/replies" ] || fail_setup 'hangup'
elapsed=$(( $(cut -d. -f1 /proc/uptime) - $(cat "$STATE/resumed_at") ))
echo "After resume ($elapsed s), recovery=$(st recover), state=$(st state), reason=$(st reason)"
cat "$RUN/replies"
[ "$elapsed" -lt 10 ] || fail_setup 'late observation'
if grep -q 'recovery: nothing helped' "$WGS_DATA/logs/wg-shield.log"; then exit 1; fi
[ "$(st state)" = up ] || fail_setup 'unexpected state'
exit 0
;;
backup-limit)
export WGS_IP=/bin/false
# Seed a tunnel retained across the update, as the previous CLI stored it.
f="$WGS_DL/wg-BG-1.conf"
awk 'BEGIN { for (i=0;i<16384;i++) printf "# %064d\n",i }' >> "$f" || fail_setup sample
[ "$(stat -c %s "$f")" -gt 1048576 ] || fail_setup size
t="$WGS_DATA/tunnels/wg-BG-1.conf"
mkdir -p "$WGS_DATA/tunnels" && chmod 700 "$WGS_DATA" "$WGS_DATA/tunnels" || fail_setup folder
if ! ctl import "$f" > "$RUN/import"; then
    grep -q 'larger than 1 MB' "$RUN/import" || fail_setup 'unexpected import result'
    (umask 077; cp "$f" "$t") || fail_setup 'legacy file'
fi
cmp -s "$f" "$t" && ctl list | grep -q '^tunnel=wg-BG-1 endpoint=' || fail_setup 'retained tunnel'
ctl fav add wg-BG-1 >/dev/null && ctl backup > "$RUN/backup" &&
    grep -qx backed_up=1 "$RUN/backup" || fail_setup backup
z="$WGS_BACKUP_ROOT/wg-shield-backup.zip"
unzip -tq "$z" && unzip -p "$z" wg-BG-1.conf | cmp -s "$f" - || fail_setup verification
# The documented Clear all and Restore sequence.
ctl removeall >/dev/null && [ ! -e "$t" ] || fail_setup 'clear all'
ctl restore > "$RUN/result"; rc=$?
grep -E '^(ok|imported|skipped|favorites|error)=' "$RUN/result"
if [ "$rc" = 0 ] && cmp -s "$f" "$t" && grep -qx wg-BG-1 "$WGS_DATA/favorites"; then exit 0; fi
if [ "$rc" = 1 ] && [ ! -f "$t" ] && grep -q 'larger than 1 MB' "$RUN/result"; then exit 1; fi
fail_setup 'unexpected restore result'
;;
mobile-route)
# As tests/error_pace.sh and tests/harness.sh model mobile IPv6, the
# default route names the device directly. Only this route disappears.
sed -i 's/wlan0/rmnet0/g' "$RUN/netd" "$WGS_RT_TABLES"
sed -i 's/Transports: WIFI/Transports: CELLULAR/' "$WGS_DUMPSYS"
echo '100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED&NOT_SUSPENDED' > "$RUN/networks"
echo 0 > "$WGS_PROC6/all/disable_ipv6"
echo 'default dev rmnet0 metric 1024 pref medium' > "$RUN/ra"
conf "$WGS_DL/wg-BG-1.conf" '[2001:db8::1]:51820'
ctl set checks off >/dev/null && ctl set ks_error 1 >/dev/null || fail_setup settings
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
start_watch
sleep 5
check_watch
[ "$(st state)" = up ] && [ "$(st endpoint)" = '[2001:db8::1]:51820' ] || fail_setup 'IPv6 endpoint'
rm "$RUN/ra" || fail_setup 'withdraw route'
if [ -f "$STATE/ev_ok" ]; then
    printf '%s\n' 'Deleted default dev rmnet0 table rmnet0 metric 1024 pref medium' > "$RUN/ip.events"
fi
sleep 14
check_watch
ctl poll > "$RUN/poll" || fail_setup poll
echo "After loss, state=$(st state) reason=$(st reason) poll=$(grep '^state=' "$RUN/poll")"
if [ "$(st state)" = error ] && [ "$(st reason)" = endpoint_needs_ipv6 ]; then exit 0; fi
[ "$(st state)" = up ] && grep -qx 'state=up' "$RUN/poll" || fail_setup 'unexpected state'
ctl status >/dev/null && [ "$(st reason)" = endpoint_needs_ipv6 ] || fail_setup 'full check'
echo 'Manual status detects endpoint_needs_ipv6'
exit 1
;;
pay-deadline)
# Change an unrelated setting just before Google's addresses are due.
# Leave the real 60 s period, no resetprop and a continuously lit screen.
printf 'echo "package:com.google.android.gms uid:10123"\n' >> "$WGS_PM"
cat > "$WGS_PING" <<'PING'
#!/bin/sh
case "$*" in *payments-pa.googleapis.com*)
    date +%s >> "$RUN/pay"
    echo "PING payments-pa.googleapis.com ($(cat "$RUN/answer")) 56(84) bytes of data."
    exit 0 ;;
esac
exit 1
PING
echo 192.0.2.10 > "$RUN/answer"
ctl import wg-BG-1.conf >/dev/null && ctl set checks off >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
has_rule() { grep -q "pref 5015 .*to $1/" "$STATE/rules.want"; }
has_rule 192.0.2.10 && [ -s "$RUN/pay" ] || fail_setup 'first lookup'
start_watch
sleep 48
check_watch
echo 192.0.2.11 > "$RUN/answer"
ctl set notify 0 >/dev/null || fail_setup setting
sleep 27
check_watch
[ "$(st state)" = up ] && [ "$(st notify)" = 0 ] && [ "$(st gpay)" = 1 ] || fail_setup 'changed state'
echo "Lookup times (seconds after first):"
awk 'NR==1 { a=$1 } { print $1-a }' "$RUN/pay"
has_rule 192.0.2.11 && exit 0
[ "$(wc -l < "$RUN/pay")" = 1 ] || fail_setup 'unexpected lookup result'
ctl status >/dev/null && has_rule 192.0.2.11 || fail_setup 'manual refresh'
echo 'After 75 s the second address needed a manual check'
exit 1
;;
active-import)
# The active tunnel's allowed name contains the lock file name.
name=xtables.lock
mv "$WGS_DL/wg-BG-1.conf" "$WGS_DL/$name.conf"
ctl set checks off >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl import "$name.conf" >/dev/null && ctl up "$name" >/dev/null || fail_setup 'initial tunnel'
start_watch
sleep 6
check_watch
[ "$(st endpoint)" = '203.0.113.10:51820' ] && [ "$(st state)" = up ] || fail_setup 'initial load'
conf "$WGS_DL/$name.conf" 203.0.113.20:51820
ctl import "$name.conf" | grep -q '^replaced=xtables.lock ' || fail_setup 'replace'
ctl list | grep -q '^tunnel=xtables.lock endpoint=203.0.113.20:51820' || fail_setup 'new endpoint on disk'
if [ -f "$STATE/ev_ok" ]; then
    # Close of the temporary file and move into the watched tunnel directory.
    printf 'w\t%s\t%s\ny\t%s\t%s\n' "$WGS_DATA/tunnels" "$name.conf.tmp.1234" "$WGS_DATA/tunnels" "$name.conf" > "$RUN/inotifyd.events"
fi
sleep 14
check_watch
echo "After import of 203.0.113.20:51820, active=$(st endpoint)"
[ "$(st endpoint)" = '203.0.113.20:51820' ] && exit 0
[ "$(st endpoint)" = '203.0.113.10:51820' ] && [ -f "$STATE/ev_ok" ] || fail_setup 'unexpected endpoint or missing feed'
ctl status >/dev/null && [ "$(st endpoint)" = '203.0.113.20:51820' ] || fail_setup 'manual reload'
echo 'Manual status loads replacement'
exit 1
;;
call-error)
# tests/error_pace.sh, with restart 1 already in progress when the call starts.
export WGS_FAST=0
sed -i 's/wlan0/rmnet0/g' "$RUN/netd" "$WGS_RT_TABLES"
sed -i 's/Transports: WIFI/Transports: CELLULAR/' "$WGS_DUMPSYS"
echo '100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED&NOT_SUSPENDED' > "$RUN/networks"

echo '1030 wlan0' >> "$WGS_RT_TABLES"
echo 0 > "$WGS_PROC6/all/disable_ipv6"
echo 'default dev rmnet0 metric 1024 pref medium' > "$RUN/ra"
conf "$WGS_DL/wg-BG-1.conf" '[2001:db8::1]:51820'
ctl set ks_error 1 >/dev/null || fail_setup 'error policy'
ctl import wg-BG-1.conf >/dev/null && ctl set gpay 0 >/dev/null &&
    ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'

echo 0 > "$STATE/fake_hs"
echo $(( $(cut -d. -f1 /proc/uptime) - 200 )) > "$STATE/up_since"
ctl status >/dev/null && [ "$(st recover)" = "restart 1/2" ] || fail_setup 'first restart'
sed -i 's/&NOT_SUSPENDED//' "$RUN/networks"
start_watch
sleep 27
check_watch
echo "During call state=$(st state) reason=$(st reason) recovery=$(st recover)"
if grep -q '^susp_tick()' sh/recover.sh; then
    [ "$(st reason)" = suspended ] || fail_setup 'suspension'
else
    [ "$(st recover)" = failed ] || fail_setup 'expected old recovery to run out'
fi
# The new default Wi-Fi has no IPv6. Notify the watchdog about the new rules.
echo '101 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED&NOT_SUSPENDED' > "$RUN/networks"
sed 's/rmnet0/wlan0/g;s/0x10064/0x10065/g' "$RUN/netd" > "$RUN/next"
mv "$RUN/next" "$RUN/netd"
cat "$RUN/netd" > "$RUN/ip.events"
sleep 17
check_watch
[ "$(st state) $(st reason)" = 'error endpoint_needs_ipv6' ] && [ ! -e "$STATE/suspended" ] && [ ! -e "$STATE/resumed_at" ] || fail_setup 'IPv4 Wi-Fi'
n=0; o=$(stat -c %i.%Y "$STATE/status"); e=$((SECONDS + 30))
while [ "$SECONDS" -lt "$e" ]; do
    c=$(stat -c %i.%Y "$STATE/status") || fail_setup status
    [ "$c" = "$o" ] || { n=$((n + 1)); o=$c; }
    sleep 0.1
done
check_watch
[ "$(st reason)" = endpoint_needs_ipv6 ] && [ "$n" -gt 0 ] || fail_setup 'error pace'
echo "Full passes in 30 s: $n. Recovery file: $(grep '^done=' "$STATE/heal" 2>/dev/null)"
[ "$n" -gt 6 ] || exit 0
grep -qx 'done=0' "$STATE/heal" || fail_setup 'unexpected cause'
exit 1
;;
pay-new-network)
# Battery profile: looked up on Wi-Fi, the screen goes off, the phone moves to
# mobile data, the screen comes on within 60 s of that lookup.
printf '#!/bin/sh\ncase "$1" in sys.boot_completed) echo 1;; debug.tracing.screen_state) cat "$RUN/screen";; esac\n' > "$WGS_GETPROP"
printf 'echo "package:com.google.android.gms uid:10123"\n' >> "$WGS_PM"
cat > "$WGS_PING" <<'PING'
#!/bin/sh
case "$*" in *payments-pa*) echo x >> "$RUN/pay"; echo "PING payments-pa.googleapis.com (192.0.2.10) 56(84) bytes of data." ;; esac
exit 0
PING
# resetprop -w NAME VALUE: returns when the property is no longer VALUE
cat > "$RUN/resetprop" <<'RP'
#!/bin/sh
[ "$2" = debug.tracing.screen_state ] || exec sleep 300
while [ "$(cat "$RUN/screen")" = "$3" ]; do sleep 0.2; [ -d "$RUN" ] || exit; done
RP
chmod 755 "$RUN/resetprop"; export WGS_RESETPROP="$RUN/resetprop"
echo "1029 rmnet0" >> "$WGS_RT_TABLES"
net() { cut -s -d" " -f2 "$STATE/gpay_at" 2>/dev/null; }     # the network of the last lookup
up() { cut -d. -f1 /proc/uptime; }
echo 2 > "$RUN/screen"
ctl import wg-BG-1.conf >/dev/null && ctl up wg-BG-1 >/dev/null && [ "$(st state)" = up ] || fail_setup 'initial tunnel'
start_watch
sleep 2
wifi=$(net); [ -n "$wifi" ] && [ -s "$RUN/pay" ] || fail_setup 'lookup on Wi-Fi'
echo 1 > "$RUN/screen"; sleep 2
sed -i 's/wlan0/rmnet0/; s/0x10064/0x10065/' "$RUN/netd"
printf '%s\n' '31000: from all fwmark 0x0/0xffff iif lo lookup rmnet0' > "$RUN/ip.events"
sleep 14
check_watch
[ "$(st state)" = up ] && [ "$(st default_net)" = rmnet0 ] || fail_setup "network change ($(st state) $(st default_net))"
[ "$(net)" = "$wifi" ] || fail_setup 'looked up with the screen off'
on=$(up); echo 2 > "$RUN/screen"
echo "screen on $(( on - $(cut -d' ' -f1 "$STATE/gpay_at") )) s after the Wi-Fi lookup"
for ((i=0;i<160;i++)); do [ -n "$(net)" ] && [ "$(net)" != "$wifi" ] && { echo "looked up for mobile data after $(( $(up) - on )) s"; exit 0; }; sleep 0.1; done
check_watch
[ "$(st state)" = up ] || fail_setup state
ctl status >/dev/null; [ "$(net)" != "$wifi" ] || fail_setup 'control pass'
echo 'Not looked up for mobile data 16 s after the screen came on; a manual status does it at once'
exit 1
;;
*) fail_setup "no such case: $1" ;;
esac
