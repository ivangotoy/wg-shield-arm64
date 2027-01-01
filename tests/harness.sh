#!/usr/bin/env bash
# WG Shield Arm64 - offline test harness (Linux PC, no phone, no root).
#
# Runs the module's own scripts inside a private user + network namespace
# (unshare -n --map-auto, else -rn: uid 0 and CAP_NET_ADMIN there, nothing
# outside is touched).
# netd is imitated with its rules (16000 explicit network, 31000 default
# network) and a table per network; the tunnel link is a veth
# (WGS_LINKTYPE), the handshake comes from $STATE/fake_hs. Android tools
# (getprop, dumpsys, pm, ping, su, cmd) are small fakes.
#
#   bash tests/harness.sh            run every case
#   bash tests/harness.sh -k NAME    run the cases whose name contains NAME
#   WGS_TEST_BB=/path/busybox bash tests/harness.sh   the same with busybox ash
#   WGS_TEST_SH=/path/mksh bash tests/harness.sh      the same with mksh (the
#                                     WebUI's shell; host tools for applets)
#
# Scratch goes to tests/.run (ext4 next to the repo), removed at the start.
set -u
REPO=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
if [ "${WGS_IN_NS:-}" != 1 ]; then
    command -v unshare >/dev/null || { echo "unshare (util-linux) is needed"; exit 2; }
    command -v ip >/dev/null || { echo "ip (iproute2) is needed"; exit 2; }
    # --map-auto maps the subuid range too: netd-style uidrange rules (5014)
    # need the uids to exist in the namespace; without it they are refused
    if unshare -n --map-auto --map-root-user true 2>/dev/null; then
        exec env WGS_IN_NS=1 WGS_UIDS=1 unshare -n --map-auto --map-root-user bash "$0" "$@"
    fi
    exec env WGS_IN_NS=1 unshare -rn bash "$0" "$@"
fi
FILTER=""; [ "${1:-}" = -k ] && FILTER=${2:-}
# WGS_TEST_BB=/path/to/busybox: run the scripts with busybox ash and its
# applets (unzip, gzip, ...) like KernelSU does; default: bash + host tools
TSH=$(command -v bash)
[ -n "${WGS_TEST_BB:-}" ] && TSH="$WGS_TEST_BB sh"
[ -n "${WGS_TEST_SH:-}" ] && TSH=$WGS_TEST_SH

RUN="$REPO/tests/.run"
# a run killed midway leaves its watchdog and network watch running on this
# folder; they would act on the new run's files: stop them first. Only
# what runs from its module/ or fakes/ is stopped, so a `tail -f` on a log
# in here is left alone
stale=""
for p in /proc/[0-9]*; do
    case "$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)" in
        *"$RUN/module/"*|*"$RUN/fakes/"*) stale="$stale ${p#/proc/}" ;;
    esac
done
if [ -n "$stale" ]; then
    kill $stale 2>/dev/null
    # they clean up on TERM: let them finish before the folder goes
    i=0; while [ "$i" -lt 30 ] && kill -0 $stale 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
    kill -9 $stale 2>/dev/null
fi
rm -rf "$RUN"; mkdir -p "$RUN"
FAKES="$RUN/fakes"; mkdir -p "$FAKES"

# ---- fakes ---------------------------------------------------------------------
cat > "$FAKES/getprop" <<'EOF'
#!/bin/sh
case "$1" in sys.boot_completed) echo 1 ;; debug.tracing.screen_state) echo 2 ;; esac
EOF
# dumpsys connectivity: one line per network in $RUN/networks ("<netId> <caps>")
cat > "$FAKES/dumpsys" <<EOF
#!/bin/sh
[ "\$1" = connectivity ] || exit 0
while read -r n c; do echo "  NetworkAgentInfo{network{\$n}  handle{1}  ni{X CONNECTED}  nc{[ Transports: WIFI Capabilities: \$c LinkUpBandwidth>=1Kbps ]}"; done < "$RUN/networks"
EOF
echo "100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" > "$RUN/networks"
printf '#!/bin/sh\necho "package:com.android.captiveportallogin uid:10050"\n' > "$FAKES/pm"
printf '#!/bin/sh\nexit 1\n' > "$FAKES/ping"
printf '#!/bin/sh\nexit 0\n' > "$FAKES/su"
# cmd: notes each call in $RUN/cmd.log; "cmd wifi status" prints $RUN/wifi_status
# (written by wifi_st in AOSP WifiShellCommand's format, case trust_wifi)
cat > "$FAKES/cmd" <<'EOF'
#!/bin/sh
echo "$*" >> "@RUN@/cmd.log"
[ "$1 $2" = "wifi status" ] && [ -f "@RUN@/wifi_status" ] && cat "@RUN@/wifi_status"
exit 0
EOF
sed -i "s#@RUN@#$RUN#g" "$FAKES/cmd"
# iptables: the rules as "-A CHAIN ..." lines in $WGS_IPT_DIR/<table>
# (exact text match for -C / -D, chains with -N; enough for the DNS chain)
cat > "$FAKES/iptables" <<'EOF'
#!/bin/sh
[ "$1" = -w ] && shift
t=filter; [ "$1" = -t ] && { t=$2; shift 2; }
mkdir -p "$WGS_IPT_DIR"; f="$WGS_IPT_DIR/$t"; touch "$f"
op=$1; ch=$2; shift 2; r="-A $ch $*"; r=${r% }
has() { grep -qx -- "-N $ch" "$f"; }
case "$op" in
    -N) has && exit 1; echo "-N $ch" >> "$f" ;;
    -F) has || exit 1; grep -v -- "^-A $ch " "$f" > "$f.n"; mv "$f.n" "$f" ;;
    -X) has || exit 1; grep -q -- "^-A $ch " "$f" && exit 1; grep -q -- "-j $ch\$" "$f" && exit 1
        grep -vx -- "-N $ch" "$f" > "$f.n"; mv "$f.n" "$f" ;;
    -A) [ "$ch" = OUTPUT ] || [ "$ch" = POSTROUTING ] || has || exit 1; echo "$r" >> "$f" ;;
    -I) [ "$ch" = OUTPUT ] || has || exit 1; { echo "$r"; cat "$f"; } > "$f.n"; mv "$f.n" "$f" ;;
    -C) grep -qxF -- "$r" "$f" ;;
    -D) grep -qxF -- "$r" "$f" || exit 1
        awk -v l="$r" '!d && $0 == l { d = 1; next } { print }' "$f" > "$f.n"; mv "$f.n" "$f" ;;
    -S) has || exit 1; grep -- "^-A $ch " "$f" ;;
    *) exit 2 ;;
esac
EOF
# ip6tables: the same, in $WGS_IPT_DIR/v6
printf '#!/bin/sh\nWGS_IPT_DIR="$WGS_IPT_DIR/v6" exec "%s" "$@"\n' "$FAKES/iptables" > "$FAKES/ip6tables"
# iptables-save -t TABLE: chains as ":NAME - [0:0]", then the rules
cat > "$FAKES/iptables-save" <<'XEOF'
#!/bin/sh
t=filter; [ "$1" = -t ] && t=$2
f="$WGS_IPT_DIR/$t"
echo "*$t"
[ -f "$f" ] && { sed -n 's/^-N \(.*\)/:\1 - [0:0]/p' "$f"; grep -- '^-A ' "$f"; }
echo COMMIT
XEOF
printf '#!/bin/sh\nWGS_IPT_DIR="$WGS_IPT_DIR/v6" exec "%s" "$@"\n' "$FAKES/iptables-save" > "$FAKES/ip6tables-save"
# ip as on the phone: Android's ip reads netd's rt_tables, so rule listings
# say "lookup wlan0"; the host's ip prints the number. Used by the DNS cases
# (the redirect matches the interface named after the table).
REALIP=$(command -v ip)
cat > "$FAKES/ipn" <<EOF
#!/bin/sh
case "\$*" in
    *rule*add*|*rule*del*|*-batch*|*monitor*) exec "$REALIP" "\$@" ;;
    *rule*) o=\$("$REALIP" "\$@"); rc=\$?
        printf '%s\\n' "\$o" | awk 'NR == FNR { n[\$1] = \$2; next } { for (i = 1; i < NF; i++) if (\$i == "lookup" && (\$(i + 1) in n)) \$(i + 1) = n[\$(i + 1)]; print }' "\$WGS_RT_TABLES" -
        exit \$rc ;;
    *) exec "$REALIP" "\$@" ;;
esac
EOF
# ip that notes, at the moments wgs0 would send its first handshake (setconf
# comes right before "addr flush"; a new link: "link set ... up"), which
# endpoints rule 5000 sends around the tunnel
cat > "$FAKES/ipo" <<EOF
#!/bin/sh
case "\$*" in
    "addr flush dev wgs0"|"link set wgs0 mtu "*" up") echo "\${1}: \$("$REALIP" rule | sed -n 's/^5000:.* to \([0-9.]*\) .*/\1/p' | tr '\n' ' ')" >> "\$WGS_IPLOG" ;;
esac
exec "$REALIP" "\$@"
EOF
chmod 755 "$FAKES"/*

# ---- module copy (module_desc rewrites module.prop: never the repo's) ----------
MOD="$RUN/module"
mkdir -p "$MOD"
cp -r "$REPO"/sh "$REPO"/*.sh "$REPO"/module.prop "$MOD"/

export WGS_MODDIR="$MOD" WGS_DATA="$RUN/data" WGS_ADB="$RUN/adb" WGS_MODULES="$RUN/adb/modules"
export WGS_BACKUP_ROOT="$RUN/sdcard/wg-shield" WGS_DL="$RUN/sdcard/Download"
export WGS_IP="$(command -v ip)" WGS_BB="${WGS_TEST_BB:-$RUN/no-busybox}" WGS_RT_TABLES="$RUN/rt_tables"
export WGS_GETPROP="$FAKES/getprop" WGS_DUMPSYS="$FAKES/dumpsys" WGS_PM="$FAKES/pm"
export WGS_PING="$FAKES/ping" WGS_SU="$FAKES/su" WGS_CMD="$FAKES/cmd"
export WGS_LINKTYPE=veth WGS_PROC6="$RUN/proc6" WGS_SYSNET="$RUN/sysnet"
export WGS_SH="$TSH" WGS_HEAL_WAIT=1 WGS_UP_WAIT=1    # tests: 1 s of wait_up and heal (6 s / 10 s on the phone)
export WGS_IPT="$FAKES/iptables" WGS_IPT6="$FAKES/ip6tables" WGS_IPTS="$FAKES/iptables-save" WGS_IPTS6="$FAKES/ip6tables-save" WGS_IPT_DIR="$RUN/ipt"
STATE="$WGS_DATA/state"
mkdir -p "$WGS_MODULES" "$WGS_DL" "$WGS_PROC6/all"
echo 1 > "$WGS_PROC6/all/disable_ipv6"          # no IPv6 on the fake phone
printf '%s\n' "97 local_network" "1028 wlan0" > "$WGS_RT_TABLES"

# ---- the fake network: wlan0 (netId 100 = 0x64), netd's rules ------------------
ip link set lo up
ip link add wlan0 type veth peer name wlan0p && ip link set wlan0p up && ip link set wlan0 up
ip addr add 192.168.1.50/24 dev wlan0
ip route add 192.168.1.0/24 dev wlan0 table 1028
ip route add default via 192.168.1.1 dev wlan0 table 1028
ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
# netd drops what no rule took (unreachable at the end of its chain)
ip rule add pref 32000 unreachable

ctl() { $TSH "$MOD/ctl.sh" "$@"; }
kv() { sed -n "s/^$1=\\([0-9]*\\)\$/\\1/p"; }   # numeric key=value only
st() { sed -n "s/^$1=//p" "$STATE/status" 2>/dev/null; }
# where an app's unbound socket goes: "wgs0", "wlan0" or "blocked"
route_of() {
    r=$(ip route get 1.1.1.1 2>&1 | head -n1)
    case "$r" in *"dev wgs0"*) echo wgs0 ;; *"dev wlan0"*) echo wlan0 ;; *) echo blocked ;; esac
}
conf() {  # conf FILE ENDPOINT
    cat > "$1" <<EOF
[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
Address = 10.2.0.2/32
DNS = 10.2.0.1

[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
AllowedIPs = 0.0.0.0/0
Endpoint = $2
EOF
}
reset_state() {
    ctl down >/dev/null 2>&1
    ctl removeall >/dev/null 2>&1
    rm -rf "$WGS_DATA"
}

PASS=0; FAILN=0
check() {  # check DESCRIPTION EXPECTED ACTUAL
    if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "  ok   $1"
    else FAILN=$((FAILN + 1)); echo "  FAIL $1: expected '$2', got '$3'"; fi
}
# Without a uid range in the namespace (WGS_UIDS is not 1) the kernel refuses
# every "uidrange" rule but 0-0 ("Invalid uid range"); the module then rightly
# writes one "rules check:" warning per set of rules. For the checks of that:
# rules_lack - per family how the kernel's 50xx rules differ from what
# $STATE/rules.want holds without its uidrange lines: "" = what is missing is
# exactly the uidrange rules. The words of a rule are compared, not their order
rules_lack() {
    local fam
    for fam in -4 -6; do
        { sed -n "s/^$fam rule add pref /want /p" "$STATE/rules.want" | grep -v ' uidrange '
          "$REALIP" $fam rule | sed -n 's/^\(50[0-9][0-9]\):/have \1/p'; } | awk -v fam="$fam" '
            { sub(/[ \t]from all/, ""); sub(/ fwmark 0x0\//, " fwmark 0/"); n = split($0, w, " "); k = ""
              for (i = 2; i <= n; i++) { sub(/\/(32|128)$/, "", w[i]); for (j = i; j > 2 && w[j - 1] > w[j]; j--) { t = w[j]; w[j] = w[j - 1]; w[j - 1] = t } }
              for (i = 2; i <= n; i++) k = k " " w[i]
              d[k] += (w[1] == "want") ? 1 : -1 }
            END { for (k in d) if (d[k]) printf "%s %s:%s;", fam, (d[k] > 0) ? "missing" : "too many", k }'
    done
}
# rules_warns - how many "rules check:" warnings in the log are about more (or
# less) than the uidrange rules of their list (5014 is in both families)
rules_warns() {
    awk '/ rules check: IPv4 / {
        s = $0; sub(/.* rules check: IPv4 /, "", s); split(s, a, /[ ,]+/)
        w = $0; sub(/.* wanted: /, "", w); n = split(w, r, ";"); u4 = u6 = 0
        for (i = 1; i <= n; i++) if (r[i] ~ / uidrange /) { u4++; if (r[i] ~ /5014 /) u6++ }
        if (a[3] - a[1] != u4 || a[7] - a[5] != u6) bad++ }
        END { print bad + 0 }' "$WGS_DATA/logs/wg-shield.log"
}
want() { [ -z "$FILTER" ] || case "$1" in *"$FILTER"*) return 0 ;; *) return 1 ;; esac; }

# ---- cases -----------------------------------------------------------------------
if want netchange; then
    echo "netchange: a network change while the lock is held, a new network while there is no default one"
    # nc-ticks STATE OUT: every tick of the watchdog, a line each: the time (ms) and the whole
    # second of /proc/uptime it ended in - the watchdog counts in those: "in 2 s" comes 1 to 2 s
    # later on a finer clock, but never before the second after the next (20 ms less for the
    # rounding of both clocks)
    cat > "$FAKES/nc-ticks" <<'EOF'
#!/usr/bin/env bash
last=""; read -r u _ < /proc/uptime; u=$(( $(date +%s%3N) - ${u/./}0 + 20 ))
while [ -d "$1" ]; do
    s=$(stat -c '%s %.3Y' "$1/tick" 2>/dev/null)
    case "$s" in ""|"0 "*) ;; *) s=${s#* }; s=${s//[!0-9]/}; [ "$s" = "$last" ] || { last=$s; echo "$s $(( (s - u) / 1000 ))" >> "$2"; } ;; esac
    sleep 0.05
done
EOF
    # nc-box NAME SECONDS HOLD HEAL: a watchdog of its own (data folder, network
    # namespace) next to the cases below, no network change in it; prints the
    # seconds x10 between its ticks. HOLD > 0: a living process holds the lock
    # that long; prints the ticks meanwhile, whose lock it was at the end,
    # % of a CPU the watchdog used and the time x10 to the next tick
    cat > "$FAKES/nc-box" <<'EOF'
#!/usr/bin/env bash
B="$NC_RUN/nc-$1"; rm -rf "$B"; mkdir -p "$B/dl"
export WGS_DATA="$B/data" WGS_DL="$B/dl" WGS_IPT_DIR="$B/ipt" WGS_SYSNET="$B/sysnet" WGS_BACKUP_ROOT="$B/bk"; S="$B/data/state"
ip link set lo up; ip link add wlan0 type veth peer name wlan0p; ip link set wlan0p up; ip link set wlan0 up
ip addr add 192.168.1.50/24 dev wlan0; ip route add default via 192.168.1.1 dev wlan0 table 1028
ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
printf '%s\n' '[Interface]' 'PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' 'Address = 10.2.0.2/32' '[Peer]' 'PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=' 'AllowedIPs = 0.0.0.0/0' 'Endpoint = 203.0.113.30:51820' > "$B/dl/wg-NB-1.conf"
c() { $WGS_SH "$WGS_MODDIR/ctl.sh" "$@" >/dev/null 2>&1; }
cpu() { awk '{ print $14 + $15 + $16 + $17 }' "/proc/$1/stat" 2>/dev/null || echo 0; }
c import wg-NB-1.conf; c set gpay 0; c set checks off; date +%s > "$S/fake_hs"; c up wg-NB-1
[ "$4" = 1 ] && echo $(( $(date +%s) - 300 )) > "$S/fake_hs"
"$WGS_FAKES/nc-ticks" "$S" "$B/ticks" & t=$!
$WGS_SH "$WGS_MODDIR/service.sh" </dev/null >/dev/null 2>&1 &
i=0; while [ ! -s "$B/ticks" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
w=$(cat "$S/watchdog.pid")
if [ "$3" -gt 0 ]; then
    sleep 60 & h=$!
    i=0; while ! mkdir "$S/lock" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    echo $h > "$S/lock/pid"; sleep 0.2
    n=$(grep -c . "$B/ticks"); u=$(cpu "$w"); sleep "$3"
    echo "held=$(( $(grep -c . "$B/ticks") - n )) $([ "$(cat "$S/lock/pid")" = $h ] && echo holder || echo taken)"
    echo "cpu=$(( ($(cpu "$w") - u) * 100 / ($(getconf CLK_TCK) * $3) ))"
    rm -rf "$S/lock"; kill $h; f=$(date +%s%3N)
    i=0; while [ "$(grep -c . "$B/ticks")" = "$n" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    echo "next=$(( ($(date +%s%3N) - f) / 100 ))"
else
    sleep "$2"
    echo "gaps=$(awk 'NR > 1 { printf "%s%d", (NR > 2 ? " " : ""), ($1 - p) / 100 } { p = $1 }' "$B/ticks")"
    echo "secs=$(awk 'NR > 1 { printf "%s%d", (NR > 2 ? " " : ""), $2 - p } { p = $2 }' "$B/ticks")"
    echo "recover=$(sed -n 's/^recover=//p' "$S/status")"
fi
kill "$w" $t 2>/dev/null; sleep 0.3
EOF
    printf '#!/bin/sh\nsleep 1.3\nexec "%s" "$@"\n' "$FAKES/dumpsys" > "$FAKES/dumpsys-slow"
    printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$RUN/nc.calls" "$FAKES/dumpsys" > "$FAKES/dumpsys-cnt"
    printf '#!/bin/sh\ncase "$1" in sys.powerctl) [ -f "%s" ] && echo reboot; exit 0 ;; esac\nexec "%s" "$@"\n' "$RUN/nc.off" "$FAKES/getprop" > "$FAKES/getprop-off"
    chmod 755 "$FAKES"/nc-* "$FAKES"/dumpsys-* "$FAKES/getprop-off"
    nc_box() { NC_RUN="$RUN" WGS_FAKES="$FAKES" unshare -n "$FAKES/nc-box" "$@" > "$RUN/nc-$1.out" 2>/dev/null & }
    # an inotifyd that never reports, one that does not work: the watchdog waits for
    # events / checks every 10 s (the same in all three shells, with or without a real one)
    printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$FAKES/nc-inotifyd"; chmod 755 "$FAKES/nc-inotifyd"
    WGS_INOTIFYD=/bin/false WGS_FAST=2 nc_box plain 17 0 0; nc_b1=$!
    WGS_INOTIFYD="$FAKES/nc-inotifyd" WGS_FAST=2 nc_box events 13 0 0; nc_b4=$!
    WGS_FAST=0 WGS_HEAL_WAIT=60 nc_box heal 8 0 1; nc_b2=$!
    WGS_FAST=1000 nc_box hold 0 5 0; nc_b3=$!
    nc_out() { sed -n "s/^$2=//p" "$RUN/nc-$1.out"; }
    nc_in() { [ -n "$1" ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ] && echo yes || echo "no ($1)"; }

    # the way out of an address (and mark): wgs0, wlan0, rmnet0 or blocked
    nc_dev() { _f=-4; case "$1" in *:*) _f=-6 ;; esac; _r=$(ip $_f route get "$@" 2>&1 | head -n 1); case "$_r" in *" dev "*) _r=${_r#* dev }; echo "${_r%% *}" ;; *) echo blocked ;; esac; }
    nc_safe() { _d=$(nc_dev "$@"); case "$_d" in wgs0|blocked) echo safe ;; *) echo "around the tunnel ($_d)" ;; esac; }
    nc_def() { printf '%s\n' "rule add pref 31000 fwmark 0x0/0xffff iif lo lookup $1" "rule del pref 31000 fwmark 0x0/0xffff iif lo lookup $2" | ip -batch -; }
    # nc_follow DEV TENTHS: yes once the tunnel's own packets leave through DEV
    nc_follow() {
        _e=$(( $(date +%s%3N) + $2 * 100 ))
        while [ "$(nc_dev 203.0.113.10)" != "$1" ]; do [ "$(date +%s%3N)" -lt "$_e" ] || { echo "no, still $(nc_dev 203.0.113.10)"; return; }; sleep 0.1; done
        echo yes
    }
    nc_n() { grep -c . "$RUN/nc.ticks" 2>/dev/null; }
    nc_wd() {  # start the watchdog, wait for its first tick and its network watch
        rm -f "$STATE/monitor.pid" "$STATE/tick" "$RUN/nc.ticks"; [ -n "$nc_t" ] && kill "$nc_t" 2>/dev/null
        "$FAKES/nc-ticks" "$STATE" "$RUN/nc.ticks" & nc_t=$!
        WGS_FAST=0 WGS_TICK=60 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 & nc_w=$!
        _n=0; while { [ ! -s "$STATE/monitor.pid" ] || [ ! -s "$RUN/nc.ticks" ]; } && [ "$_n" -lt 50 ]; do sleep 0.1; _n=$((_n + 1)); done
        sleep 0.4
    }
    nc_gone() { _n=0; while kill -0 "$1" 2>/dev/null && [ "$_n" -lt 30 ]; do sleep 0.1; _n=$((_n + 1)); done; kill -0 "$1" 2>/dev/null && echo no || echo yes; }
    nc_hold() { sleep 60 & nc_h=$!; _n=0; while ! mkdir "$STATE/lock" 2>/dev/null && [ "$_n" -lt 100 ]; do sleep 0.05; _n=$((_n + 1)); done; echo "$nc_h" > "$STATE/lock/pid"; }
    nc_free() { rm -rf "$STATE/lock"; kill "$nc_h" 2>/dev/null; wait "$nc_h" 2>/dev/null; }
    nc_cpu() { awk '{ print $14 + $15 + $16 + $17 }' "/proc/$nc_w/stat" 2>/dev/null || echo 0; }
    nc_t=""

    # B3: Wi-Fi (netId 100) and mobile data (101), Android is still checking both
    reset_state
    conf "$WGS_DL/wg-NC-1.conf" 203.0.113.10:51820
    ctl import wg-NC-1.conf >/dev/null; ctl set gpay 0 >/dev/null; ctl set checks off >/dev/null
    ip link add rmnet0 type veth peer name rmnet0p && ip link set rmnet0p up && ip link set rmnet0 up
    ip addr add 10.64.0.2/24 dev rmnet0
    ip route add 10.64.0.0/24 dev rmnet0 table 1029; ip route add default via 10.64.0.1 dev rmnet0 table 1029
    echo "1029 rmnet0" >> "$WGS_RT_TABLES"
    cp "$RUN/networks" "$RUN/nc.networks"
    printf '%s\n' "100 INTERNET&NOT_RESTRICTED&TRUSTED" "101 INTERNET&NOT_RESTRICTED&TRUSTED" > "$RUN/networks"
    ip rule add pref 16000 fwmark 0x10065/0x1ffff iif lo lookup 1029
    date +%s > "$STATE/fake_hs"; ctl up wg-NC-1 >/dev/null
    nc_wd
    check "precondition: up over Wi-Fi, watchdog and its network watch running" "up wlan0 yes yes" "$(st state) $(nc_dev 203.0.113.10) $(kill -0 "$nc_w" 2>/dev/null && echo yes || echo no) $([ -s "$STATE/monitor.pid" ] && echo yes || echo no)"
    n=$(nc_n); nc_def 1029 1028
    check "lock free: the tunnel follows the new default network at once" yes "$(nc_follow rmnet0 25)"
    sleep 1
    check "lock free: one tick for one change" 1 "$(( $(nc_n) - n ))"
    # the WebUI's poll holds the lock (dumpsys takes 1.3 s) and has read the old network already
    # (a full pass, as while the watchdog has no events: else a poll takes no lock)
    rm -f "$STATE/ev_ok"
    WGS_DUMPSYS="$FAKES/dumpsys-slow" WGS_NETS_RECHECK=0 $TSH "$MOD/ctl.sh" poll >/dev/null 2>&1 & c=$!
    _n=0; while [ ! -d "$STATE/lock" ] && [ "$_n" -lt 100 ]; do sleep 0.02; _n=$((_n + 1)); done
    sleep 0.7; b=$([ -d "$STATE/lock" ] && echo held || echo free)
    nc_def 1028 1029; wait "$c"
    check "B3: default network changed during a WebUI poll: the tunnel follows within 3 s after it" "held yes" "$b $(nc_follow wlan0 30)"
    ctl status >/dev/null
    # held for longer, three changes meanwhile: the last one counts
    nc_hold; sleep 0.2; n=$(nc_n); u=$(nc_cpu); b=$(date +%s%3N)
    nc_def 1029 1028; sleep 0.8; nc_def 1028 1029; sleep 0.8; nc_def 1029 1028; sleep 0.7
    u=$(( ($(nc_cpu) - u) * 100000 / ($(getconf CLK_TCK) * ($(date +%s%3N) - b)) ))
    check "changes while the lock is held: no tick, the lock stays its living holder's" "0 $nc_h" "$(( $(nc_n) - n )) $(cat "$STATE/lock/pid" 2>/dev/null)"
    check "changes while the lock is held: no busy loop (under 50 % of a CPU)" yes "$(nc_in "$u" 0 49)"
    nc_free
    check "B3: three changes while the lock was held: the tunnel is on the last network within 3 s after it" yes "$(nc_follow rmnet0 30)"
    ctl status >/dev/null
    # a change waits for the lock, then netd creates a network: the network watch must not wait with it
    nc_hold; nc_def 1028 1029; sleep 0.8
    ip rule add pref 16000 fwmark 0x1006a/0x1ffff iif lo lookup 1029
    b=no; _n=0; while [ "$_n" -lt 60 ]; do ip rule | grep -q '^5022:.*fwmark 0x6a/0xffff' && { b=yes; break; }; sleep 0.02; _n=$((_n + 1)); done
    check "a network created while a change waits for the lock: captured at once, before the lock is free" "yes $nc_h" "$b $(cat "$STATE/lock/pid" 2>/dev/null)"
    ip rule del pref 16000 fwmark 0x1006a/0x1ffff; nc_free
    nc_def 1029 1028; sleep 0.6; ctl status >/dev/null
    # the lock stays held long after the last change (a lookup): one retry is not enough
    nc_hold; nc_def 1028 1029; sleep 6; nc_free
    check "B3: the lock held for 6 s after the change: the tunnel follows within 3 s after it" yes "$(nc_follow wlan0 30)"
    nc_def 1029 1028; sleep 0.6; ctl status >/dev/null
    # a change that had to wait for the lock is followed once, then the ticks are as slow as before
    nc_hold; nc_def 1028 1029; sleep 0.8; nc_free
    nc_follow wlan0 30 >/dev/null; sleep 1.5; n=$(nc_n); sleep 5
    check "after a change that waited for the lock: no more ticks than before (none in 5 s)" 0 "$(( $(nc_n) - n ))"
    nc_def 1029 1028; sleep 0.6; ctl status >/dev/null
    # stopped with a change still waiting for the lock; the next watchdog follows it
    nc_hold; nc_def 1028 1029; sleep 0.6; kill "$nc_w" 2>/dev/null
    check "TERM with a change waiting for the lock: gone within 3 s, network watch too, the holder's lock left alone" "yes no $nc_h" "$(nc_gone "$nc_w") $([ -f "$STATE/monitor.pid" ] && echo yes || echo no) $(cat "$STATE/lock/pid" 2>/dev/null)"
    nc_free
    WGS_GETPROP="$FAKES/getprop-off" nc_wd
    check "a new watchdog: on the network that is there now with its first tick" yes "$(nc_follow wlan0 5)"
    nc_hold; : > "$RUN/nc.off"; n=$(nc_n); nc_def 1029 1028
    check "shutdown, a change while the lock is held: the watchdog ends by itself, no tick" "yes 0" "$(nc_gone "$nc_w") $(( $(nc_n) - n ))"
    rm -f "$RUN/nc.off"; kill "$nc_w" 2>/dev/null; nc_free
    nc_def 1028 1029; ctl status >/dev/null

    # an ip whose monitor reports nothing by itself: it prints $RUN/nc.mon, or says like the real one,
    # on stderr alone, that the kernel dropped messages ($RUN/nc.lost)
    cat > "$FAKES/ip-lost" <<EOF
#!/bin/sh
case "\$*" in *monitor*) ;; *) exec "$WGS_IP" "\$@" ;; esac
while :; do
    [ -f "$RUN/nc.mon" ] && { cat "$RUN/nc.mon"; rm -f "$RUN/nc.mon"; }
    [ -f "$RUN/nc.lost" ] && { rm -f "$RUN/nc.lost"; echo "netlink receive error No buffer space available (105)" >&2; }
    sleep 0.1
done
EOF
    chmod 755 "$FAKES/ip-lost"
    WGS_IP="$FAKES/ip-lost" nc_wd; sleep 2.5
    n=$(nc_n); echo "3000::/64 dev wlan0 table 1028 metric 1024 pref medium" > "$RUN/nc.mon"; sleep 2.5
    check "an IPv6 route whose address begins like a cut rule number: no tick" "0 taken" "$(( $(nc_n) - n )) $([ -f "$RUN/nc.mon" ] && echo waiting || echo taken)"
    nc_def 1029 1028; sleep 1; b=$(nc_dev 203.0.113.10); : > "$RUN/nc.lost"
    check "ip monitor lost messages (the new default network among them): looked at all, the tunnel follows" "wlan0 yes" "$b $(nc_follow rmnet0 40)"
    kill "$nc_w" 2>/dev/null; nc_gone "$nc_w" >/dev/null
    nc_def 1028 1029; ctl status >/dev/null

    # B4: Wi-Fi the default, mobile data in the background (101, permission 1), carrier
    # service networks (102, 103: permission 3 and 2), an MMS one without internet (104)
    ctl down >/dev/null
    printf '%s\n' "100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" "101 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" "102 IMS&INTERNET&NOT_RESTRICTED" "103 IMS&INTERNET&NOT_RESTRICTED" "104 MMS&NOT_RESTRICTED&TRUSTED" > "$RUN/networks"
    ip rule del pref 16000 fwmark 0x10065/0x1ffff
    for m in 0x50065/0x5ffff 0xd0066/0xdffff 0x90067/0x9ffff 0x10068/0x1ffff; do ip rule add pref 16000 fwmark $m iif lo lookup 1029; done
    ip -6 route add default dev rmnet0 table 1029; ip -6 rule add pref 16000 fwmark 0x50065/0x5ffff iif lo lookup 1029
    nc_mob() { ip rule "$1" pref 16000 fwmark 0x50065/0x5ffff iif lo lookup 1029; }
    nc_rules() { { ip rule; ip -6 rule; } | grep '^50' | LC_ALL=C sort; }
    nc_out3() { echo "$(nc_dev 1.1.1.1 mark 0xd0066) $(nc_dev 1.1.1.1 mark 0x90067) $(nc_dev 1.1.1.1 mark 0x10068)"; }
    nc_calls() { : > "$RUN/nc.calls"; WGS_DUMPSYS="$FAKES/dumpsys-cnt" ctl status >/dev/null; grep -c . "$RUN/nc.calls"; }
    nc_sec() { _s=$(cut -d. -f1 /proc/uptime); while [ "$(cut -d. -f1 /proc/uptime)" = "$_s" ]; do sleep 0.02; done; }   # a second has just begun
    nc_age() { [ "$1" = 11 ] || nc_sec; sed -i "2s/.*/$(( $(cut -d. -f1 /proc/uptime) - $1 ))/" "$STATE/nets"; nc_calls; }
    date +%s > "$STATE/fake_hs"; ctl up wg-NC-1 >/dev/null
    nets="1028/default,1029/tunnel,1029/outside,1029/outside,1029/outside"
    check "with a default network: status key nets" "$nets" "$(st nets)"
    check "with a default network: mobile data in the tunnel (IPv6 blocked), the carrier's and the MMS network outside" "wgs0 blocked rmnet0 rmnet0 rmnet0" "$(nc_dev 1.1.1.1 mark 0x50065) $(nc_dev 2001:db8:5::1 mark 0x50065) $(nc_out3)"
    # a Wi-Fi in the background whose DHCP domain reads like the capabilities of an MMS network (AOSP's
    # line: lp{... Domains: <text> ...} before nc{...}), then as the default network, "suspended"
    cat > "$FAKES/dumpsys-dom" <<EOF
#!/bin/sh
[ "\$1" = connectivity ] || exit 0
echo "  NetworkAgentInfo{network{101}  handle{1}  ni{X CONNECTED} lp{{InterfaceName: rmnet0 Domains: null}} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_SUSPENDED&VALIDATED ]}}"
echo "  NetworkAgentInfo{network{100}  handle{1}  ni{X CONNECTED} lp{{InterfaceName: wlan0 Domains: Capabilities: \$(cat "$RUN/nc.dom") MTU: 1500}} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_SUSPENDED&VALIDATED ]}}"
EOF
    chmod 755 "$FAKES/dumpsys-dom"
    nc_domc() { WGS_DUMPSYS="$FAKES/dumpsys-dom" bash -c '. "$1/sh/common.sh"; . "$1/sh/tunnels.sh"; . "$1/sh/net.sh"; settings_load; detect_net; DEF=$2; NID=$3; rm -f "$STATE/nets"; if [ "$4" = susp ]; then : > "$STATE/susp_known"; net_suspended && echo suspended || echo no; else nets_classify; echo "$NETS_ST"; fi' sh "$MOD" "$1" "$2" "$3"; }
    cp "$STATE/nets" "$RUN/nc.nets"
    echo MMS > "$RUN/nc.dom"
    check "a background Wi-Fi whose DHCP domain reads 'Capabilities: MMS' stays in the tunnel" yes "$(case ",$(nc_domc rmnet0 0x65 nets)," in *,wlan0/checking,*|*,1028/checking,*) echo yes ;; *) echo no ;; esac)"
    echo INTERNET > "$RUN/nc.dom"
    check "a default Wi-Fi whose DHCP domain reads 'Capabilities: INTERNET' is not taken for suspended" no "$(nc_domc wlan0 0x64 susp)"
    cp "$RUN/nc.nets" "$STATE/nets"; rm -f "$STATE/susp_known"
    rules=$(nc_rules)
    check "same networks: no dumpsys call at the next ticks" "0 0" "$(nc_calls) $(nc_calls)"
    ip rule add pref 16000 fwmark 0x10069/0x1ffff iif lo lookup 1029
    check "a new network: one dumpsys call, none at the tick after it" "1 0" "$(nc_calls) $(nc_calls)"
    check "not checked yet: asked again after 10 s (9, 10, 11 s)" "0 1 1" "$(nc_age 9) $(nc_age 10) $(nc_age 11)"
    ip rule del pref 16000 fwmark 0x10069/0x1ffff
    ctl status >/dev/null
    # the default network goes, the others stay
    ip rule del pref 31000; ctl status >/dev/null
    check "B4: no default network: sockets bound to mobile data / to the Wi-Fi do not go around the tunnel" "safe safe" "$(nc_safe 1.1.1.1 mark 0x50065) $(nc_safe 1.1.1.1 mark 0x10064)"
    check "B4: the same for IPv6" safe "$(nc_safe 2001:db8:5::1 mark 0x50065)"
    check "no default network: the carrier's and the MMS network stay outside" "rmnet0 rmnet0 rmnet0" "$(nc_out3)"
    check "no default network: the LAN of the Wi-Fi stays reachable for sockets bound to it" wlan0 "$(nc_dev 192.168.1.77 mark 0x10064)"
    ctl status >/dev/null
    check "B4: still so at the next tick, the others still outside" "safe safe rmnet0 rmnet0 rmnet0" "$(nc_safe 1.1.1.1 mark 0x50065) $(nc_safe 1.1.1.1 mark 0x10064) $(nc_out3)"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        check "no default network: Android's own check stays on the network it is for" "rmnet0 wlan0" "$(nc_dev 1.1.1.1 mark 0x50065 uid 1073) $(nc_dev 1.1.1.1 mark 0x10064 uid 1073)"
    else
        echo "  skip Android's own check (no --map-auto)"
    fi
    # the tunnel cannot be built, "block on errors" on: blocked the same way
    ctl set ks_error 1 >/dev/null; mv "$WGS_DATA/tunnels/wg-NC-1.conf" "$RUN/nc.conf"; ctl status >/dev/null
    check "B4: no default network, tunnel error with the kill switch on errors: bound sockets do not go around" "error safe" "$(st state) $(nc_safe 1.1.1.1 mark 0x50065)"
    mv "$RUN/nc.conf" "$WGS_DATA/tunnels/wg-NC-1.conf"; ctl set ks_error 0 >/dev/null
    # Android is still checking mobile data (not VALIDATED yet); 107 is not in dumpsys yet
    cp "$RUN/networks" "$RUN/nc.val"; sed -i 's/^101 .*/101 INTERNET\&NOT_RESTRICTED\&TRUSTED/' "$RUN/networks"
    ip rule add pref 16000 fwmark 0x1006b/0x1ffff iif lo lookup 1029; ctl status >/dev/null
    check "B4: no default network: a network Android is still checking and one it does not list yet do not go around the tunnel" "safe safe" "$(nc_safe 1.1.1.1 mark 0x50065) $(nc_safe 1.1.1.1 mark 0x1006b)"
    cp "$RUN/nc.val" "$RUN/networks"; ip rule del pref 16000 fwmark 0x1006b/0x1ffff; ctl status >/dev/null
    # one of them goes while there is no default network
    nc_mob del; ctl status >/dev/null
    check "no default network: a network that is gone leaves no rule (IPv4, IPv6)" "0 0" "$(ip rule | grep -c '^50.*fwmark 0x65/') $(ip -6 rule | grep -c '^50.*fwmark 0x65/')"
    nc_mob add; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028; ctl status >/dev/null
    check "the default network back: the same rules and nets as before" "yes $nets" "$([ "$(nc_rules)" = "$rules" ] && echo yes || echo no) $(st nets)"
    # kill switch off, no handshake: nothing is captured
    ctl down >/dev/null; ip rule del pref 31000; echo 0 > "$STATE/fake_hs"
    ctl set killswitch 0 >/dev/null; ctl up wg-NC-1 >/dev/null
    check "no default network, kill switch off, tunnel not up: no capture" "handshaking 0 rmnet0 wlan0" "$(st state) $(ip rule | grep -c '^502') $(nc_dev 1.1.1.1 mark 0x50065) $(nc_dev 1.1.1.1 mark 0x10064)"
    check "the same: the status names no network as captured" "" "$(st nets)"
    ctl set killswitch 1 >/dev/null

    # no network at all, then netd creates the first ones; Android makes none the default yet
    ip rule del pref 16000 fwmark 0x10064/0x1ffff; nc_mob del; ip rule del pref 16000 fwmark 0x10068/0x1ffff
    ctl status >/dev/null
    nc_wd; n=$(nc_n)
    printf 'rule add pref 16000 fwmark %s iif lo lookup %s\n' 0x10064/0x1ffff 1028 0x10068/0x1ffff 1029 | ip -batch -
    b=no; _n=0; while [ "$_n" -lt 50 ]; do ip rule | grep -q '^5022:.*fwmark 0x64/0xffff' && { b=yes; break; }; sleep 0.02; _n=$((_n + 1)); done
    _n=0; while [ "$(nc_n)" = "$n" ] && [ "$_n" -lt 40 ]; do sleep 0.1; _n=$((_n + 1)); done
    check "the first network, not the default one yet: captured at once by the network watch, then a tick" "yes 1" "$b $(( $(nc_n) - n ))"
    check "B4: the first network after that tick: a socket bound to it does not go around the tunnel" safe "$(nc_safe 1.1.1.1 mark 0x10064)"
    check "the MMS network next to it is let go by that tick" rmnet0 "$(nc_dev 1.1.1.1 mark 0x10068)"
    out=$(WGS_FAST=0 WGS_TICK=60 ctl restart); nc_w=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    check "B4: the same after a restart" "1 safe" "$(echo "$out" | kv restarted) $(nc_safe 1.1.1.1 mark 0x10064)"
    _n=0; while [ ! -s "$STATE/monitor.pid" ] && [ "$_n" -lt 50 ]; do sleep 0.1; _n=$((_n + 1)); done; sleep 0.3
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    check "it becomes the default network: the tunnel uses it at once" yes "$(nc_follow wlan0 25)"
    _n=0; while [ "$(st default_net)" = "" ] && [ "$_n" -lt 20 ]; do sleep 0.1; _n=$((_n + 1)); done
    check "it is the default network: rule 5021 for it, no 5022, bound sockets in the tunnel" "1 0 wgs0" "$(ip rule | grep -c '^5021:.*fwmark 0x64/') $(ip rule | grep -c '^5022:.*fwmark 0x64/') $(nc_dev 1.1.1.1 mark 0x10064)"
    kill "$nc_w" "$nc_t" 2>/dev/null; b=$(nc_gone "$nc_w")

    # the watchdogs that ran next to all this
    wait "$nc_b1" "$nc_b2" "$nc_b3" "$nc_b4"
    # nc_gap BOX N WHOLE TENTHS: the Nth gap: at least WHOLE of the watchdog's seconds, at most TENTHS / 10 s
    nc_gap() { _g=$(nc_out "$1" gaps | cut -d' ' -f"$2"); _s=$(nc_out "$1" secs | cut -d' ' -f"$2"); [ -n "$_s" ] && [ "$_s" -ge "$3" ] && [ "$_g" -le "$4" ] && echo yes || echo "no ($_g, $_s s)"; }
    # (it is started three times first, each time with a tick)
    set -- $(nc_out plain secs); n=1
    while [ $# -gt 1 ] && [ "$1" -lt 9 ]; do shift; n=$((n + 1)); done
    check "no network change, a source of events missing: a tick every 10 s" yes "$(nc_gap plain "$n" 10 120)"
    set -- $(nc_out events gaps)
    check "no network change, events: 2 s to the second tick after the start, then none within 10 s" "yes " "$(nc_gap events 1 2 35) ${2:-}"
    check "a recovery under way: a tick every 2 s" "restart 1/2 yes yes" "$(nc_out heal recover) $(nc_gap heal 1 2 35) $(nc_gap heal 2 2 35)"
    check "the lock held for 5 s, no network change: no tick, still the holder's, no busy loop" "0 holder yes" "$(nc_out hold held) $(nc_in "$(nc_out hold cpu)" 0 49)"
    check "the lock free again after 5 s: a tick within 3.5 s" yes "$(nc_in "$(nc_out hold next)" 0 35)"

    # the fake network as it was
    ctl down >/dev/null
    for m in 0xd0066/0xdffff 0x90067/0x9ffff 0x10068/0x1ffff; do ip rule del pref 16000 fwmark $m; done
    ip -6 rule del pref 16000; ip link del rmnet0
    sed -i '/^1029 /d' "$WGS_RT_TABLES"; cp "$RUN/nc.networks" "$RUN/networks"
    rm -rf "$RUN"/nc-* "$RUN"/nc.* "$FAKES"/nc-* "$FAKES"/dumpsys-slow "$FAKES"/dumpsys-cnt "$FAKES/getprop-off"
    set --
fi

if want restartcg; then
    echo "restartcg: the watchdog a restart starts leaves the caller's cgroup (closing the manager app kills all of it)"
    reset_state
    CG="$RUN/cg"; mkdir -p "$CG/bin" "$CG/rec" "$CG/root"
    # every shell the restart starts notes its pid in CGT, which its children
    # inherit: the watchdog's environment names the shells it descends from.
    # What the cgroup.procs files hold is kept as service.sh starts (*.start)
    # and as its ip monitor starts (*.mon)
    cat > "$CG/bin/snap" <<EOF
#!/bin/sh
for f in acct/cgroup.procs sys/fs/cgroup/cgroup.procs dev/memcg/apps/cgroup.procs; do
    d=\${f%/cgroup.procs}; [ -f "/\$f" ] && [ ! -L "/\$f" ] && cat "/\$f" > "$CG/rec/\${d##*/}.\$1"
done 2>/dev/null
EOF
    cat > "$CG/bin/tsh" <<EOF
#!/bin/sh
export CGT="\${CGT:-} \$\$"
case "\$*" in *"/service.sh") "$CG/bin/snap" start ;; esac
exec $TSH "\$@"
EOF
    printf '#!/bin/sh\nexport CGT="${CGT:-} $$"\nexec /bin/sh "$@"\n' > "$CG/bin/sh"
    printf '#!/bin/sh\n[ "$1" = monitor ] && "%s" mon\nexec "%s" "$@"\n' "$CG/bin/snap" "$WGS_IP" > "$CG/bin/ip"
    cp "$FAKES/getprop" "$CG/bin/getprop"
    # cg-box: a root folder of its own (mount namespace) with stand-ins for the
    # phone's cgroup folders. It is the page: it calls ctl.sh, and prints key=value
    cat > "$FAKES/cg-box" <<'EOF'
#!/usr/bin/env bash
S="$WGS_DATA/state"; N="$CG/root"
if [ "$1" = root ]; then
    mount -t tmpfs cg "$N" || exit 3
    for e in /*; do
        if [ -L "$e" ]; then cp -P "$e" "$N$e"
        elif [ "$e" = /dev ] || [ "$e" = /acct ]; then mkdir "$N$e"
        elif [ -d "$e" ]; then mkdir "$N$e"; mount --rbind "$e" "$N$e"; fi
    done
    for e in null zero full random urandom tty; do : > "$N/dev/$e"; mount --bind "/dev/$e" "$N/dev/$e"; done
    ln -s /proc/self/fd "$N/dev/fd"
    mkdir -p "$N/acct" "$N/dev/memcg/apps" "$N/dev/cg2_bpf"
    for e in acct sys/fs/cgroup dev/memcg/apps dev/cg2_bpf; do mount -t tmpfs -o size=4k cg "$N/$e" || exit 3; done
    exec chroot "$N" "$0" page
fi
DIRS="/acct /sys/fs/cgroup /dev/memcg/apps /dev/cg2_bpf"
export PATH="$CG/bin:$PATH" WGS_SH="$CG/bin/tsh" WGS_IP="$CG/bin/ip"
page_sid=$(sed 's/.*) //' /proc/$$/stat | cut -d' ' -f4)
ppid() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f2; }
sid() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f4; }
# the processes that run service.sh, without the subshells of one
wds() {
    a=" "
    for p in $(grep -la "$WGS_MODDIR/[s]ervice.sh" /proc/[0-9]*/cmdline 2>/dev/null); do
        p=${p#/proc/}; p=${p%/cmdline}
        case " $(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)" in "  "|" "|*" -c "*) ;; *) a="$a$p " ;; esac
    done
    for p in $a; do case "$a" in *" $(ppid "$p") "*) ;; *) echo "$p" ;; esac; done
}
# watchdogs, watchdog.pid names it, service.sh in its cmdline, its session, its ip monitor is under it
wd_facts() {
    i=0; while [ ! -s "$S/monitor.pid" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    w=$(cat "$S/watchdog.pid" 2>/dev/null); m=$(cat "$S/monitor.pid" 2>/dev/null); a=$(wds)
    p=$m; while [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$p" != "$w" ]; do p=$(ppid "$p"); done
    echo "$1.wd=$(echo "$a" | grep -c .) $([ "$a" = "$w" ] && echo named || echo "not named") $(tr '\0' ' ' < "/proc/${w:-0}/cmdline" 2>/dev/null | grep -c 'service\.sh') $([ -n "$(sid "${w:-0}")" ] && [ "$(sid "$w")" != "$page_sid" ] && echo own || echo shared) $([ -n "$w" ] && [ "$p" = "$w" ] && echo under || echo "not under")"
}
restart() {  # restart NAME: exit code, first line, the rest as "status" prints it, messages
    CGT="" "$WGS_SH" "$WGS_MODDIR/ctl.sh" restart > "$CG/$1.out" 2> "$CG/$1.err"
    echo "$1.out=$? $(head -n 1 "$CG/$1.out") $([ "$(sed '1d; s/=.*//' "$CG/$1.out")" = "$keys" ] && echo same || echo other) $(tr '\n' ' ' < "$CG/$1.err")"
    wd_facts "$1"
}
has() { tr -s ' \n' '\n\n' < "$2" 2>/dev/null | grep -qx "$1"; }
# moved NOW FILE: the pid of the watchdog in NOW, or of a shell it descends
# from already there when service.sh started; zero: a 0, see below
moved() {
    has "$w" "$1" && { echo yes; return; }
    for p in $trail; do has "$p" "$2" && { echo yes; return; }; done
    has 0 "$1" && { echo zero; return; }
    echo "no ($(tr '\n' ' ' < "$1" 2>/dev/null))"
}
cdf() { cat "/proc/$1/coredump_filter" 2>/dev/null; }

keys=$("$WGS_SH" "$WGS_MODDIR/ctl.sh" status 2>/dev/null | sed 's/=.*//')
# the boot start, none of the files there
rm -f "$S/tick"
"$WGS_SH" "$WGS_MODDIR/service.sh" </dev/null > "$CG/boot.out" 2>&1 & b=$!
wd_facts boot
"$WGS_SH" "$WGS_MODDIR/service.sh" </dev/null >> "$CG/boot.out" 2>&1; rc=$?
echo "boot=$([ "$w" = $b ] && echo itself) $([ -s "$S/tick" ] && echo tick) $rc $(wds | grep -c .) $(tr '\n' ' ' < "$CG/boot.out")"
restart none
# there, but: a full file system (the write fails), read-only ones (the open fails)
for d in $DIRS; do : > "$d/cgroup.procs"; done
head -c 8192 /dev/zero > /acct/fill 2>/dev/null
for d in /sys/fs/cgroup /dev/memcg/apps /dev/cg2_bpf; do mount -o remount,bind,ro "$d"; done
echo "refused=$({ echo 1 > /acct/cgroup.procs; } 2>/dev/null && echo no || echo yes) $({ echo 1 > /sys/fs/cgroup/cgroup.procs; } 2>/dev/null && echo no || echo yes)"
restart refused
# there and writable
for d in $DIRS; do mount -o remount,bind,rw "$d"; done
rm -f /acct/fill; for d in $DIRS; do : > "$d/cgroup.procs"; done
rm -f "$CG"/rec/*
restart files
trail=$(tr '\0' '\n' < "/proc/$w/environ" | sed -n 's/^CGT=//p')
for d in /acct /sys/fs/cgroup /dev/memcg/apps; do
    n=${d##*/}
    echo "$n=$(moved "$d/cgroup.procs" "$CG/rec/$n.start")"
    echo "$n.mon=$(moved "$CG/rec/$n.mon" "$CG/rec/$n.start")"
done
pg=stays; for d in $DIRS; do has $$ "$d/cgroup.procs" && pg="moved ($d)"; done
# a 0 moves its writer, and the file does not say who that was. Once more with
# /proc/self/coredump_filter in its place: it is the writer's own, and like a
# cgroup it goes on to children and through exec
if grep -qx 0 /acct/cgroup.procs /sys/fs/cgroup/cgroup.procs /dev/memcg/apps/cgroup.procs; then
    echo 0x33 > /proc/$$/coredump_filter; c=$(cdf $$)
    ln -sf /proc/self/coredump_filter /sys/fs/cgroup/cgroup.procs
    restart zero >/dev/null
    echo "zero=$([ "$(cdf "$w")" = 00000000 ] && echo yes || echo "no (0 written by another process)")"
    echo "zero.mon=$([ "$(cdf "$m")" = 00000000 ] && echo yes || echo "no (0 written by another process)")"
    [ "$(cdf $$)" = "$c" ] || pg="moved (0)"
fi
a=$(wds); [ -z "$a" ] || kill $a 2>/dev/null
i=0; while [ -n "$(wds)" ] && [ $i -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
a=$(wds); [ -z "$a" ] || kill -9 $a 2>/dev/null
echo "page=$pg"
EOF
    chmod 755 "$CG"/bin/* "$FAKES/cg-box"
    conf "$WGS_DL/wg-CG-1.conf" 203.0.113.197:51820
    ctl import wg-CG-1.conf >/dev/null; ctl set checks off >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-CG-1 >/dev/null
    CG="$CG" WGS_FAST=1000 unshare -m "$FAKES/cg-box" root > "$CG/facts" 2>"$CG/box.err" </dev/null; rc=$?
    cg() { sed -n "s/^$1=//p" "$CG/facts"; }
    # cg_moved KEY [.mon]: "zero" is decided by the run made for it
    cg_moved() { r=$(cg "$1${2:-}"); [ "$r" = zero ] && r=$(cg "zero${2:-}"); echo "$r"; }
    if [ "$rc" = 3 ]; then
        echo "  skip (no mount namespace with a tmpfs here)"
    else
        # red before the repair
        check "N1: restart: the watchdog is moved to the root group of /sys/fs/cgroup" yes "$(cg_moved cgroup)"
        check "N1: restart: moved there before its ip monitor starts (a child stays where it was born)" yes "$(cg_moved cgroup .mon)"
        check "N1: restart: the watchdog is moved to the root group of /acct" yes "$(cg_moved acct)"
        check "N1: restart: the watchdog is moved to /dev/memcg/apps" yes "$(cg_moved apps)"
        # as today
        check "none of the files there: exit code, restarted=1, the status, no message" "0 restarted=1 same " "$(cg none.out)"
        check "none of them there: one watchdog, watchdog.pid names it, service.sh in its cmdline, own session, ip monitor under it" "1 named 1 own under" "$(cg none.wd)"
        check "the files refuse a write: exit code, restarted=1, the status, no message" "yes yes 0 restarted=1 same " "$(cg refused) $(cg refused.out)"
        check "they refuse a write: one watchdog, named, service.sh, own session, ip monitor under it" "1 named 1 own under" "$(cg refused.wd)"
        check "the files there: exit code, restarted=1, the status, no message" "0 restarted=1 same " "$(cg files.out)"
        check "the files there: one watchdog, named, service.sh, own session, ip monitor under it" "1 named 1 own under" "$(cg files.wd)"
        check "the page that called restart goes on and is not moved" stays "$(cg page)"
        check "boot start: service.sh itself is the watchdog, ticks, a second start ends at once, no message" "itself tick 0 1 " "$(cg boot)"
        check "boot start: one watchdog, named, ip monitor under it" "1 named 1 under" "$(cg boot.wd | sed 's/ own / /; s/ shared / /')"
    fi
    wd=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    [ -n "$wd" ] && grep -q service.sh "/proc/$wd/cmdline" 2>/dev/null && kill "$wd" 2>/dev/null
    p=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    ctl down >/dev/null
    rm -f "$FAKES/cg-box" "$WGS_DL/wg-CG-1.conf"
fi

if want basic; then
    echo "basic: import, up, handshake, kill switch, down"
    reset_state
    conf "$WGS_DL/wg-BG-1.conf" 203.0.113.10:51820
    check "import" 1 "$(ctl import wg-BG-1.conf | kv imported)"
    check "direct before up" wlan0 "$(route_of)"
    ctl up wg-BG-1 >/dev/null
    check "state after up (no handshake yet)" handshaking "$(st state)"
    check "traffic into the tunnel" wgs0 "$(route_of)"
    date +%s > "$STATE/fake_hs"
    ctl status >/dev/null
    check "state with a handshake" up "$(st state)"
    ip link set wgs0 down
    ip route del default dev wgs0 table 51820 2>/dev/null
    check "kill switch backstop while wgs0 has no route" blocked "$(route_of)"
    ctl status >/dev/null
    check "routes repaired by a tick" wgs0 "$(route_of)"
    ctl down >/dev/null
    check "state after down" off "$(st state)"
    check "direct after down" wlan0 "$(route_of)"
fi

if want endpoint_rule; then
    echo "endpoint_rule: rule 5000 knows the new endpoint before the first handshake"
    reset_state
    export WGS_IPLOG="$RUN/iplog"; rm -f "$WGS_IPLOG"
    conf "$WGS_DL/wg-SE-1.conf" 203.0.113.71:51820
    conf "$WGS_DL/wg-SE-2.conf" 203.0.113.72:51820
    conf "$WGS_DL/wg-SE-3.conf" 203.0.113.73:51820
    for n in wg-SE-1 wg-SE-2 wg-SE-3; do ctl import "$n.conf" >/dev/null; done
    WGS_IP="$FAKES/ipo" ctl up wg-SE-1 >/dev/null
    check "first tunnel: new link comes up with its endpoint rule" "link: 203.0.113.71 " "$(grep '^link' "$WGS_IPLOG" | tail -n 1)"
    rm -f "$WGS_IPLOG"
    WGS_IP="$FAKES/ipo" ctl up wg-SE-2 >/dev/null
    check "switch: the new endpoint's rule, the old one gone, before setconf" "addr: 203.0.113.72 " "$(grep '^addr' "$WGS_IPLOG" | tail -n 1)"
    check "switch: one endpoint rule afterwards" "1 1" "$(ip rule | grep -c '^5000:') $(ip rule | grep -c '^5000:.*to 203.0.113.72 ')"
    rm -f "$WGS_IPLOG"
    ip link del wgs0                         # recovery: wgs0 is created again
    WGS_IP="$FAKES/ipo" ctl up wg-SE-3 >/dev/null
    check "new link on another endpoint: its rule first" "link: 203.0.113.73 " "$(grep '^link' "$WGS_IPLOG" | tail -n 1)"
    ctl down >/dev/null
    check "down: no endpoint rule left" 0 "$(ip rule | grep -c '^5000:')"
    unset WGS_IPLOG
fi

if want status_backslash; then
    echo "status_backslash: a backslash in a status value is written as it is"
    reset_state
    conf "$WGS_DL/wg-AT-1.conf" 203.0.113.81:51820
    ctl import wg-AT-1.conf >/dev/null
    ctl up wg-AT-1 >/dev/null
    # the tunnel file edited by root afterwards: the error quotes the raw Endpoint
    sed -i 's#^Endpoint = .*#Endpoint = vpn\\cx.example:51820#' "$WGS_DATA/tunnels/wg-AT-1.conf"
    ctl status >/dev/null
    check "reason kept with its backslash" "invalid_tunnel: Endpoint must be an IPv4 address, an IPv6 address in brackets or a host name (got 'vpn\\cx.example:51820')" "$(st reason)"
    check "keys after it still written" wg-AT-1 "$(st tunnel)"
    ctl down >/dev/null
fi

if want killswitch_off; then
    echo "killswitch_off: down tunnel goes direct"
    reset_state
    conf "$WGS_DL/wg-NL-1.conf" 203.0.113.11:51820
    ctl import wg-NL-1.conf >/dev/null
    ctl set killswitch 0 >/dev/null
    ctl up wg-NL-1 >/dev/null
    check "handshaking + kill switch off = direct" wlan0 "$(route_of)"
    ctl set killswitch 1 >/dev/null
    check "kill switch on = through the tunnel" wgs0 "$(route_of)"
fi

if want validate; then
    echo "validate: endpoint and address checks"
    reset_state
    for ep in 203.0.113.1:0 203.0.113.1:65536 203.0.113.1:99999 999.1.1.1:51820 1.2.3:51820 1.2.3.4.5:51820 010.1.1.1:51820 203.0.113.01:51820; do
        conf "$WGS_DL/bad.conf" "$ep"
        check "endpoint $ep refused" 0 "$(ctl import bad.conf | kv imported)"
    done
    conf "$WGS_DL/ok.conf" 203.0.113.1:65535
    check "endpoint port 65535 accepted" 1 "$(ctl import ok.conf | kv imported)"
    conf "$WGS_DL/host.conf" vpn.example.com:51820
    check "host name endpoint accepted" 1 "$(ctl import host.conf | kv imported)"
    conf "$WGS_DL/addr.conf" 203.0.113.1:51820
    sed -i 's#^Address = .*#Address = 10.2.0.300/32#' "$WGS_DL/addr.conf"
    check "address 10.2.0.300 refused" 0 "$(ctl import addr.conf | kv imported)"
    sed -i 's#^Address = .*#Address = 10.2.0.2/33#' "$WGS_DL/addr.conf"
    check "address prefix /33 refused" 0 "$(ctl import addr.conf | kv imported)"
    sed -i 's#^Address = .*#Address = 10.2.0.2/24, fd00::2/128#' "$WGS_DL/addr.conf"
    check "address /24 + IPv6 accepted" 1 "$(ctl import addr.conf | kv imported)"
    sed -i 's#^Address = .*#Address = 10.2.0.02/32#' "$WGS_DL/addr.conf"
    check "address 10.2.0.02 (leading zero) refused" 0 "$(ctl import addr.conf | kv imported)"
    conf "$WGS_DL/zero.conf" 203.0.113.0:51820
    sed -i 's#^Address = .*#Address = 10.0.0.2/32#' "$WGS_DL/zero.conf"
    check "octets that are 0 accepted" 1 "$(ctl import zero.conf | kv imported)"
fi

if want zipslip; then
    echo "zipslip: an export zip cannot write outside the import folder"
    reset_state
    if command -v python3 >/dev/null; then
        conf "$RUN/inner.conf" 203.0.113.12:51820
        python3 -I - "$WGS_DL/evil.zip" "$RUN/inner.conf" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.write(sys.argv[2], "../../../escaped.conf")
    z.write(sys.argv[2], "a/../../../../mid.conf")
EOF
        ctl import evil.zip >/dev/null 2>&1
        check "nothing written outside tunnels/" "" "$(find "$RUN" \( -name escaped.conf -o -name mid.conf \) -not -path "$WGS_DATA/tunnels/*")"
    else
        echo "  skip (python3 missing)"
    fi
fi

if want zipnames; then
    echo "zipnames: zip entries with spaces are imported and restored, entries with the same name are not imported twice"
    reset_state
    if command -v python3 >/dev/null; then
        conf "$RUN/inner.conf" 203.0.113.16:51820
        python3 -I - "$WGS_DL/spaces.zip" "$RUN/inner.conf" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.write(sys.argv[2], "my vpn.conf")
    z.write(sys.argv[2], "dir with space/NL *.conf")
EOF
        out=$(ctl import spaces.zip 2>&1)
        check "both entries imported" 2 "$(echo "$out" | kv imported)"
        check "name with a space sanitized" "yes yes" "$([ -f "$WGS_DATA/tunnels/my_vpn.conf" ] && echo yes || echo no) $([ -f "$WGS_DATA/tunnels/NL__.conf" ] && echo yes || echo no)"
        ctl removeall >/dev/null
        mkdir -p "$WGS_BACKUP_ROOT"; cp "$WGS_DL/spaces.zip" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
        out=$(ctl restore 2>&1)
        check "restore: both entries imported" 2 "$(echo "$out" | kv imported)"
        rm -f "$WGS_BACKUP_ROOT/wg-shield-backup.zip" "$WGS_DL/spaces.zip"
        # entries that come out with the same tunnel name (characters made "_",
        # a folder, the 40-character cut): one of each pair is imported, the
        # other skipped with the reason; a tunnel there before is replaced
        ctl removeall >/dev/null
        conf "$WGS_DL/a_b.conf" 203.0.113.120:51820
        ctl import a_b.conf >/dev/null
        conf "$RUN/c1.conf" 203.0.113.121:51820; conf "$RUN/c2.conf" 203.0.113.122:51820
        python3 -I - "$WGS_DL/same.zip" "$RUN/c1.conf" "$RUN/c2.conf" <<'EOF2'
import sys, zipfile
l = "L" * 40
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for a, b in (("a+b.conf", "a=b.conf"), (l + "x.conf", l + "y.conf"), ("x/BG.conf", "y/BG.conf")):
        z.write(sys.argv[2], a); z.write(sys.argv[3], b)
EOF2
        out=$(ctl import same.zip 2>&1)
        check "same name: one of each pair imported, the other skipped" "3 3" "$(echo "$out" | kv imported) $(echo "$out" | kv skipped)"
        check "same name: the reason for each skipped one" 3 "$(echo "$out" | grep -c '^skipped=.* reason=another file of this import is imported as ')"
        check "same name: the tunnel there before replaced, by one of the pair" "1 yes" "$(echo "$out" | grep -c '^replaced=a_b ') $(grep -qE '^Endpoint = 203\.0\.113\.12[12]:' "$WGS_DATA/tunnels/a_b.conf" && echo yes || echo no)"
        check "same name: three tunnels, no other file" "BG LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL a_b" "$(ctl list | sed -n 's/^tunnel=\([^ ]*\) .*/\1/p' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
        ctl removeall >/dev/null
        cp "$WGS_DL/same.zip" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
        out=$(ctl restore 2>&1)
        check "same name, restore: one of each pair imported, the other skipped" "3 3" "$(echo "$out" | kv imported) $(echo "$out" | kv skipped)"
        rm -f "$WGS_BACKUP_ROOT/wg-shield-backup.zip" "$WGS_DL/same.zip" "$WGS_DL/a_b.conf" "$RUN/c1.conf" "$RUN/c2.conf"
    else
        echo "  skip (python3 missing)"
    fi
fi

if want lock; then
    echo "lock: settings changes wait for the watchdog's lock"
    reset_state
    conf "$WGS_DL/wg-DE-1.conf" 203.0.113.13:51820
    ctl import wg-DE-1.conf >/dev/null
    ctl up wg-DE-1 >/dev/null
    # a tick in progress: the lock is held by a live process
    sleep 30 & holder=$!
    mkdir "$STATE/lock" && echo "$holder" > "$STATE/lock/pid"
    ctl down >/dev/null 2>&1 & c=$!
    sleep 2
    check "settings untouched while the lock is held" wg-DE-1 "$(sed -n 's/^ACTIVE=//p' "$WGS_DATA/settings.conf")"
    rm -rf "$STATE/lock"; kill "$holder" 2>/dev/null; wait "$c"
    check "down applied once the lock is free" "" "$(sed -n 's/^ACTIVE=//p' "$WGS_DATA/settings.conf")"
    check "state off" off "$(st state)"
    check "lock released by ctl" no "$([ -d "$STATE/lock" ] && echo yes || echo no)"
    # a failing command under the lock must not leave it behind
    ctl set killswitch 7 >/dev/null 2>&1
    ctl up no-such-tunnel >/dev/null 2>&1
    check "lock released after a failed command" no "$([ -d "$STATE/lock" ] && echo yes || echo no)"
fi

if want lock_stale; then
    echo "lock_stale: two processes take over a dead holder's lock - one gets it"
    reset_state; mkdir -p "$STATE"
    # both see the dead holder; kill -0 is slowed down so that the second one
    # decides only after the first has taken the lock over
    taker() {  # taker DELAY
        $TSH -c '. "$WGS_MODDIR/sh/common.sh"; D=$1; kill() { sleep "$D"; command kill "$@"; }
            if lock_try; then echo "$$" >> "$2"; sleep 2; fi' sh "$1" "$RUN/got"
    }
    sleep 0 & dead=$!; wait "$dead"
    rm -rf "$STATE/lock" "$RUN/got"; mkdir "$STATE/lock"; echo "$dead" > "$STATE/lock/pid"
    taker 0.3 & t1=$!; taker 0.9 & t2=$!
    sleep 1.5
    check "two takers: one holds the lock" 1 "$(grep -c . "$RUN/got" 2>/dev/null || echo 0)"
    check "the lock is the holder's" "$(head -n 1 "$RUN/got" 2>/dev/null)" "$(cat "$STATE/lock/pid" 2>/dev/null)"
    check "no takeover left inside the lock" no "$([ -d "$STATE/lock/takeover" ] && echo yes || echo no)"
    wait "$t1" "$t2"
    # a takeover left behind by a taker that died: cleared after 30 s
    rm -rf "$STATE/lock" "$RUN/got"; mkdir -p "$STATE/lock/takeover"; echo "$dead" > "$STATE/lock/pid"
    touch -d '@'"$(( $(date +%s) - 60 ))" "$STATE/lock/takeover"
    $TSH -c '. "$WGS_MODDIR/sh/common.sh"; lock_try; lock_try && echo got' > "$RUN/got"
    check "old takeover left behind: lock taken on the next try" got "$(cat "$RUN/got")"
    rm -rf "$STATE/lock" "$RUN/got"
fi

if want backup; then
    echo "backup: zip written, checked, restored"
    reset_state
    conf "$WGS_DL/wg-BG-2.conf" 203.0.113.14:51820
    conf "$WGS_DL/wg-BG-3.conf" 203.0.113.15:51820
    ctl import wg-BG-2.conf >/dev/null; ctl import wg-BG-3.conf >/dev/null
    ctl fav add wg-BG-3 >/dev/null
    check "backup" 2 "$(ctl backup | kv backed_up)"
    check "zip readable by unzip" 0 "$(unzip -tq "$WGS_BACKUP_ROOT/wg-shield-backup.zip" >/dev/null 2>&1; echo $?)"
    ctl removeall >/dev/null
    out=$(ctl restore)
    check "restore imported" 2 "$(echo "$out" | kv imported)"
    check "restore favorites" 1 "$(echo "$out" | kv favorites)"
    check "restore: one log line with the counts, every log line dated" "1 0" "$(grep -c '\] ctl: restore from .* - 2 imported, 0 skipped$' "$WGS_DATA/logs/wg-shield.log") $(grep -cvE '^([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}|boot \+[0-9]+s) \[' "$WGS_DATA/logs/wg-shield.log")"
    # the backup folder is shared storage (apps with all-files access write
    # there): a list file there that an app rewrites while the backup runs
    # must not reach root's shell arithmetic. The stand-in busybox appends a
    # line to every .list file in the backup folder on each gzip call.
    cat > "$FAKES/bb-listtamper" <<'EOF'
#!/bin/sh
a=$1; shift
if [ "$a" = gzip ]; then
    for f in "$WGS_BACKUP_ROOT"/.*.list; do
        [ -f "$f" ] && printf '%s\n' 'evil.conf|xxxx|a[$(touch${IFS}$S1_RUN/s1-pwned)]|0' >> "$f"
    done
fi
[ -n "$S1_REALBB" ] && exec "$S1_REALBB" "$a" "$@"
exec "$a" "$@"
EOF
    chmod 755 "$FAKES/bb-listtamper"
    rm -f "$RUN/s1-pwned" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
    out=$(S1_RUN="$RUN" S1_REALBB="${WGS_TEST_BB:-}" WGS_BB="$FAKES/bb-listtamper" ctl backup 2>&1)
    check "backup, list tampered in shared storage: no command from it ran" no "$([ -e "$RUN/s1-pwned" ] && echo yes || echo no)"
    check "backup, list tampered in shared storage: backed up" 2 "$(echo "$out" | kv backed_up)"
    check "backup, list tampered in shared storage: zip entries" "backup-info.txt favorites.txt wg-BG-2.conf wg-BG-3.conf" "$(unzip -Z1 "$WGS_BACKUP_ROOT/wg-shield-backup.zip" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//')"
    check "backup, list tampered in shared storage: no list file left there" 0 "$(find "$WGS_BACKUP_ROOT" -name '*.list' | wc -l)"
    rm -f "$RUN/s1-pwned" "$FAKES/bb-listtamper"
fi

# tick until the status key has the value (at most N ticks, 1.1 s apart)
tick_until() {  # tick_until KEY VALUE N
    _n=0
    while [ "$_n" -lt "$3" ]; do
        ctl status >/dev/null 2>&1
        [ "$(st "$1")" = "$2" ] && return 0
        sleep 1.1; _n=$((_n + 1))
    done
    return 1
}
setting() { sed -n "s/^$1=//p" "$WGS_DATA/settings.conf"; }

if want heal; then
    echo "heal: restarts, then auto-switch skips the failed server address"
    reset_state
    conf "$WGS_DL/wg-BG-1.conf" 203.0.113.21:51820
    conf "$WGS_DL/wg-BG-2.conf" 203.0.113.21:51820     # same server as BG-1
    conf "$WGS_DL/wg-BG-3.conf" 203.0.113.22:51820
    conf "$WGS_DL/wg-NL-1.conf" 203.0.113.23:51820
    for n in wg-BG-1 wg-BG-2 wg-BG-3 wg-NL-1; do ctl import "$n.conf" >/dev/null; done
    ctl set autoswitch 1 >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-BG-1 >/dev/null
    check "up" up "$(st state)"
    echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"     # last handshake 5 min ago
    tick_until recover "restart 1/2" 3; check "restart 1" "restart 1/2" "$(st recover)"
    tick_until recover "restart 2/2" 4; check "restart 2" "restart 2/2" "$(st recover)"
    tick_until recover "switch wg-BG-3" 4; check "switch to the same country, other address" "switch wg-BG-3" "$(st recover)"
    check "settings follow the switch" wg-BG-3 "$(setting ACTIVE)"
    check "kill switch held during recovery" wgs0 "$(route_of)"
    date +%s > "$STATE/fake_hs"
    tick_until state up 3; check "up on the new tunnel" up "$(st state)"
    check "recovery finished" "" "$(st recover)"
    check "switch notified" 1 "$(grep -c 'notification: wg-BG-1 does not answer.*Switched to wg-BG-3' "$WGS_DATA/logs/wg-shield.log")"
    echo "heal: nothing helps - back to the picked tunnel, one notification"
    ctl up wg-NL-1 >/dev/null
    echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"
    tick_until recover failed 14; check "recovery gave up" failed "$(st recover)"
    check "back on the picked tunnel" wg-NL-1 "$(setting ACTIVE)"
    check "state down" down "$(st state)"
    check "kill switch keeps traffic in the dead tunnel" wgs0 "$(route_of)"
    check "failure notified once" 1 "$(grep -c 'notification: wg-NL-1 does not answer' "$WGS_DATA/logs/wg-shield.log")"
fi

if want heal_removed; then
    echo "heal_removed: the tunnel a recovery switched away from is deleted"
    reset_state
    conf "$WGS_DL/wg-BG-1.conf" 203.0.113.21:51820
    conf "$WGS_DL/wg-BG-3.conf" 203.0.113.22:51820
    for n in wg-BG-1 wg-BG-3; do ctl import "$n.conf" >/dev/null; done
    ctl set autoswitch 1 >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-BG-1 >/dev/null
    echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"
    tick_until recover "switch wg-BG-3" 10; check "switched to the other tunnel" "switch wg-BG-3" "$(st recover)"
    ctl remove wg-BG-1 >/dev/null
    tick_until recover failed 14; ctl status >/dev/null
    check "the deleted tunnel is not taken up again" wg-BG-3 "$(setting ACTIVE)"
    check "state down, not an error" down "$(st state)"
    check "kill switch still holds" wgs0 "$(route_of)"
fi

if want pause; then
    echo "pause: direct for a while, resume"
    reset_state
    conf "$WGS_DL/wg-DE-2.conf" 203.0.113.31:51820
    ctl import wg-DE-2.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-DE-2 >/dev/null
    desc() { sed -n 's/^description=.*Status: //p' "$MOD/module.prop"; }
    b=$(date -d "@$(( $(date +%s) + 300 ))" +%H:%M)
    ctl pause 5 >/dev/null
    a=$(date -d "@$(( $(date +%s) + 300 ))" +%H:%M)
    check "paused" paused "$(st state)"
    check "paused = direct" wlan0 "$(route_of)"
    d=$(desc)
    case "$d" in "⏸️ Paused until $b · direct connection"|"⏸️ Paused until $a · direct connection") d=ok ;; esac
    check "the card says when the pause ends (the clock now + 5 min)" ok "$d"
    ctl resume >/dev/null
    check "resumed" up "$(st state)"
    check "resumed = tunnel" wgs0 "$(route_of)"
    check "resumed: the end time is gone, the card says protected" "no 🟢 Protected · wg-DE-2" "$([ -e "$STATE/pause_end" ] && echo yes || echo no) $(desc)"
    # a date that answers the clock (PD_HMS) and the year (PD_YEAR) as asked
    mkdir -p "$RUN/pdate"
    cat > "$RUN/pdate/date" <<EOF
#!/bin/sh
case "\$*" in
    +%Y) [ -z "\$PD_YEAR" ] || { echo "\$PD_YEAR"; exit 0; } ;;
    "+%H %M %S") [ -z "\$PD_HMS" ] || { echo "\$PD_HMS"; exit 0; } ;;
esac
exec "$(command -v date)" "\$@"
EOF
    chmod 755 "$RUN/pdate/date"
    pctl() { local hms=$1 yr=$2; shift 2; PATH="$RUN/pdate:$PATH" PD_HMS="$hms" PD_YEAR="$yr" ctl "$@"; }
    pctl "14 30 00" "" pause 5 >/dev/null
    check "paused at 14:30 for 5 min: the card says until 14:35" "⏸️ Paused until 14:35 · direct connection" "$(desc)"
    i=$(ls -i "$MOD/module.prop")
    pctl "03 07 00" "" status >/dev/null; pctl "03 07 00" "" status >/dev/null
    check "later checks do not rewrite the card" "$i ⏸️ Paused until 14:35 · direct connection" "$(ls -i "$MOD/module.prop") $(desc)"
    pctl "08 09 59" "" pause 60 >/dev/null
    check "paused again while paused (at 08:09:59 for 1 h): the new end, until 09:09" "⏸️ Paused until 09:09 · direct connection" "$(desc)"
    pctl "20 00 00" "" pause 600 >/dev/null
    check "paused at 20:00 for 10 h: until 06:00, the time alone" "⏸️ Paused until 06:00 · direct connection" "$(desc)"
    pctl "23 59 30" "" pause 1 >/dev/null
    check "paused at 23:59:30 for 1 min: until 00:00" "⏸️ Paused until 00:00 · direct connection" "$(desc)"
    pctl "23 55 00" "" pause 5 >/dev/null
    check "paused at 23:55:00 for 5 min: ends at midnight exactly, until 00:00" "⏸️ Paused until 00:00 · direct connection" "$(desc)"
    pctl "14 30 00" 1970 pause 5 >/dev/null
    check "paused before the clock is set: no time, no end file" "paused no ⏸️ Paused · direct connection" "$(st state) $([ -e "$STATE/pause_end" ] && echo yes || echo no) $(desc)"
    pctl "14 30 00" "" pause 5 >/dev/null
    echo $(( $(cut -d. -f1 /proc/uptime) - 1 )) > "$STATE/pause_until"
    ctl status >/dev/null
    check "the pause runs out: the end time is gone, the card says protected" "up no 🟢 Protected · wg-DE-2" "$(st state) $([ -e "$STATE/pause_end" ] && echo yes || echo no) $(desc)"
    pctl "14 30 00" "" pause 5 >/dev/null
    ctl down >/dev/null
    check "tunnel off while paused: the end time is gone" "off no" "$(st state) $([ -e "$STATE/pause_end" ] && echo yes || echo no)"
    ctl up wg-DE-2 >/dev/null
    pctl "14 30 00" "" pause 5 >/dev/null
    $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
    check "a reboot ends the pause and its end time" "no no" "$([ -e "$STATE/pause_until" ] && echo yes || echo no) $([ -e "$STATE/pause_end" ] && echo yes || echo no)"
    ctl status >/dev/null
    ctl remove wg-DE-2 >/dev/null
    check "removing the active tunnel turns it off" off "$(st state)"
    check "off = direct" wlan0 "$(route_of)"
fi

if want networks; then
    echo "networks: loss of the default network, a second network"
    reset_state
    conf "$WGS_DL/wg-FR-1.conf" 203.0.113.41:51820
    ctl import wg-FR-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-FR-1 >/dev/null
    ip rule del pref 31000; ip rule del pref 16000
    ctl status >/dev/null
    check "no network: still captured (not direct)" wgs0 "$(route_of)"
    check "no network: no wlan0 rules left" 0 "$(ip rule | grep -c 'lookup 1028')"
    ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ctl status >/dev/null
    check "network back: tunnel" wgs0 "$(route_of)"
    # mobile data next to Wi-Fi: netId 101, table 1029
    ip link add rmnet0 type veth peer name rmnet0p && ip link set rmnet0p up && ip link set rmnet0 up
    ip addr add 10.64.0.2/24 dev rmnet0
    ip route add 10.64.0.0/24 dev rmnet0 table 1029
    ip route add default via 10.64.0.1 dev rmnet0 table 1029
    echo "1029 rmnet0" >> "$WGS_RT_TABLES"
    echo "101 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x10065/0x1ffff iif lo lookup 1029
    ctl status >/dev/null
    dev_of() { ip route get 1.1.1.1 mark "$1" ${2:+uid $2} 2>&1 | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1; }
    check "socket bound to mobile data -> tunnel" wgs0 "$(dev_of 0x10065)"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        check "Android's check on mobile data stays on it" rmnet0 "$(dev_of 0x10065 1073)"
        check "captive portal app stays on Wi-Fi" wlan0 "$(dev_of 0x10064 10050)"
    else
        echo "  skip uid exemptions (no subuid range: unshare --map-auto failed)"
    fi
    check "status lists it" 1 "$(st nets | grep -c '1029/tunnel')"
    [ "$(st nets | grep -c '1029/tunnel')" = 1 ] || echo "    nets=$(st nets)"
    # an IMS-like restricted network (permission bits 18-19 = SYSTEM): left alone
    ip rule add pref 16000 fwmark 0xd0066/0xdffff iif lo lookup 1029
    ctl status >/dev/null
    check "restricted carrier network not captured" rmnet0 "$(dev_of 0xd0066)"
    ip rule del pref 16000 fwmark 0xd0066/0xdffff iif lo lookup 1029
    ip rule del pref 16000 fwmark 0x10065/0x1ffff iif lo lookup 1029
    ctl status >/dev/null
    check "its rules go with it" 0 "$(ip rule | grep -c 'fwmark 0x65/0xffff')"
    sed -i '/^101 /d' "$RUN/networks"
fi

if want exempt_system; then
    echo "exempt_system: only a system package is taken for the login page's exemption (5014)"
    reset_state
    # pm with -s lists the system packages only; an app anyone can install
    # may carry "captiveportal" in its name (made-up uid 10999)
    cat > "$FAKES/pm-3p" <<'EOF'
#!/bin/sh
echo "package:com.android.captiveportallogin uid:10050"
case " $* " in *" -s "*) ;; *) echo "package:com.example.captiveportal uid:10999" ;; esac
EOF
    chmod 755 "$FAKES/pm-3p"
    conf "$WGS_DL/wg-EX-1.conf" 203.0.113.42:51820
    ctl import wg-EX-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    WGS_PM="$FAKES/pm-3p" ctl up wg-EX-1 >/dev/null
    check "exempt uids: Android's check and the system login app, not the installed app" "1073 10050" "$(sed 's/ *$//' "$STATE/exempt_uids")"
    check "no 5014 rule for the installed app's uid" "0 2" "$(grep -c 'uidrange 10999-10999' "$STATE/rules.want") $(grep -c 'uidrange 10050-10050' "$STATE/rules.want")"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        ex_dev() { ip route get 1.1.1.1 mark 0x10064 uid "$1" 2>&1 | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1; }
        check "the installed app's traffic on Wi-Fi goes into the tunnel, the login app's stays on Wi-Fi" "wgs0 wlan0" "$(ex_dev 10999) $(ex_dev 10050)"
    else
        echo "  skip uid routes (no subuid range: unshare --map-auto failed)"
    fi
    ctl down >/dev/null
fi

if want exempt_users; then
    echo "exempt_users: the login app's uid in every user pm lists gets rule 5014"
    reset_state
    # pm lists one uid per user the app is in, joined by "," (a second user's
    # is 10*100000 + 10050 on a phone; the harness namespace maps uids up to
    # 65536 only, so a made-up 60050 stands for it)
    printf '#!/bin/sh\necho "package:com.android.captiveportallogin uid:10050,60050"\n' > "$FAKES/pm-mu"
    chmod 755 "$FAKES/pm-mu"
    conf "$WGS_DL/wg-EU-1.conf" 203.0.113.43:51820
    ctl import wg-EU-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    WGS_PM="$FAKES/pm-mu" ctl up wg-EU-1 >/dev/null
    check "exempt uids: the login app in both users" "1073 10050 60050" "$(sed 's/ *$//' "$STATE/exempt_uids")"
    check "a 5014 rule per user, both families" "2 2" "$(grep -c 'uidrange 10050-10050' "$STATE/rules.want") $(grep -c 'uidrange 60050-60050' "$STATE/rules.want")"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        eu_dev() { ip route get 1.1.1.1 mark 0x10064 uid "$1" 2>&1 | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1; }
        check "the second user's login app stays on Wi-Fi, another app goes into the tunnel" "wlan0 wgs0" "$(eu_dev 60050) $(eu_dev 60051)"
    else
        echo "  skip uid routes (no subuid range: unshare --map-auto failed)"
    fi
    ctl down >/dev/null
fi

if want watchdog; then
    echo "watchdog: service.sh, ip monitor fast capture, restart"
    reset_state
    conf "$WGS_DL/wg-IT-1.conf" 203.0.113.51:51820
    ctl import wg-IT-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-IT-1 >/dev/null
    WGS_FAST=1000 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 &
    _n=0; while [ ! -s "$STATE/monitor.pid" ] && [ "$_n" -lt 50 ]; do sleep 0.1; _n=$((_n + 1)); done
    sleep 0.5
    wd=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    check "watchdog running" yes "$(kill -0 "$wd" 2>/dev/null && echo yes || echo no)"
    check "network watch running" yes "$(p=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$p" ] && kill -0 "$p" 2>/dev/null && echo yes || echo no)"
    echo "102 INTERNET&NOT_RESTRICTED&TRUSTED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x10066/0x1ffff iif lo lookup 1028
    _n=0; while ! ip rule | grep -q '^5022:.*fwmark 0x66/0xffff'; do [ "$_n" -ge 30 ] && break; sleep 0.1; _n=$((_n + 1)); done
    check "new network captured within 3 s" yes "$(ip rule | grep -q '^5022:.*fwmark 0x66/0xffff' && echo yes || echo no)"
    out=$(ctl restart)
    check "restart" 1 "$(echo "$out" | kv restarted)"
    wd2=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    check "old watchdog gone" no "$(kill -0 "$wd" 2>/dev/null && echo yes || echo no)"
    check "new watchdog running" yes "$( [ "$wd2" != "$wd" ] && kill -0 "$wd2" 2>/dev/null && echo yes || echo no)"
    kill "$wd2" 2>/dev/null; sleep 0.5
    p=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    ip rule del pref 16000 fwmark 0x10066/0x1ffff iif lo lookup 1028
    sed -i '/^102 /d' "$RUN/networks"
fi

if want dns; then
    echo "dns: app DNS goes to the tunnel's DNS while it captures traffic"
    nat() { cat "$WGS_IPT_DIR/nat" 2>/dev/null; }
    hasnat() { nat | grep -qxF -- "$1" && echo yes || echo no; }
    J="-A OUTPUT -j wgs_dns"; DN="-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53"
    JS="-A POSTROUTING -j wgs_dnss"; SN="-A wgs_dnss -o wgs0 -d 10.2.0.1 -p udp --dport 53 ! -s 10.2.0.2 -j SNAT --to-source 10.2.0.2"
    export WGS_IP="$FAKES/ipn"
    reset_state; rm -rf "$WGS_IPT_DIR"
    conf "$WGS_DL/wg-DE-1.conf" 203.0.113.61:51820
    ctl import wg-DE-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-DE-1 >/dev/null
    check "OUTPUT jumps to wgs_dns" yes "$(hasnat "$J")"
    check "udp 53 DNAT to the tunnel DNS" yes "$(hasnat "$DN")"
    check "tcp 53 DNAT to the tunnel DNS" yes "$(hasnat "-A wgs_dns -o wgs0 -p tcp --dport 53 -j DNAT --to-destination 10.2.0.1:53")"
    check "only the two DNAT rules (nothing by uid, no LAN resolver)" 2 "$(nat | grep -c -- '^-A wgs_dns ')"
    check "logged" 1 "$(grep -c "apps use the tunnel's DNS 10.2.0.1" "$WGS_DATA/logs/wg-shield.log")"
    check "Wi-Fi LAN resolver stays local (no DNAT on wlan0)" no "$(nat | grep -q -- '-o wlan0' && echo yes || echo no)"
    check "no SNAT chain" "no no" "$(hasnat "$JS") $(nat | grep -qx -- '-N wgs_dnss' && echo yes || echo no)"
    check "status dns=tunnel" "tunnel 10.2.0.1" "$(st dns) $(st dns_server)"
    # a second captured internet network: nothing per network (its DNS is routed into wgs0)
    echo "1031 rmnetx" >> "$WGS_RT_TABLES"
    echo "103 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1031
    ctl status >/dev/null
    check "second network: chain unchanged" "2 no" "$(nat | grep -c -- '^-A wgs_dns ') $(nat | grep -q rmnetx && echo yes || echo no)"
    ip rule del pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1031
    sed -i '/^103 /d' "$RUN/networks"; sed -i '/^1031 /d' "$WGS_RT_TABLES"
    "$WGS_IPT" -w -t nat -D OUTPUT -j wgs_dns
    ctl status >/dev/null
    check "jump removed by someone else: repaired" yes "$(hasnat "$J")"
    check "repair logged once" 1 "$(grep -c 'changed by someone else - repaired' "$WGS_DATA/logs/wg-shield.log")"
    "$WGS_IPT" -w -t nat -D wgs_dns -o wgs0 -p tcp --dport 53 -j DNAT --to-destination 10.2.0.1:53
    ctl status >/dev/null
    check "rule removed inside the chain: repaired" "2 1" "$(nat | grep -c -- '^-A wgs_dns ') $(nat | grep -cxF -- "$J")"
    # a chain left by an unreleased build (SNAT): removed
    "$WGS_IPT" -w -t nat -N wgs_dnss; "$WGS_IPT" -w -t nat -A wgs_dnss -o wgs0 -j SNAT --to-source 10.2.0.2; "$WGS_IPT" -w -t nat -A POSTROUTING -j wgs_dnss
    ctl status >/dev/null
    check "old SNAT chain removed" "no no" "$(hasnat "$JS") $(nat | grep -qx -- '-N wgs_dnss' && echo yes || echo no)"
    mkdir -p "$WGS_MODULES/dnscrypt-proxy-android"
    ctl status >/dev/null
    check "DNSCrypt installed but not taking DNS (paused): redirect stays" yes "$(hasnat "$DN")"
    DC="-A OUTPUT -p udp -m udp --dport 53 -j DNAT --to-destination 127.0.0.1:5354"
    echo "$DC" >> "$WGS_IPT_DIR/nat"
    ctl status >/dev/null
    check "DNSCrypt Proxy on: no redirect" no "$(hasnat "$J")"
    check "DNSCrypt Proxy on: chain removed" no "$(nat | grep -qx -- '-N wgs_dns' && echo yes || echo no)"
    check "DNSCrypt Proxy on: status" "dnscrypt " "$(st dns) $(st dns_server)"
    check "DNSCrypt Proxy on: logged" 1 "$(grep -c 'DNS: left to DNSCrypt Proxy' "$WGS_DATA/logs/wg-shield.log")"
    grep -vxF -- "$DC" "$WGS_IPT_DIR/nat" > "$WGS_IPT_DIR/nat.n"; mv "$WGS_IPT_DIR/nat.n" "$WGS_IPT_DIR/nat"
    ctl status >/dev/null
    check "DNSCrypt Proxy paused (its DNAT gone): redirect back" yes "$(hasnat "$DN")"
    rm -rf "$WGS_MODULES/dnscrypt-proxy-android"
    ctl set killswitch 0 >/dev/null
    echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"
    ctl status >/dev/null
    check "tunnel down, kill switch off: network DNS again" "no network" "$(hasnat "$J") $(st dns)"
    date +%s > "$STATE/fake_hs"; ctl set killswitch 1 >/dev/null; ctl status >/dev/null
    check "up again: redirect back" yes "$(hasnat "$J")"
    ctl down >/dev/null
    check "down: redirect removed" no "$(hasnat "$J")"
    check "down: chain removed" no "$(nat | grep -qx -- '-N wgs_dns' && echo yes || echo no)"
    check "down: status dns empty" "" "$(st dns)"
    sed -i 's#^DNS = .*#DNS = fd00::53, 10.2.0.9, example.lan#' "$WGS_DL/wg-DE-1.conf"
    ctl import wg-DE-1.conf >/dev/null; ctl up wg-DE-1 >/dev/null
    check "first IPv4 of the DNS line" yes "$(hasnat "-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.9:53")"
    ctl down >/dev/null
    sed -i '/^DNS = /d' "$WGS_DL/wg-DE-1.conf"
    ctl import wg-DE-1.conf >/dev/null; ctl up wg-DE-1 >/dev/null
    check "no DNS line: DNS left alone" "no network" "$(hasnat "$J") $(st dns)"
    ctl down >/dev/null
    conf "$WGS_DL/wg-DE-1.conf" 203.0.113.61:51820
    ctl import wg-DE-1.conf >/dev/null
    WGS_IPT="$RUN/no-iptables" ctl up wg-DE-1 >/dev/null
    WGS_IPT="$RUN/no-iptables" ctl status >/dev/null; WGS_IPT="$RUN/no-iptables" ctl status >/dev/null
    check "no iptables: one warning, no state" "1 no" "$(grep -c "could not send DNS to 10.2.0.1" "$WGS_DATA/logs/wg-shield.log") $([ -f "$STATE/dns.want" ] && echo yes || echo no)"
    check "no iptables: traffic still through the tunnel" wgs0 "$(route_of)"
    ctl down >/dev/null
    export WGS_IP="$REALIP"
fi

if want dns_reboot; then
    echo "dns_reboot: after a reboot the DNS redirect is set up as new, not as repaired"
    export WGS_IP="$FAKES/ipn"
    reset_state; rm -rf "$WGS_IPT_DIR"
    conf "$WGS_DL/wg-DE-4.conf" 203.0.113.63:51820
    ctl import wg-DE-4.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-DE-4 >/dev/null
    check "redirect on before the reboot" 1 "$(grep -c "apps use the tunnel's DNS 10.2.0.1" "$WGS_DATA/logs/wg-shield.log")"
    rm -rf "$WGS_IPT_DIR"                 # a reboot empties iptables
    $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
    ctl status >/dev/null
    check "after the reboot: no 'removed by someone else' warning" 0 "$(grep -c 'changed by someone else - repaired' "$WGS_DATA/logs/wg-shield.log")"
    check "after the reboot: set up again" 2 "$(grep -c "apps use the tunnel's DNS 10.2.0.1" "$WGS_DATA/logs/wg-shield.log")"
    ctl down >/dev/null
    export WGS_IP="$REALIP"
fi

if want dns_route; then
    echo "dns_route: only DNS the routing sends into the tunnel is redirected (real iptables)"
    IPTR=$(command -v iptables 2>/dev/null)
    if [ -z "$IPTR" ] || ! command -v python3 >/dev/null || ! command -v nft >/dev/null || ! "$IPTR" -w -t nat -L -n >/dev/null 2>&1 || ! "$IPTR" -w -t mangle -L -n >/dev/null 2>&1; then
        echo "  skip (no usable iptables nat/mangle, nft or python3 in the namespace)"
    else
        # the host's iptables-nft turns "-m mark" into a match-everything rule
        # when xt_mark is not loaded (it cannot be loaded from the namespace):
        # those rules go in with nft's own meta mark, the same match
        cat > "$FAKES/iptr" <<EOF
#!/bin/sh
case "\$*" in
    *" -t nat -A "*" -m mark --mark "*" -j RETURN") set -- \$*; exec nft add rule ip nat "\$5" meta mark and "\${9#*/}" == "\${9%/*}" return ;;
esac
exec "$IPTR" "\$@"
EOF
        chmod 755 "$FAKES/iptr"
        IPTR0=$IPTR; IPTR="$FAKES/iptr"
        export WGS_IP="$FAKES/ipn"
        reset_state
        # an IMS-like carrier network (permission SYSTEM): stays outside the tunnel
        ip link add rmnet1 type veth peer name rmnet1p && ip link set rmnet1p up && ip link set rmnet1 up
        ip addr add 10.65.0.2/24 dev rmnet1
        ip route add 10.65.0.0/24 dev rmnet1 table 1030
        ip route add default via 10.65.0.1 dev rmnet1 table 1030
        echo "1030 rmnet1" >> "$WGS_RT_TABLES"
        ip rule add pref 16000 fwmark 0xd0066/0xdffff iif lo lookup 1030
        # and one that shares the Wi-Fi's interface (permission SYSTEM, table wlan0)
        ip rule add pref 16000 fwmark 0xd0067/0xdffff iif lo lookup 1028
        conf "$WGS_DL/wg-DE-3.conf" 203.0.113.62:51820
        ctl import wg-DE-3.conf >/dev/null
        date +%s > "$STATE/fake_hs"
        WGS_IPTS=$(command -v iptables-save) WGS_IPT=$IPTR ctl up wg-DE-3 >/dev/null
        # where one UDP query (socket mark as DnsResolver sets it) leaves:
        # "<out interface> <source> <destination>" from counting rules
        dns_leaves() {  # dns_leaves MARK SERVER
            "$IPTR" -w -t mangle -F POSTROUTING
            for o in wlan0 wgs0 rmnet1; do for s in 192.168.1.50 10.2.0.2 10.65.0.2; do for d in "$2" 10.2.0.1; do
                "$IPTR" -w -t mangle -A POSTROUTING -o "$o" -s "$s" -d "$d" -p udp --dport 53 -j ACCEPT
            done; done; done
            python3 -I -c 'import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_MARK", 36), int(sys.argv[1], 16))
if len(sys.argv) > 3:
    import os
    os.fchown(s.fileno(), int(sys.argv[3]), -1)   # like netd: a root socket handed to the app uid
try:
    s.connect((sys.argv[2], 53)); s.send(b"q")
except OSError:
    pass' "$1" "$2" ${3:+"$3"}
            "$IPTR" -w -t mangle -L POSTROUTING -v -n -x | awk '$1 ~ /^[0-9]+$/ && $1 > 0 { print $7, $8, $9; exit }'
            "$IPTR" -w -t mangle -F POSTROUTING
        }
        # the source address a query has once it is out of wgs0 (after nat
        # POSTROUTING): counted where it arrives, on wgs0's veth peer
        peer=$(ip -o link show wgs0 | sed -n 's/^[0-9]*: wgs0@\([^:]*\):.*/\1/p')
        ip link set "$peer" up
        # wgs0 is a veth here: no ARP for the tunnel DNS (a real wgs0 has none)
        ip neigh replace 10.2.0.1 lladdr "$(ip -o link show "$peer" | sed -n 's/.*link\/ether \([0-9a-f:]*\).*/\1/p')" dev wgs0 nud permanent
        dns_src_out() {  # dns_src_out MARK SERVER [UID]
            "$IPTR" -w -t mangle -F PREROUTING
            for s in 192.168.1.50 10.2.0.2; do
                "$IPTR" -w -t mangle -A PREROUTING -i "$peer" -s "$s" -d 10.2.0.1 -p udp --dport 53 -j ACCEPT
            done
            dns_leaves "$1" "$2" ${3:+"$3"} >/dev/null
            "$IPTR" -w -t mangle -L PREROUTING -v -n -x | awk '$1 ~ /^[0-9]+$/ && $1 > 0 { print $8; f = 1; exit } END { if (!f) print "none" }'
            "$IPTR" -w -t mangle -F PREROUTING
        }
        check "Wi-Fi LAN resolver: stays local" "wlan0 192.168.1.50 192.168.1.1" "$(dns_leaves 0x10064 192.168.1.1)"
        check "resolver reached through the tunnel: tunnel DNS" "wgs0 10.2.0.2 10.2.0.1" "$(dns_leaves 0x10064 198.51.100.53)"
        check "resolver reached through the tunnel: source unchanged" 10.2.0.2 "$(dns_src_out 0x10064 198.51.100.53)"
        if [ "${WGS_UIDS:-0}" = 1 ]; then
            check "app (uid 10000, root socket like netd): tunnel DNS" "wgs0 10.2.0.2 10.2.0.1" "$(dns_leaves 0x10064 198.51.100.53 10000)"
            check "Android's network check (uid 1073, root socket like netd): its network's DNS" "wlan0 192.168.1.50 198.51.100.53" "$(dns_leaves 0x10064 198.51.100.53 1073)"
            check "captive portal login (uid 10050): its network's DNS" "wlan0 192.168.1.50 198.51.100.53" "$(dns_leaves 0x10064 198.51.100.53 10050)"
        else
            echo "  skip uid cases (no --map-auto)"
        fi
        check "carrier service network: its own resolver" "rmnet1 10.65.0.2 10.65.0.53" "$(dns_leaves 0xd0066 10.65.0.53)"
        check "carrier service network on the Wi-Fi interface: its own resolver" "wlan0 192.168.1.50 192.168.1.1" "$(dns_leaves 0xd0067 192.168.1.1)"
        # LAN DNS through the tunnel (landns=1): DNS leaving through the Wi-Fi
        # goes to the tunnel's DNS too, with the tunnel's own source address
        rctl() { WGS_IPTS=$(command -v iptables-save) WGS_IPT=$IPTR ctl "$@"; }
        rctl set landns 1 >/dev/null
        check "landns: set up once, nothing repaired, no warning" "1 0 0" "$(grep -c 'LAN DNS through the tunnel too' "$WGS_DATA/logs/wg-shield.log") $(grep -c "redirect to the tunnel's DNS was changed by someone else" "$WGS_DATA/logs/wg-shield.log") $(grep -c 'could not send DNS' "$WGS_DATA/logs/wg-shield.log")"
        rctl status >/dev/null
        check "landns: the next tick finds the chains as wanted" "1 0" "$(grep -c 'LAN DNS through the tunnel too' "$WGS_DATA/logs/wg-shield.log") $(grep -c "redirect to the tunnel's DNS was changed by someone else" "$WGS_DATA/logs/wg-shield.log")"
        check "landns: Wi-Fi LAN resolver -> tunnel DNS" "wgs0 192.168.1.50 10.2.0.1" "$(dns_leaves 0x10064 192.168.1.1)"
        check "landns: it leaves wgs0 with the tunnel's own address" 10.2.0.2 "$(dns_src_out 0x10064 192.168.1.1)"
        check "landns: resolver reached through the tunnel: as before" "wgs0 10.2.0.2 10.2.0.1" "$(dns_leaves 0x10064 198.51.100.53)"
        check "landns: a query to the tunnel's DNS itself: untouched" "wgs0 10.2.0.2 10.2.0.1" "$(dns_leaves 0x10064 10.2.0.1)"
        if [ "${WGS_UIDS:-0}" = 1 ]; then
            # no exemption by uid is possible; the redirected query must then
            # reach the tunnel's DNS (the IPv4 re-route after DNAT has no uid)
            check "landns: Android's network check (uid 1073), LAN resolver -> tunnel DNS" "wgs0 192.168.1.50 10.2.0.1" "$(dns_leaves 0x10064 192.168.1.1 1073)"
            check "landns: Android's network check: the tunnel's own address" 10.2.0.2 "$(dns_src_out 0x10064 192.168.1.1 1073)"
            check "landns: Android's network check, resolver outside the LAN -> tunnel DNS" "wgs0 192.168.1.50 10.2.0.1" "$(dns_leaves 0x10064 198.51.100.53 1073)"
        else
            echo "  skip landns uid cases (no --map-auto)"
        fi
        check "landns: carrier service network: its own resolver" "rmnet1 10.65.0.2 10.65.0.53" "$(dns_leaves 0xd0066 10.65.0.53)"
        check "landns: carrier service network on the Wi-Fi interface: its own resolver" "wlan0 192.168.1.50 192.168.1.1" "$(dns_leaves 0xd0067 192.168.1.1)"
        # root's lookup of a host-name endpoint (rule 5001) is not redirected
        ip rule add pref 5001 iif lo to 1.1.1.1/32 lookup 1028
        check "landns: the endpoint lookup's resolver around the tunnel: not redirected" "wlan0 192.168.1.50 1.1.1.1" "$(dns_leaves 0x0 1.1.1.1)"
        ip rule del pref 5001
        # the tunnel stops answering (kill switch on): the network's resolver again
        echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"
        rctl status >/dev/null
        check "landns, tunnel not up: Wi-Fi LAN resolver stays local" "no wlan0 192.168.1.50 192.168.1.1" "$([ "$(st state)" = up ] && echo yes || echo no) $(dns_leaves 0x10064 192.168.1.1)"
        check "landns, tunnel down: no SNAT chain" 0 "$("$IPTR" -w -t nat -S 2>/dev/null | grep -c wgs_dnss)"
        check "landns, tunnel down: DNS into the tunnel still to its DNS" "wgs0 10.2.0.2 10.2.0.1" "$(dns_leaves 0x10064 198.51.100.53)"
        date +%s > "$STATE/fake_hs"
        rctl status >/dev/null
        check "landns, up again: Wi-Fi LAN resolver -> tunnel DNS" "up wgs0 192.168.1.50 10.2.0.1" "$(st state) $(dns_leaves 0x10064 192.168.1.1)"
        # a rebuild (here: a new network Android is still checking changes
        # the layout): a query sent between the chain's removal and its new
        # jump still goes to the tunnel's DNS, not to the router
        cat > "$RUN/midq" <<EOF
#!/bin/sh
"$IPTR" -w -t mangle -F POSTROUTING
for o in wlan0 wgs0; do for d in 192.168.1.1 10.2.0.1; do
    "$IPTR" -w -t mangle -A POSTROUTING -o "\$o" -s 192.168.1.50 -d "\$d" -p udp --dport 53 -j ACCEPT
done; done
python3 -I -c 'import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_MARK", 36), 0x10064)
s.connect(("192.168.1.1", 53)); s.send(b"q")'
echo "\$("$IPTR" -w -t nat -S | grep -c '^-A OUTPUT -j wgs_dns\$') \$("$IPTR" -w -t mangle -L POSTROUTING -v -n -x | awk '\$1 ~ /^[0-9]+\$/ && \$1 > 0 { print \$7, \$8, \$9; exit }')" > "$RUN/midq.out"
"$IPTR" -w -t mangle -F POSTROUTING
EOF
        cat > "$FAKES/iptq" <<EOF
#!/bin/sh
case "\$*" in *"-t nat -A OUTPUT -j wgs_dns") [ -f "$RUN/midq.on" ] && { rm -f "$RUN/midq.on"; sh "$RUN/midq"; } ;; esac
exec "$IPTR" "\$@"
EOF
        chmod 755 "$FAKES/iptq"; rm -f "$RUN/midq.out"; : > "$RUN/midq.on"
        ip rule add pref 16000 fwmark 0x10068/0x1ffff iif lo lookup 1031
        WGS_IPTS=$(command -v iptables-save) WGS_IPT="$FAKES/iptq" ctl status >/dev/null
        check "landns, rebuild: a query before the new jump (none yet) -> tunnel DNS" "0 wgs0 192.168.1.50 10.2.0.1" "$(cat "$RUN/midq.out" 2>/dev/null)"
        check "landns, rebuild: then one jump, no copy left" "1 0 wgs0 192.168.1.50 10.2.0.1" "$("$IPTR" -w -t nat -S | grep -c '^-A OUTPUT -j wgs_dns$') $("$IPTR" -w -t nat -S | grep -c -e wgs_dns_n -e wgs_dnss_n) $(dns_leaves 0x10064 192.168.1.1)"
        ip rule del pref 16000 fwmark 0x10068/0x1ffff iif lo lookup 1031
        WGS_IPTS=$(command -v iptables-save) WGS_IPT=$IPTR ctl down >/dev/null
        check "down: real nat table clean" 0 "$("$IPTR" -w -t nat -S 2>/dev/null | grep -c wgs_dns)"
        ip rule del pref 16000 fwmark 0xd0067/0xdffff iif lo lookup 1028
        ip rule del pref 16000 fwmark 0xd0066/0xdffff iif lo lookup 1030
        ip link del rmnet1 2>/dev/null
        sed -i '/^1030 /d' "$WGS_RT_TABLES"
        export WGS_IP="$REALIP"; IPTR=$IPTR0
    fi
fi

if want landns; then
    echo "landns: LAN DNS through the tunnel (opt-in): chain layout, rebuilt with the networks, removed"
    nat() { cat "$WGS_IPT_DIR/nat" 2>/dev/null; }
    hasnat() { nat | grep -qxF -- "$1" && echo yes || echo no; }
    natn() { nat | grep -nxF -- "$1" | head -n 1 | cut -d: -f1; }      # line number of a rule
    J="-A OUTPUT -j wgs_dns"; JS="-A POSTROUTING -j wgs_dnss"
    DW="-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53"
    DL="-A wgs_dns -o wlan0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53"
    DLT="-A wgs_dns -o wlan0 -p tcp --dport 53 -j DNAT --to-destination 10.2.0.1:53"
    SN="-A wgs_dnss -o wgs0 -d 10.2.0.1 -p udp --dport 53 ! -s 10.2.0.2 -j SNAT --to-source 10.2.0.2"
    SNT="-A wgs_dnss -o wgs0 -d 10.2.0.1 -p tcp --dport 53 ! -s 10.2.0.2 -j SNAT --to-source 10.2.0.2"
    export WGS_IP="$FAKES/ipn"
    reset_state; rm -rf "$WGS_IPT_DIR"
    conf "$WGS_DL/wg-LD-1.conf" 203.0.113.64:51820
    ctl import wg-LD-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-LD-1 >/dev/null
    check "default: setting off, only DNS routed into wgs0" "0 2 no no" "$(st landns) $(nat | grep -c -- '^-A wgs_dns ') $(hasnat "$DL") $(hasnat "$JS")"
    # settings written by an older version: no LANDNS line
    grep -v '^LANDNS=' "$WGS_DATA/settings.conf" > "$RUN/settings.old"; cp "$RUN/settings.old" "$WGS_DATA/settings.conf"
    ctl status >/dev/null
    check "settings without the key: off" "0 2" "$(st landns) $(nat | grep -c -- '^-A wgs_dns ')"
    check "set landns: only 0 or 1" 0 "$(ctl set landns 2 2>&1 | kv ok)"
    check "set landns 1" "1 1" "$(ctl set landns 1 | kv ok) $(setting LANDNS)"
    check "status: setting, DNS still the tunnel's, the redirected interface" "1 tunnel 10.2.0.1 wlan0" "$(st landns) $(st dns) $(st dns_server) $(st dns_lan)"
    check "DNS leaving through the Wi-Fi -> tunnel DNS (udp, tcp)" "yes yes" "$(hasnat "$DL") $(hasnat "$DLT")"
    check "DNS routed into the tunnel as before" "yes 1" "$(hasnat "$DW") $(nat | grep -cxF -- "$J")"
    check "SNAT to the tunnel's own address (udp, tcp), one jump" "yes yes 1 2" "$(hasnat "$SN") $(hasnat "$SNT") $(nat | grep -cxF -- "$JS") $(nat | grep -c -- '^-A wgs_dnss ')"
    check "loopback and the tunnel's DNS itself: RETURN, before every redirect" "yes yes" \
        "$([ "$(natn "-A wgs_dns -d 127.0.0.0/8 -j RETURN")" -lt "$(natn "$DW")" ] && echo yes || echo no) $([ "$(natn "-A wgs_dns -d 10.2.0.1 -j RETURN")" -lt "$(natn "$DW")" ] && echo yes || echo no)"
    check "the endpoint lookup's resolvers: RETURN after the wgs0 rules, before the Wi-Fi ones" "yes yes" \
        "$([ "$(natn "-A wgs_dns -d 1.1.1.1 -j RETURN")" -gt "$(natn "$DW")" ] && echo yes || echo no) $([ "$(natn "-A wgs_dns -d 8.8.8.8 -j RETURN")" -lt "$(natn "$DL")" ] && echo yes || echo no)"
    check "nothing by uid" 0 "$(nat | grep -c -- 'owner')"
    check "logged" 1 "$(grep -c 'DNS: LAN DNS through the tunnel too - DNS leaving through wlan0 goes to 10.2.0.1' "$WGS_DATA/logs/wg-shield.log")"
    n0=$(nat | grep -c -- '^-A wgs_dns ')
    ctl status >/dev/null; ctl status >/dev/null
    check "stable: nothing rebuilt by the next ticks" "1 0 $n0" "$(grep -c 'LAN DNS through the tunnel too' "$WGS_DATA/logs/wg-shield.log") $(grep -c "redirect to the tunnel's DNS was changed by someone else" "$WGS_DATA/logs/wg-shield.log") $(nat | grep -c -- '^-A wgs_dns ')"
    # a second internet network that goes through the tunnel: its interface too
    echo "1031 rmnetx" >> "$WGS_RT_TABLES"
    echo "103 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1031
    ctl status >/dev/null
    check "second captured network: its interface redirected too" "yes wlan0,rmnetx" "$(hasnat "-A wgs_dns -o rmnetx -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53") $(st dns_lan | tr ' ' ',')"
    check "second captured network: logged, not as a repair" "2 0" "$(grep -c 'LAN DNS through the tunnel too' "$WGS_DATA/logs/wg-shield.log") $(grep -c "redirect to the tunnel's DNS was changed by someone else" "$WGS_DATA/logs/wg-shield.log")"
    # the same network while Android is still checking it: not redirected (a
    # login page may be waiting there), marked RETURN before the interface rules
    echo "100 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" > "$RUN/networks"; echo "103 INTERNET&NOT_RESTRICTED&TRUSTED" >> "$RUN/networks"
    ip rule del pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1031
    ctl status >/dev/null
    ip rule add pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1031
    ctl status >/dev/null
    check "network Android is still checking: not redirected" "1 no yes" "$(st nets | grep -c '1031/checking\|rmnetx/checking') $(nat | grep -q -- '-o rmnetx' && echo yes || echo no) $([ "$(natn "-A wgs_dns -m mark --mark 0x67/0xffff -j RETURN")" -gt "$(natn "$DW")" ] 2>/dev/null && echo yes || echo no)"
    ip rule del pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1031
    sed -i '/^103 /d' "$RUN/networks"; sed -i '/^1031 /d' "$WGS_RT_TABLES"
    # a carrier service network that shares the Wi-Fi's interface: RETURN by its mark, first
    ip rule add pref 16000 fwmark 0xd0068/0xdffff iif lo lookup 1028
    ctl status >/dev/null
    check "network that stays outside: RETURN by its netId mark before any redirect" yes "$([ "$(natn "-A wgs_dns -m mark --mark 0x68/0xffff -j RETURN")" -lt "$(natn "$DW")" ] 2>/dev/null && echo yes || echo no)"
    check "network gone / outside one added: no rmnetx rule left" no "$(nat | grep -q rmnetx && echo yes || echo no)"
    ip rule del pref 16000 fwmark 0xd0068/0xdffff iif lo lookup 1028
    ctl status >/dev/null
    check "outside network gone: its RETURN gone" no "$(nat | grep -q -- '--mark 0x68/0xffff' && echo yes || echo no)"
    # changed by someone else: repaired
    w0=$(grep -c "redirect to the tunnel's DNS was changed by someone else - repaired" "$WGS_DATA/logs/wg-shield.log")
    "$WGS_IPT" -w -t nat -D wgs_dns -o wlan0 -p tcp --dport 53 -j DNAT --to-destination 10.2.0.1:53
    ctl status >/dev/null
    check "Wi-Fi rule removed by someone else: repaired" "yes $((w0 + 1))" "$(hasnat "$DLT") $(grep -c "redirect to the tunnel's DNS was changed by someone else - repaired" "$WGS_DATA/logs/wg-shield.log")"
    "$WGS_IPT" -w -t nat -D POSTROUTING -j wgs_dnss
    ctl status >/dev/null
    check "SNAT jump removed by someone else: repaired" "1 $((w0 + 2))" "$(nat | grep -cxF -- "$JS") $(grep -c "redirect to the tunnel's DNS was changed by someone else - repaired" "$WGS_DATA/logs/wg-shield.log")"
    "$WGS_IPT" -w -t nat -D wgs_dnss -o wgs0 -d 10.2.0.1 -p udp --dport 53 ! -s 10.2.0.2 -j SNAT --to-source 10.2.0.2
    "$WGS_IPT" -w -t nat -A wgs_dnss -o wgs0 -d 10.2.0.1 -p udp --dport 53 ! -s 10.2.0.2 -j SNAT --to-source 10.2.0.20
    ctl status >/dev/null
    check "SNAT to another address (10.2.0.20) is not taken for ours: repaired" "yes no" "$(hasnat "$SN") $(nat | grep -q -- '--to-source 10.2.0.20' && echo yes || echo no)"
    # the tunnel does not answer (kill switch on): the network's resolver must be reachable
    echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"
    ctl status >/dev/null
    # (the state is down, or handshaking while the self-healing restarts it)
    check "tunnel not up, kill switch on: Wi-Fi DNS left alone, no SNAT, wgs0 rules kept" "no no no 2 yes wgs0" "$([ "$(st state)" = up ] && echo yes || echo no) $(hasnat "$DL") $(hasnat "$JS") $(nat | grep -c -- '^-A wgs_dns ') $(hasnat "$DW") $(route_of)"
    check "tunnel down: status" "1 tunnel -" "$(st landns) $(st dns) $(st dns_lan)-"
    check "tunnel down: no SNAT chain left" no "$(nat | grep -qx -- '-N wgs_dnss' && echo yes || echo no)"
    check "tunnel down: logged" 1 "$(grep -c 'DNS: LAN DNS left to the network again' "$WGS_DATA/logs/wg-shield.log")"
    check "the server did not change: 'apps use the tunnel's DNS' logged once only" 1 "$(grep -c "DNS: apps use the tunnel's DNS 10.2.0.1" "$WGS_DATA/logs/wg-shield.log")"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "up again: Wi-Fi DNS redirected again" "up yes yes" "$(st state) $(hasnat "$DL") $(hasnat "$SN")"
    # connecting (no handshake yet) on a new tunnel: not redirected
    conf "$WGS_DL/wg-LD-2.conf" 203.0.113.65:51820
    ctl import wg-LD-2.conf >/dev/null
    rm -f "$STATE/fake_hs"
    ctl up wg-LD-2 >/dev/null
    check "handshaking: Wi-Fi DNS left alone" "handshaking no no yes" "$(st state) $(hasnat "$DL") $(hasnat "$JS") $(hasnat "$DW")"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "up: redirected" yes "$(hasnat "$DL")"
    # DNSCrypt Proxy takes DNS: nothing of ours
    DC="-A OUTPUT -p udp -m udp --dport 53 -j DNAT --to-destination 127.0.0.1:5354"
    echo "$DC" >> "$WGS_IPT_DIR/nat"
    ctl status >/dev/null
    check "DNSCrypt Proxy on: no redirect, no SNAT, no chains" "dnscrypt no no 0" "$(st dns) $(hasnat "$J") $(hasnat "$JS") $(nat | grep -c -- 'wgs_dns')"
    grep -vxF -- "$DC" "$WGS_IPT_DIR/nat" > "$WGS_IPT_DIR/nat.n"; mv "$WGS_IPT_DIR/nat.n" "$WGS_IPT_DIR/nat"
    ctl status >/dev/null
    check "DNSCrypt Proxy paused: both back" "yes yes" "$(hasnat "$DL") $(hasnat "$SN")"
    ctl set landns 0 >/dev/null
    check "set landns 0: as before the setting" "0 2 no no no" "$(st landns) $(nat | grep -c -- '^-A wgs_dns ') $(hasnat "$DL") $(hasnat "$JS") $(nat | grep -qx -- '-N wgs_dnss' && echo yes || echo no)"
    ctl set landns 1 >/dev/null
    ctl pause 5 >/dev/null
    check "paused: everything removed" "paused 0" "$(st state) $(nat | grep -c -- 'wgs_dns')"
    ctl resume >/dev/null
    check "resumed: redirected again" "up yes" "$(st state) $(hasnat "$DL")"
    # the copy a rebuild killed midway left (wgs_dns_n): the next rebuild removes it
    CP="-A wgs_dns_n -o wlan0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53"
    printf '%s\n' "-N wgs_dns_n" "$CP" "-A OUTPUT -j wgs_dns_n" >> "$WGS_IPT_DIR/nat"
    "$WGS_IPT" -w -t nat -D wgs_dns -o wlan0 -p tcp --dport 53 -j DNAT --to-destination 10.2.0.1:53
    ctl status >/dev/null
    check "rebuild: a copy left by a killed rebuild removed, the chain as wanted" "0 yes 1" "$(nat | grep -c -- 'wgs_dns_n') $(hasnat "$DLT") $(nat | grep -cxF -- "$J")"
    # ... also while the chain is as wanted (killed while the copy was filled)
    w0=$(grep -c "changed by someone else - repaired" "$WGS_DATA/logs/wg-shield.log")
    printf '%s\n' "-N wgs_dns_n" "$CP" "-A OUTPUT -j wgs_dns_n" >> "$WGS_IPT_DIR/nat"
    ctl status >/dev/null
    check "chain as wanted: a left copy removed, nothing logged as repaired" "0 1 $w0" "$(nat | grep -c -- 'wgs_dns_n') $(nat | grep -cxF -- "$J") $(grep -c "changed by someone else - repaired" "$WGS_DATA/logs/wg-shield.log")"
    printf '%s\n' "-N wgs_dns_n" "$CP" "-A OUTPUT -j wgs_dns_n" >> "$WGS_IPT_DIR/nat"
    ctl down >/dev/null
    check "down: both chains and both jumps removed" 0 "$(nat | grep -c -- 'wgs_dns')"
    check "down: status" "1 -" "$(st landns) $(st dns_lan)-"
    # a tunnel without a DNS line: nothing to redirect to
    sed -i '/^DNS = /d' "$WGS_DL/wg-LD-1.conf"
    ctl import wg-LD-1.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-LD-1 >/dev/null
    check "no DNS line: nothing set up" "up network 0" "$(st state) $(st dns) $(nat | grep -c -- 'wgs_dns')"
    ctl down >/dev/null
    check "lock released" no "$([ -d "$STATE/lock" ] && echo yes || echo no)"
    export WGS_IP="$REALIP"
fi

if want landns6; then
    echo "landns6: LAN DNS through the tunnel on a Wi-Fi with IPv6: the router's IPv6 resolver gets no lookups (real ip6tables)"
    IP6R=$(command -v ip6tables 2>/dev/null)
    if [ -z "$IP6R" ] || ! command -v python3 >/dev/null || ! "$IP6R" -w -t filter -L -n >/dev/null 2>&1 || ! "$IP6R" -w -t mangle -L -n >/dev/null 2>&1; then
        echo "  skip (no usable ip6tables filter/mangle or python3 in the namespace)"
    else
        # "-m mark" as nft's own meta mark (see dns_route: without xt_mark
        # the host's iptables-nft would match everything)
        # When the host cannot provide a REJECT target (no reject module
        # loadable, e.g. the running kernel's modules removed by an update
        # since boot), the REJECT rules go in as nft drop rules tagged with a
        # comment; when its iptables-nft cannot show a meta mark mask (same
        # cause: the mark extension unknown to the kernel, shown as /0x0), the
        # mark rules carry their mask in a comment. The listings (ip6s for the
        # module, ip6r -S for the cases) show them as the rules they stand
        # for. Either way the packet does not leave, which the cases measure.
        _rj=REJECT; _mk=plain
        if "$IP6R" -w -t filter -N wgs_probe 2>/dev/null; then
            "$IP6R" -w -t filter -A wgs_probe -p udp --dport 53 -j REJECT 2>/dev/null || _rj=drop
            nft add rule ip6 filter wgs_probe meta mark and 0xffff == 0x69 return 2>/dev/null
            [ "$("$IP6R" -w -t filter -S wgs_probe 2>/dev/null | grep -c -- '--mark 0x69/0xffff -j RETURN')" = 1 ] || _mk=tag
            "$IP6R" -w -t filter -F wgs_probe 2>/dev/null; "$IP6R" -w -t filter -X wgs_probe 2>/dev/null
        fi
        _emu=0; [ "$_rj" = REJECT ] && [ "$_mk" = plain ] || _emu=1
        [ "$_emu" = 0 ] || echo "  note: emulated on this host: REJECT target $_rj, meta mark listing $_mk"
        cat > "$FAKES/ip6fix.sed" <<'EOF'
s/ -m mark --mark \(0x[0-9a-f]*\)\/0x0 -m comment --comment "*wgs-harness-mark=\1\/\(0x[0-9a-f]*\)"* -j RETURN$/ -m mark --mark \1\/\2 -j RETURN/
s/ -m comment --comment "*wgs-harness-REJECT"* -j DROP$/ -j REJECT/
EOF
        cat > "$FAKES/ip6r" <<EOF
#!/bin/sh
case "\$*" in
    *" -t filter -A "*" -m mark --mark "*" -j RETURN") set -- \$*
        [ "$_mk" = tag ] && exec nft add rule ip6 filter "\$5" meta mark and "\${9#*/}" == "\${9%/*}" return comment "\"wgs-harness-mark=\$9\""
        exec nft add rule ip6 filter "\$5" meta mark and "\${9#*/}" == "\${9%/*}" return ;;
    *" -t filter -A "*" -o "*" -p "*" --dport "*" -j REJECT") [ "$_rj" = drop ] && { set -- \$*; exec nft add rule ip6 filter "\$5" oifname "\$7" "\$9" dport "\${11}" counter drop comment '"wgs-harness-REJECT"'; } ;;
    *" -S"*) [ "$_emu" = 1 ] && { "$IP6R" "\$@" 2>/dev/null | sed -f "$FAKES/ip6fix.sed"; exit 0; } ;;
esac
exec "$IP6R" "\$@"
EOF
        if [ "$_emu" = 1 ]; then
            printf '#!/bin/sh\n"%s" "$@" 2>/dev/null | sed -f "%s"\n' "$(command -v ip6tables-save)" "$FAKES/ip6fix.sed" > "$FAKES/ip6s"
        else
            printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v ip6tables-save)" > "$FAKES/ip6s"
        fi
        chmod 755 "$FAKES/ip6r" "$FAKES/ip6s"
        r6ctl() { WGS_IPTS6="$FAKES/ip6s" WGS_IPT6="$FAKES/ip6r" ctl "$@"; }
        export WGS_IP="$FAKES/ipn"
        reset_state; rm -rf "$WGS_IPT_DIR"
        echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
        # a dual-stack Wi-Fi: the router fd11::1 (and fe80::1) answers DNS too
        ip -6 addr add fd11::50/64 dev wlan0 nodad 2>/dev/null
        ip -6 route add fd11::/64 dev wlan0 table 1028 2>/dev/null
        ip -6 route add fe80::/64 dev wlan0 table 1028 2>/dev/null
        ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
        ip -6 rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
        ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
        ip -6 rule add pref 32000 unreachable
        # where one IPv6 query (socket mark as DnsResolver sets it) leaves:
        # wlan0, wgs0 or none (refused / unreachable)
        q6() {  # q6 SERVER [MARK]
            "$IP6R" -w -t mangle -F POSTROUTING
            "$IP6R" -w -t mangle -A POSTROUTING -o wlan0 -p udp --dport 53 -j ACCEPT
            "$IP6R" -w -t mangle -A POSTROUTING -o wgs0 -p udp --dport 53 -j ACCEPT
            python3 -I -c 'import socket, sys
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_MARK", 36), int(sys.argv[2], 16))
a = sys.argv[1]
try:
    if a.startswith("fe80"):
        s.connect((a, 53, 0, socket.if_nametoindex("wlan0")))
    else:
        s.connect((a, 53))
    s.send(b"q")
except OSError:
    pass' "$1" "${2:-0x10064}"
            "$IP6R" -w -t mangle -L POSTROUTING -v -n -x | awk '$1 ~ /^[0-9]+$/ && $1 > 0 { print $7; f = 1; exit } END { if (!f) print "none" }'
            "$IP6R" -w -t mangle -F POSTROUTING
        }
        q3() { echo "$(q6 fd11::1) $(q6 fe80::1) $(q6 2001:db8::53)"; }
        blk() { "$IP6R" -w -t filter -S 2>/dev/null | grep -c -- 'wgs_dnsb'; }
        conf "$WGS_DL/wg-LE-1.conf" 203.0.113.67:51820      # IPv4 only
        ctl import wg-LE-1.conf >/dev/null
        date +%s > "$STATE/fake_hs"
        r6ctl up wg-LE-1 >/dev/null
        check "IPv4-only tunnel, setting off: the router's IPv6 resolver stays local, off-LAN IPv6 DNS blocked" "up blocked wlan0 wlan0 none" "$(st state) $(st ipv6) $(q3)"
        r6ctl set landns 1 >/dev/null
        check "LAN DNS through the tunnel on: IPv4 LAN DNS redirected" "tunnel wlan0" "$(st dns) $(st dns_lan)"
        check "LAN DNS on: no IPv6 lookup reaches the router (ULA, link-local), off-LAN blocked" "none none none" "$(q3)"
        # a carrier service network on the Wi-Fi's interface stays outside: its mark RETURNs
        ip rule add pref 16000 fwmark 0xd0069/0xdffff iif lo lookup 1028; ip -6 rule add pref 16000 fwmark 0xd0069/0xdffff iif lo lookup 1028
        r6ctl status >/dev/null
        check "LAN DNS on: a network that stays outside keeps its IPv6 resolver" "1 wlan0" "$("$FAKES/ip6r" -w -t filter -S | grep -c -- '--mark 0x69/0xffff -j RETURN') $(q6 fd11::1 0xd0069)"
        ip rule del pref 16000 fwmark 0xd0069/0xdffff iif lo lookup 1028; ip -6 rule del pref 16000 fwmark 0xd0069/0xdffff iif lo lookup 1028
        r6ctl status >/dev/null
        r6ctl set killswitch 0 >/dev/null
        check "LAN DNS on, kill switch off, tunnel up: the same" "up none none none" "$(st state) $(q3)"
        n0=$("$IP6R" -w -t filter -S | md5sum)
        r6ctl status >/dev/null; r6ctl status >/dev/null
        if [ "${WGS_UIDS:-}" = 1 ]; then
            check "stable: nothing rebuilt by the next ticks, no warning" "$n0 0" "$("$IP6R" -w -t filter -S | md5sum) $(grep -c WARN "$WGS_DATA/logs/wg-shield.log")"
        else
            check "stable: nothing rebuilt by the next ticks, no warning but the one about the uidrange rules refused here (no --map-auto)" "$n0 0 0 " "$("$IP6R" -w -t filter -S | md5sum) $(grep WARN "$WGS_DATA/logs/wg-shield.log" | grep -vc ' rules check: ') $(rules_warns) $(rules_lack)"
        fi
        # the tunnel stops answering: the network's resolvers again (as for IPv4)
        echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"
        r6ctl status >/dev/null
        check "tunnel not up, kill switch off: direct" "no wlan0 wlan0 wlan0 0" "$([ "$(st state)" = up ] && echo yes || echo no) $(q3) $(blk)"
        r6ctl set killswitch 1 >/dev/null
        check "tunnel not up, kill switch on: the router stays reachable, off-LAN blocked" "wlan0 wlan0 none 0" "$(q3) $(blk)"
        date +%s > "$STATE/fake_hs"; r6ctl status >/dev/null
        check "up again: no IPv6 lookup reaches the router" "up none none" "$(st state) $(q6 fd11::1) $(q6 fe80::1)"
        # a rebuild (a new network Android is still checking changes the
        # layout): a query sent while the old chain goes is still refused
        cat > "$RUN/midq6" <<EOF
#!/bin/sh
"$IP6R" -w -t mangle -F POSTROUTING
"$IP6R" -w -t mangle -A POSTROUTING -o wlan0 -p udp --dport 53 -j ACCEPT
python3 -I -c 'import socket
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_MARK", 36), 0x10064)
try:
    s.connect(("fd11::1", 53)); s.send(b"q")
except OSError:
    pass'
"$IP6R" -w -t mangle -L POSTROUTING -v -n -x | awk '\$1 ~ /^[0-9]+\$/ && \$1 > 0 { print \$7; f = 1; exit } END { if (!f) print "none" }' >> "$RUN/midq6.out"
"$IP6R" -w -t mangle -F POSTROUTING
EOF
        cat > "$FAKES/ip6q" <<EOF
#!/bin/sh
case "\$*" in *" -D OUTPUT -j wgs_dnsb"*|*" -F wgs_dnsb"*|*" -X wgs_dnsb"*) [ -f "$RUN/midq6.on" ] && sh "$RUN/midq6" ;; esac
"$FAKES/ip6r" "\$@"; rc=\$?
case "\$*" in *" -D OUTPUT -j wgs_dnsb"*|*" -F wgs_dnsb"*|*" -X wgs_dnsb"*) [ -f "$RUN/midq6.on" ] && sh "$RUN/midq6" ;; esac
exit \$rc
EOF
        chmod 755 "$FAKES/ip6q"; rm -f "$RUN/midq6.out"; : > "$RUN/midq6.on"
        ip rule add pref 16000 fwmark 0x10068/0x1ffff iif lo lookup 1031
        WGS_IPTS6="$FAKES/ip6s" WGS_IPT6="$FAKES/ip6q" ctl status >/dev/null
        rm -f "$RUN/midq6.on"
        check "rebuild: queries while the old chain went: none reached the router" "yes 0" "$([ -s "$RUN/midq6.out" ] && echo yes || echo no) $(grep -vc '^none$' "$RUN/midq6.out" 2>/dev/null)"
        check "rebuild: the network Android checks keeps its resolver, one jump" "1 1 none" "$("$FAKES/ip6r" -w -t filter -S | grep -c -- '--mark 0x68/0xffff -j RETURN') $("$IP6R" -w -t filter -S OUTPUT | grep -c -- '-j wgs_dnsb') $(q6 fd11::1)"
        ip rule del pref 16000 fwmark 0x10068/0x1ffff iif lo lookup 1031
        r6ctl status >/dev/null
        # removed by someone else: back at the next tick
        "$IP6R" -w -t filter -F OUTPUT
        r6ctl status >/dev/null
        check "jump removed by someone else: back" "1 none" "$("$IP6R" -w -t filter -S OUTPUT | grep -c -- '-j wgs_dnsb') $(q6 fd11::1)"
        # a rebuild killed after the old chain went, before dns6b.want was
        # written again: the file names the chain that is gone - the next
        # tick must not take the live one away before its new one is in
        _live=$(sed -n 1p "$STATE/dns6b.want")
        if [ "$_live" = wgs_dnsb ]; then _gone=wgs_dnsb_n; else _gone=wgs_dnsb; fi
        sed -i "1s/.*/$_gone/" "$STATE/dns6b.want"
        rm -f "$RUN/midq6.out"; : > "$RUN/midq6.on"
        WGS_IPTS6="$FAKES/ip6s" WGS_IPT6="$FAKES/ip6q" ctl status >/dev/null
        rm -f "$RUN/midq6.on"
        check "killed rebuild: the next one lets no query reach the router, one jump" "yes 0 1 none" "$([ -s "$RUN/midq6.out" ] && echo yes || echo no) $(grep -vc '^none$' "$RUN/midq6.out" 2>/dev/null) $("$IP6R" -w -t filter -S OUTPUT | grep -c -- '-j wgs_dnsb') $(q6 fd11::1)"
        r6ctl set landns 0 >/dev/null
        check "set landns 0: the router's IPv6 resolver again, nothing of ours" "wlan0 0" "$(q6 fd11::1) $(blk)"
        r6ctl set landns 1 >/dev/null
        check "set landns 1: refused again" "none" "$(q6 fd11::1)"
        # a tunnel that carries IPv6: its IPv6 DNS for DNS routed into it, the router's refused
        conf "$WGS_DL/wg-LE-6.conf" 203.0.113.68:51820
        sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#; s#^DNS = .*#DNS = 10.2.0.1, fd00::53#' "$WGS_DL/wg-LE-6.conf"
        ctl import wg-LE-6.conf >/dev/null
        r6ctl up wg-LE-6 >/dev/null
        check "tunnel with IPv6, LAN DNS on: router refused, off-LAN into the tunnel" "up tunnel none none wgs0" "$(st state) $(st ipv6) $(q3)"
        r6ctl down >/dev/null
        check "down: nothing of ours in ip6tables, the router's resolver again" "0 wlan0" "$(blk) $(q6 fd11::1)"
        # no ip6tables filter: one warning, IPv4 kept
        WGS_IPT6="$RUN/no-ip6tables" WGS_IPTS6="$RUN/no-ip6tables-save" ctl up wg-LE-1 >/dev/null
        WGS_IPT6="$RUN/no-ip6tables" WGS_IPTS6="$RUN/no-ip6tables-save" ctl status >/dev/null
        check "no ip6tables: one warning, IPv4 LAN DNS still redirected" "1 wlan0" "$(grep -c 'could not refuse IPv6 DNS' "$WGS_DATA/logs/wg-shield.log") $(st dns_lan)"
        ctl down >/dev/null
        r6ctl set landns 0 >/dev/null
        ip -6 rule del pref 32000 unreachable; ip -6 rule del pref 31000; ip -6 rule del pref 16000
        ip -6 route flush table 1028 2>/dev/null
        ip -6 addr del fd11::50/64 dev wlan0 2>/dev/null
        echo 1 > "$WGS_PROC6/all/disable_ipv6"
        export WGS_IP="$REALIP"
    fi
fi

if want dns_failover; then
    echo "dns_failover: several IPv4 servers in the DNS line - the next one takes over when the active one stops answering"
    nat() { cat "$WGS_IPT_DIR/nat" 2>/dev/null; }
    hasnat() { nat | grep -qxF -- "$1" && echo yes || echo no; }
    natn() { nat | grep -nxF -- "$1" | head -n 1 | cut -d: -f1; }
    dnat_to() { nat | sed -n 's/^-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination //p'; }
    export WGS_IP="$FAKES/ipn"
    reset_state; rm -rf "$WGS_IPT_DIR"
    DQ="$RUN/dnsq.log"; DM="$RUN/dnsmode"; rm -f "$DQ" "$DM"
    # busybox as the check uses it: "--list", "timeout N CMD...", "nslookup
    # NAME SERVER". What a server says is in $DM ("<server> answer|nxdomain|
    # timeout", default answer); the output is what busybox 1.35 prints
    cat > "$FAKES/bbdns" <<EOF
#!/bin/sh
case "\$1" in
    --list) printf 'nslookup\ntimeout\n' ;;
    timeout) shift 2; exec "\$@" ;;
    nslookup)
        echo "\$3 \$2" >> "$DQ"
        case "\$(sed -n "s/^\$3 //p" "$DM" 2>/dev/null | tail -n 1)" in
            timeout) exit 143 ;;
            nxdomain) printf 'Server:\t\t%s\nAddress:\t%s:53\n\n** server can'"'"'t find %s: NXDOMAIN\n\n' "\$3" "\$3" "\$2"; exit 1 ;;
            *) printf 'Server:\t\t%s\nAddress:\t%s:53\n\nNon-authoritative answer:\nName:\t%s\nAddress: 203.0.113.99\n\n' "\$3" "\$3" "\$2" ;;
        esac ;;
    *) exit 127 ;;
esac
EOF
    printf '#!/bin/sh\nexit 0\n' > "$FAKES/ping-ok"
    printf '#!/bin/sh\ncase "$1" in --list) echo timeout ;; *) exit 127 ;; esac\n' > "$FAKES/bbnons"
    chmod 755 "$FAKES/bbdns" "$FAKES/ping-ok" "$FAKES/bbnons"
    mkdir -p "$WGS_SYSNET/wgs0"
    # one liveness check as the watchdog runs it between ticks (the tunnel answers the ping)
    lc() { rm -f "$STATE/live_probe_at"; WGS_PING="$FAKES/ping-ok" WGS_BB="${LCBB:-$FAKES/bbdns}" WGS_DNS_FO_EVERY="${LCEVERY:-0}" $TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"; settings_load; live_check; echo "rc=$?"'; }
    asked() { cut -d' ' -f1 "$DQ" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
    conf "$WGS_DL/wg-FO-1.conf" 203.0.113.67:51820
    sed -i 's#^DNS = .*#DNS = 10.2.0.1, fd00::53, 10.2.0.9, example.lan, 10.2.0.1, 10.2.0.7#' "$WGS_DL/wg-FO-1.conf"
    ctl import wg-FO-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-FO-1 >/dev/null
    check "every IPv4 server kept in order (no doubles), after the existing lines of tunnel.info" "10.2.0.1|fd00::53|10.2.0.1 10.2.0.9 10.2.0.7|203.0.113.67" "$(sed -n 10p "$STATE/tunnel.info")|$(sed -n 11p "$STATE/tunnel.info")|$(sed -n 12p "$STATE/tunnel.info")|$(sed -n 3p "$STATE/tunnel.info")"
    check "the first server is the active one" "tunnel 10.2.0.1 10.2.0.1:53" "$(st dns) $(st dns_server) $(dnat_to)"
    check "a query to a listed server is not redirected (RETURN first)" "yes yes yes 5" \
        "$([ "$(natn "-A wgs_dns -d 10.2.0.1 -j RETURN")" -lt "$(natn "-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53")" ] 2>/dev/null && echo yes || echo no) $(hasnat "-A wgs_dns -d 10.2.0.9 -j RETURN") $(hasnat "-A wgs_dns -d 10.2.0.7 -j RETURN") $(nat | grep -c -- '^-A wgs_dns ')"
    check "the active server answers: asked once, nothing changes" "rc=0 10.2.0.1 example.com 10.2.0.1" "$(lc) $(cat "$DQ") $(st dns_server)"
    : > "$DQ"; echo "10.2.0.1 nxdomain" > "$DM"
    lc >/dev/null; lc >/dev/null; ctl status >/dev/null
    check "'no such name' is an answer too" "10.2.0.1 10.2.0.1|10.2.0.1" "$(asked)|$(st dns_server)"
    : > "$DQ"; echo "10.2.0.1 timeout" > "$DM"
    check "no reply once: no switch yet" "rc=0 no" "$(lc) $([ -f "$STATE/dns_srv" ] && echo yes || echo no)"
    echo "10.2.0.1 answer" > "$DM"; lc >/dev/null; echo "10.2.0.1 timeout" > "$DM"
    check "an answer in between: the count starts again" "rc=0 no" "$(lc) $([ -f "$STATE/dns_srv" ] && echo yes || echo no)"
    check "no reply twice in a row: the next server, tick now" "rc=1 10.2.0.9" "$(lc) $(sed -n 1p "$STATE/dns_srv")"
    check "warning in the log" 1 "$(grep -c 'WARN.*DNS: 10.2.0.1 does not answer through the tunnel.* - switching to 10.2.0.9' "$WGS_DATA/logs/wg-shield.log")"
    ctl status >/dev/null
    check "the tick redirects to the next server; status shows it" "10.2.0.9:53 tunnel 10.2.0.9 2" "$(dnat_to) $(st dns) $(st dns_server) $(nat | grep -c -- '--to-destination 10.2.0.9:53$')"
    check "listed servers still RETURN, nothing left of the old target" "yes yes 0 5" "$(hasnat "-A wgs_dns -d 10.2.0.1 -j RETURN") $(hasnat "-A wgs_dns -d 10.2.0.9 -j RETURN") $(nat | grep -c -- '--to-destination 10.2.0.1:53$') $(nat | grep -c -- '^-A wgs_dns ')"
    check "logged as a new DNS, not as a repair" "1 0" "$(grep -c "apps use the tunnel's DNS 10.2.0.9" "$WGS_DATA/logs/wg-shield.log") $(grep -c "redirect to the tunnel's DNS was changed by someone else" "$WGS_DATA/logs/wg-shield.log")"
    : > "$DQ"; rm -f "$DM"
    lc >/dev/null; lc >/dev/null; ctl status >/dev/null
    check "it stays on the server that answers; that one is asked" "10.2.0.9 10.2.0.9|10.2.0.9" "$(asked)|$(st dns_server)"
    printf '10.2.0.9 timeout\n10.2.0.7 timeout\n' > "$DM"
    lc >/dev/null; lc >/dev/null; ctl status >/dev/null
    check "the second one fails too: the third" 10.2.0.7 "$(st dns_server)"
    lc >/dev/null; lc >/dev/null; ctl status >/dev/null
    check "the last one fails: around to the first" "10.2.0.1 10.2.0.1:53" "$(st dns_server) $(dnat_to)"
    rm -f "$DM"
    # at most one question a minute
    : > "$DQ"; rm -f "$STATE/dns_fo_at"
    LCEVERY=60 lc >/dev/null; LCEVERY=60 lc >/dev/null; LCEVERY=60 lc >/dev/null
    check "at most one question in 60 s" 1 "$(grep -c . "$DQ")"
    # a result that belongs to another tunnel load is not used
    printf '10.2.0.9\nsome-other-tunnel 123\n' > "$STATE/dns_srv"
    ctl status >/dev/null
    check "a switch noted for another tunnel load is ignored" 10.2.0.1 "$(st dns_server)"
    # reset to the first server when the tunnel is loaded again / another one / off
    echo "10.2.0.1 timeout" > "$DM"; lc >/dev/null; lc >/dev/null; ctl status >/dev/null
    check "(on the second server again)" 10.2.0.9 "$(st dns_server)"
    ctl restart >/dev/null 2>&1; wd=$(cat "$STATE/watchdog.pid" 2>/dev/null); [ -n "$wd" ] && kill "$wd" 2>/dev/null; sleep 0.3
    p=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "tunnel loaded again: the first server" "up 10.2.0.1 no" "$(st state) $(st dns_server) $([ -f "$STATE/dns_srv" ] && echo yes || echo no)"
    lc >/dev/null; lc >/dev/null; ctl status >/dev/null
    check "(on the second server again)" 10.2.0.9 "$(st dns_server)"
    ctl down >/dev/null
    check "tunnel off: nothing kept" "no no" "$([ -f "$STATE/dns_srv" ] && echo yes || echo no) $([ -f "$STATE/dns_fo_fail" ] && echo yes || echo no)"
    date +%s > "$STATE/fake_hs"; ctl up wg-FO-1 >/dev/null
    check "on again: the first server" 10.2.0.1 "$(st dns_server)"
    # LAN DNS through the tunnel follows the active server
    ctl set landns 1 >/dev/null
    check "landns: SNAT for the active server, every listed server RETURN" "yes yes yes" "$(hasnat "-A wgs_dnss -o wgs0 -d 10.2.0.1 -p udp --dport 53 ! -s 10.2.0.2 -j SNAT --to-source 10.2.0.2") $(hasnat "-A wgs_dns -d 10.2.0.9 -j RETURN") $(hasnat "-A wgs_dns -o wlan0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53")"
    lc >/dev/null; lc >/dev/null; ctl status >/dev/null
    check "landns: after the switch both follow" "10.2.0.9 yes yes 0" "$(st dns_server) $(hasnat "-A wgs_dnss -o wgs0 -d 10.2.0.9 -p udp --dport 53 ! -s 10.2.0.2 -j SNAT --to-source 10.2.0.2") $(hasnat "-A wgs_dns -o wlan0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.9:53") $(nat | grep -c -- '-d 10.2.0.1 -p')"
    ctl set landns 0 >/dev/null
    rm -f "$DM"
    # not asked at all: DNSCrypt Proxy takes DNS, no busybox / no nslookup, one server only
    ctl down >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-FO-1 >/dev/null
    DC="-A OUTPUT -p udp -m udp --dport 53 -j DNAT --to-destination 127.0.0.1:5354"
    echo "$DC" >> "$WGS_IPT_DIR/nat"; ctl status >/dev/null
    : > "$DQ"; echo "10.2.0.1 timeout" > "$DM"
    lc >/dev/null; lc >/dev/null
    check "DNSCrypt Proxy takes DNS: nothing asked" "dnscrypt 0" "$(st dns) $(grep -c . "$DQ")"
    grep -vxF -- "$DC" "$WGS_IPT_DIR/nat" > "$WGS_IPT_DIR/nat.n"; mv "$WGS_IPT_DIR/nat.n" "$WGS_IPT_DIR/nat"; ctl status >/dev/null
    LCBB="$RUN/no-busybox" lc >/dev/null; LCBB="$RUN/no-busybox" lc >/dev/null
    LCBB="$FAKES/bbnons" lc >/dev/null; LCBB="$FAKES/bbnons" lc >/dev/null
    check "no busybox, or one without nslookup: nothing asked, no switch" "0 no" "$(grep -c . "$DQ") $([ -f "$STATE/dns_srv" ] && echo yes || echo no)"
    ctl down >/dev/null
    conf "$WGS_DL/wg-FO-2.conf" 203.0.113.68:51820
    ctl import wg-FO-2.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-FO-2 >/dev/null
    echo "10.2.0.1 timeout" > "$DM"; : > "$DQ"
    lc >/dev/null; lc >/dev/null
    check "one server only: nothing asked, the chain as always" "0 2 10.2.0.1" "$(grep -c . "$DQ") $(nat | grep -c -- '^-A wgs_dns ') $(sed -n 12p "$STATE/tunnel.info")"
    ctl down >/dev/null
    rm -rf "$WGS_SYSNET/wgs0" "$DM" "$DQ"
    export WGS_IP="$REALIP"
fi

if want dns6; then
    echo "dns6: IPv6 app DNS goes to the tunnel's IPv6 DNS while the tunnel carries IPv6"
    export WGS_IP="$FAKES/ipn"
    nat() { cat "$WGS_IPT_DIR/nat" 2>/dev/null; }
    hasnat() { nat | grep -qxF -- "$1" && echo yes || echo no; }
    nat6() { cat "$WGS_IPT_DIR/v6/nat" 2>/dev/null; }
    hasnat6() { nat6 | grep -qxF -- "$1" && echo yes || echo no; }
    J6="-A OUTPUT -j wgs_dns"; JS6="-A POSTROUTING -j wgs_dnss"
    DN6="-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination [fd00::53]:53"
    SN6="-A wgs_dnss -o wgs0 -d fd00::53 -p udp --dport 53 ! -s fd00::2 -j SNAT --to-source fd00::2"
    reset_state; rm -rf "$WGS_IPT_DIR"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    # a Wi-Fi with IPv6, netd's IPv6 rules as for IPv4: what the module's
    # rules do not stop goes out on it
    ip -6 addr add fd11::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip -6 rule add pref 32000 unreachable
    conf "$WGS_DL/wg-CH-6.conf" 203.0.113.66:51820
    sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#; s#^DNS = .*#DNS = 10.2.0.1, fd00::53#' "$WGS_DL/wg-CH-6.conf"
    ctl import wg-CH-6.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-CH-6 >/dev/null
    check "IPv6 through the tunnel" tunnel "$(st ipv6)"
    check "IPv6: OUTPUT jumps to wgs_dns" yes "$(hasnat6 "$J6")"
    check "IPv6: udp 53 into the tunnel to the IPv6 DNS" yes "$(hasnat6 "$DN6")"
    check "IPv6: tcp 53 into the tunnel to the IPv6 DNS" yes "$(hasnat6 "-A wgs_dns -o wgs0 -p tcp --dport 53 -j DNAT --to-destination [fd00::53]:53")"
    check "IPv6: only the two DNAT rules" 2 "$(nat6 | grep -c -- '^-A wgs_dns ')"
    check "IPv6: status lists both servers" "tunnel 10.2.0.1 fd00::53" "$(st dns) $(st dns_server)"
    check "IPv4 redirect as before" yes "$(hasnat "-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53")"
    check "logged" 1 "$(grep -c "apps use the tunnel's DNS fd00::53 for IPv6" "$WGS_DATA/logs/wg-shield.log")"
    "$WGS_IPT6" -w -t nat -D OUTPUT -j wgs_dns
    ctl status >/dev/null
    check "IPv6: jump removed by someone else: repaired" yes "$(hasnat6 "$J6")"
    check "IPv6: the rebuild's copy gone again, one jump" "0 1" "$(nat6 | grep -c -- 'wgs_dns_n') $(nat6 | grep -cxF -- "$J6")"
    # IPv6 goes off for the phone: the tunnel carries IPv4 only
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    ctl status >/dev/null
    check "IPv6 off: IPv6 redirect removed" "no no no" "$(hasnat6 "$J6") $(hasnat6 "$JS6") $(nat6 | grep -qx -- '-N wgs_dns' && echo yes || echo no)"
    check "IPv6 off: IPv4 redirect kept" yes "$(hasnat "-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53")"
    check "IPv6 off: IPv6 DNS into the tunnel unreachable" unreachable "$(ip -6 route get 2001:db8::53 mark 0x10064 2>&1 | grep -q unreachable && echo unreachable || echo reachable)"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"
    ctl status >/dev/null
    check "IPv6 on again: redirect back" yes "$(hasnat6 "$DN6")"
    ctl down >/dev/null
    check "down: IPv6 redirect and SNAT removed" "no no" "$(hasnat6 "$J6") $(hasnat6 "$JS6")"
    WGS_IPT6="$RUN/no-ip6tables" WGS_IPTS6="$RUN/no-ip6tables-save" ctl up wg-CH-6 >/dev/null
    WGS_IPT6="$RUN/no-ip6tables" WGS_IPTS6="$RUN/no-ip6tables-save" ctl status >/dev/null
    check "no ip6tables nat: one warning, no state" "1 no" "$(grep -c "could not send DNS for IPv6 to fd00::53" "$WGS_DATA/logs/wg-shield.log") $([ -f "$STATE/dns6.want" ] && echo yes || echo no)"
    check "no ip6tables nat: IPv4 redirect kept" yes "$(hasnat "-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination 10.2.0.1:53")"
    ctl down >/dev/null
    # real ip6tables: a carrier IPv6 resolver routed into the tunnel
    IP6R=$(command -v ip6tables 2>/dev/null)
    if [ -n "$IP6R" ] && command -v python3 >/dev/null && "$IP6R" -w -t nat -L -n >/dev/null 2>&1 && "$IP6R" -w -t mangle -L -n >/dev/null 2>&1; then
        # the server in a long form with capitals: ip6tables prints it as fd00::53
        sed -i 's#^DNS = .*#DNS = 10.2.0.1, FD00:0:0:0::53#' "$WGS_DL/wg-CH-6.conf"
        ctl import wg-CH-6.conf >/dev/null
        REP0=$(grep -c 'DNS for IPv6: the redirect .* repaired' "$WGS_DATA/logs/wg-shield.log")
        WGS_IPTS6=$(command -v ip6tables-save) WGS_IPT6=$IP6R ctl up wg-CH-6 >/dev/null
        WGS_IPTS6=$(command -v ip6tables-save) WGS_IPT6=$IP6R ctl status >/dev/null
        check "real ip6tables: IPv6 DNS in a long form: set up once, no warning" "1 0 $REP0" "$(grep -c "apps use the tunnel's DNS FD00:0:0:0::53 for IPv6" "$WGS_DATA/logs/wg-shield.log") $(grep -c 'could not send DNS for IPv6 to FD00' "$WGS_DATA/logs/wg-shield.log") $(grep -c 'DNS for IPv6: the redirect .* repaired' "$WGS_DATA/logs/wg-shield.log")"
        "$IP6R" -w -t mangle -F POSTROUTING
        "$IP6R" -w -t mangle -A POSTROUTING -o wgs0 -s fd00::2 -d fd00::53 -p udp --dport 53 -j ACCEPT
        python3 -I -c 'import socket
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_MARK", 36), 0x10064)
try:
    s.connect(("2001:db8::53", 53)); s.send(b"q")
except OSError:
    pass'
        check "real ip6tables: carrier IPv6 resolver -> tunnel IPv6 DNS" 1 "$("$IP6R" -w -t mangle -L POSTROUTING -v -n -x | awk '$1 ~ /^[0-9]+$/ { print $1; exit }')"
        "$IP6R" -w -t mangle -F POSTROUTING
        WGS_IPTS6=$(command -v ip6tables-save) WGS_IPT6=$IP6R ctl down >/dev/null
        check "real ip6tables: down, nat table clean" 0 "$("$IP6R" -w -t nat -S 2>/dev/null | grep -c wgs_dns)"
    else
        echo "  skip real ip6tables (no usable ip6tables nat/mangle or python3)"
    fi
    ip -6 rule del pref 32000 unreachable; ip -6 rule del pref 31000; ip -6 rule del pref 16000
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 addr del fd11::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    export WGS_IP="$REALIP"
fi

if want dns_killed; then
    echo "dns_killed: a DNS chain rebuild killed midway leaves nothing behind once the tunnel goes off"
    export WGS_IP="$FAKES/ipn"
    nat() { cat "$WGS_IPT_DIR/nat" 2>/dev/null; }
    nat6() { cat "$WGS_IPT_DIR/v6/nat" 2>/dev/null; }
    # ip6tables / iptables that kill the ctl.sh calling them right after its
    # new OUTPUT jump (the moment before <name>.want is written), once
    for f in ip6tables iptables; do
        cat > "$FAKES/$f-k" <<EOF
#!/bin/sh
"$FAKES/$f" "\$@"; rc=\$?
case "\$*" in
    *"-t nat -A OUTPUT -j wgs_dns") [ -f "$RUN/kill.$f" ] && { rm -f "$RUN/kill.$f"; kill -9 \$PPID; } ;;
    *"-t filter -I OUTPUT -j wgs_dnsb") [ -f "$RUN/kill.dnsb" ] && { rm -f "$RUN/kill.dnsb"; kill -9 \$PPID; } ;;
esac
exit \$rc
EOF
        chmod 755 "$FAKES/$f-k"
    done
    reset_state; rm -rf "$WGS_IPT_DIR"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    conf "$WGS_DL/wg-KD-6.conf" 203.0.113.69:51820
    sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#; s#^DNS = .*#DNS = 10.2.0.1, fd00::53#' "$WGS_DL/wg-KD-6.conf"
    ctl import wg-KD-6.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    # the first set-up of the IPv6 chain killed
    : > "$RUN/kill.ip6tables"
    WGS_IPT6="$FAKES/ip6tables-k" ctl up wg-KD-6 >/dev/null 2>&1
    check "IPv6: killed after its jump (chain there)" "1 1" "$([ -f "$RUN/kill.ip6tables" ] && echo 0 || echo 1) $(nat6 | grep -cx -- '-A OUTPUT -j wgs_dns')"
    ctl down >/dev/null
    check "IPv6: off - nothing of ours left in ip6tables, no state" "0 no" "$(nat6 | grep -c -- 'wgs_dns') $([ -f "$STATE/dns6.want" ] && echo yes || echo no)"
    # a rebuild (here: the jump removed by someone else) killed, IPv4 and IPv6
    for f in iptables ip6tables; do
        ctl up wg-KD-6 >/dev/null
        if [ "$f" = ip6tables ]; then "$WGS_IPT6" -w -t nat -D OUTPUT -j wgs_dns; else "$WGS_IPT" -w -t nat -D OUTPUT -j wgs_dns; fi
        : > "$RUN/kill.$f"
        if [ "$f" = ip6tables ]; then WGS_IPT6="$FAKES/$f-k" ctl status >/dev/null 2>&1; else WGS_IPT="$FAKES/$f-k" ctl status >/dev/null 2>&1; fi
        check "$f: a rebuild killed after its jump" no "$([ -f "$RUN/kill.$f" ] && echo yes || echo no)"
        # the tunnel file goes: error, direct (teardown)
        mv "$WGS_DATA/tunnels/wg-KD-6.conf" "$RUN/kd6.conf"
        ctl status >/dev/null
        check "$f: error - nothing of ours left in iptables or ip6tables" "error 0 0" "$(st state) $(nat | grep -c -- 'wgs_dns') $(nat6 | grep -c -- 'wgs_dns')"
        mv "$RUN/kd6.conf" "$WGS_DATA/tunnels/wg-KD-6.conf"
        ctl down >/dev/null
    done
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    # IPv4 only, kill switch on error: the first set-up killed, then the
    # tunnel file goes (error_block, not teardown)
    conf "$WGS_DL/wg-KD-4.conf" 203.0.113.71:51820
    ctl import wg-KD-4.conf >/dev/null
    ctl set ks_error 1 >/dev/null
    rm -rf "$WGS_IPT_DIR"; : > "$RUN/kill.iptables"
    WGS_IPT="$FAKES/iptables-k" ctl up wg-KD-4 >/dev/null 2>&1
    check "IPv4: the first set-up killed" no "$([ -f "$RUN/kill.iptables" ] && echo yes || echo no)"
    rm -f "$WGS_DATA/tunnels/wg-KD-4.conf"
    ctl status >/dev/null
    check "IPv4, kill switch on error: blocked, nothing of ours left in iptables" "error blocked 0" "$(st state) $(route_of) $(nat | grep -c -- 'wgs_dns')"
    ctl set ks_error 0 >/dev/null
    ctl down >/dev/null
    # LAN DNS through the tunnel: the first IPv6 DNS refusal chain killed
    # right after its jump went in (dns6b.want does not name it yet)
    conf "$WGS_DL/wg-KD-5.conf" 203.0.113.72:51820
    ctl import wg-KD-5.conf >/dev/null
    ctl set landns 1 >/dev/null
    rm -rf "$WGS_IPT_DIR"; date +%s > "$STATE/fake_hs"; : > "$RUN/kill.dnsb"
    WGS_IPT6="$FAKES/ip6tables-k" ctl up wg-KD-5 >/dev/null 2>&1
    check "IPv6 DNS refusal: killed after its first jump (jump there)" "no 1" "$([ -f "$RUN/kill.dnsb" ] && echo yes || echo no) $(grep -cx -- '-A OUTPUT -j wgs_dnsb' "$WGS_IPT_DIR/v6/filter" 2>/dev/null)"
    ctl down >/dev/null
    check "IPv6 DNS refusal: off - nothing of ours left in ip6tables, no state" "0 no" "$(grep -c -- 'wgs_dnsb' "$WGS_IPT_DIR/v6/filter" 2>/dev/null) $([ -f "$STATE/dns6b.want" ] && echo yes || echo no)"
    ctl set landns 0 >/dev/null
    export WGS_IP="$REALIP"
fi

if want dns6_bad; then
    echo "dns6_bad: an IPv6 server in the DNS line that is not an address is skipped, the next one is used"
    export WGS_IP="$FAKES/ipn"
    nat6() { cat "$WGS_IPT_DIR/v6/nat" 2>/dev/null; }
    reset_state; rm -rf "$WGS_IPT_DIR"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    conf "$WGS_DL/wg-CB-6.conf" 203.0.113.70:51820
    sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#; s#^DNS = .*#DNS = 10.2.0.1, fd00::1::2, 1:2:3:4:5:6:7:8:9, 12345::1, fd00::53#' "$WGS_DL/wg-CB-6.conf"
    ctl import wg-CB-6.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-CB-6 >/dev/null
    check "the first IPv6 server that is an address: status, redirect" "tunnel 10.2.0.1 fd00::53 1" "$(st dns) $(st dns_server) $(nat6 | grep -cxF -- '-A wgs_dns -o wgs0 -p udp --dport 53 -j DNAT --to-destination [fd00::53]:53')"
    check "the others never reach ip6tables" 0 "$(nat6 | grep -c -e '::1::2' -e '7:8:9' -e '12345')"
    ctl down >/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    export WGS_IP="$REALIP"
fi

if want build_fetch; then
    echo "build_fetch: build.sh never builds a source tree that was not checked (stub curl / git, no network)"
    BF="$RUN/build_fetch"; rm -rf "$BF"; mkdir -p "$BF/bin" "$BF/w"
    sed -n '/^fetch() {/,/^}/p' "$REPO/build.sh" > "$BF/fetch.sh"
    if [ ! -s "$BF/fetch.sh" ]; then
        check "fetch() found in build.sh" yes no
    else
        printf '#!/bin/sh\nexit 22\n' > "$BF/bin/curl"     # no tarball: the git fallback
        # git: clone makes the folder; checkout fails while $BF/co.fail is
        # there; rev-parse prints the commit in $BF/head
        cat > "$BF/bin/git" <<EOF
#!/bin/sh
case "\$1" in
    clone) mkdir -p "\$4" && : > "\$4/source.c" ;;
    -C) case "\$3" in
            checkout) [ -f "$BF/co.fail" ] && exit 1; exit 0 ;;
            rev-parse) cat "$BF/head" ;;
        esac ;;
esac
EOF
        chmod 755 "$BF/bin/curl" "$BF/bin/git"
        fr() { ( cd "$BF/w" && PATH="$BF/bin:$PATH" bash -c 'set -euo pipefail; . "$1"; fetch src u g v1 sha 1111111111111111111111111111111111111111' sh "$BF/fetch.sh" >/dev/null 2>&1 ); echo $?; }
        : > "$BF/co.fail"; echo 1111111111111111111111111111111111111111 > "$BF/head"
        check "git checkout fails: the run stops, no source folder" "1 no" "$(fr) $([ -d "$BF/w/src" ] && echo yes || echo no)"
        rm -f "$BF/co.fail"; echo 2222222222222222222222222222222222222222 > "$BF/head"
        check "next run, another commit: refused, no source folder" "1 no" "$(fr) $([ -d "$BF/w/src" ] && echo yes || echo no)"
        echo 1111111111111111111111111111111111111111 > "$BF/head"
        check "the pinned commit: taken" "0 yes no" "$(fr) $([ -f "$BF/w/src/source.c" ] && echo yes || echo no) $([ -e "$BF/w/src.part" ] && echo yes || echo no)"
        # (.wgs-checked: the mark by which an older build.sh took a folder as checked)
        echo planted > "$BF/w/src/planted.c"; echo "sha 1111111111111111111111111111111111111111" > "$BF/w/src/.wgs-checked"
        check "a folder that is there already, also one marked as checked: fetched anew, nothing of it left" "0 yes no" "$(fr) $([ -f "$BF/w/src/source.c" ] && echo yes || echo no) $([ -e "$BF/w/src/planted.c" ] || [ -e "$BF/w/src/.wgs-checked" ] && echo yes || echo no)"
        : > "$BF/co.fail"
        check "a folder that is there already, no source to be had: the run stops, the folder is not used" "1 no" "$(fr) $([ -d "$BF/w/src" ] && echo yes || echo no)"
    fi
fi

if want webui; then
    echo "webui: the page script, and tunnel names kept out of handler code (node)"
    if command -v node >/dev/null; then
        mkdir -p "$RUN/webui"
        # every page: its script parses, no inline handler (any event, any
        # quoting) interpolates a value
        for pg in "$REPO"/webroot/*.html; do
            b=${pg##*/}; b=${b%.html}
            sed -n '/<script>/,/<\/script>/p' "$pg" | sed '1d;$d' > "$RUN/webui/$b.js"
            check "$b.html: page script parses (node --check)" 0 "$(node --check "$RUN/webui/$b.js" >/dev/null 2>&1; echo $?)"
        done
        check "no inline handler interpolates a value (every page)" 0 "$(cat "$REPO"/webroot/*.html | grep -cE "on[a-z]+[[:space:]]*=[[:space:]]*(\"[^\"]*|'[^']*)?[$][{]")"
        node "$REPO/tests/webui_rows.js" "$REPO/webroot/index.html" > "$RUN/webui/rows.txt" 2>&1
        while IFS= read -r l; do
            case "$l" in
                "  ok   "*) check "${l#  ok   }" ok ok ;;
                "  FAIL "*) check "${l#  FAIL }" ok fail ;;
                *) check "row test: $l" ok fail ;;
            esac
        done < "$RUN/webui/rows.txt"
    else
        echo "  skip (node missing)"
    fi
fi

if want resolve; then
    echo "resolve: host-name endpoint - only root's DNS query goes around the tunnel"
    reset_state
    RL="$RUN/resolve.log"; rm -f "$RL"
    # busybox as resolve_host uses it ("timeout N CMD...", "nslookup NAME
    # SERVER"); nslookup notes rule 5001 and where root's DNS query and an
    # app's connection to the same address would go at that moment
    cat > "$FAKES/bb" <<EOF
#!/bin/sh
dev() { case "\$1" in *"dev wgs0"*) echo wgs0 ;; *"dev wlan0"*) echo wlan0 ;; *) echo blocked ;; esac; }
case "\$1" in
    timeout) shift 2; exec "\$@" ;;
    nslookup)
        r=\$("$REALIP" rule | sed -n 's/^5001:[[:space:]]*//p' | tr -s '\t ' ' ' | sed 's/ \$//')
        q=\$("$REALIP" route get "\$3" uid 0 ipproto udp dport 53 2>&1 | head -n 1)
        a=\$("$REALIP" route get "\$3" uid 10000 ipproto tcp dport 853 2>&1 | head -n 1)
        echo "\$3|\$r|\$(dev "\$q")|\$(dev "\$a")" >> "$RL"
        [ "\$3" = 1.0.0.1 ] || exit 1
        printf 'Server:\t\t%s\nAddress:\t%s:53\n\nName:\t%s\nAddress: 203.0.113.80\n' "\$3" "\$3" "\$2" ;;
    *) exit 127 ;;
esac
EOF
    chmod 755 "$FAKES/bb"
    conf "$WGS_DL/wg-HO-1.conf" vpn.example.com:51820
    ctl import wg-HO-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    WGS_BB="$FAKES/bb" ctl up wg-HO-1 >/dev/null
    check "Cloudflare first; the second resolver answers" "1.1.1.1 1.0.0.1" "$(cut -d'|' -f1 "$RL" | tr '\n' ' ' | sed 's/ $//')"
    check "the tunnel is up on the address from the lookup" "up 203.0.113.80:51820" "$(st state) $(st endpoint)"
    # the parts of the first rule 5001 noted ("-": not in it); other selectors may stand next to them
    r5001() { for k in "$@"; do sed -n 1p "$RL" | cut -d'|' -f2 | awk -v k="$k" '{ v = "-"; for (i = 1; i < NF; i++) if ($i == k) v = $(i + 1); sub(/\/32$/, "", v); printf "%s %s ", k, v }'; done | sed 's/ $//'; }
    check "rule 5001: root's DNS query to the resolver only" "to 1.1.1.1 uidrange 0-0 dport 53 lookup 1028" "$(r5001 to uidrange dport lookup)"
    # the tunnel stops answering while it captures traffic: the name is looked up again
    : > "$RL"
    echo 0 > "$STATE/resolved_at"; echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"
    WGS_BB="$FAKES/bb" ctl status >/dev/null
    check "looked up again: root's query leaves on the network" wlan0 "$(sed -n 1p "$RL" | cut -d'|' -f3)"
    if [ "${WGS_UIDS:-0}" = 1 ]; then
        check "meanwhile an app's connection to the resolver's address stays in the tunnel" wgs0 "$(sed -n 1p "$RL" | cut -d'|' -f4)"
    else
        echo "  skip app uid case (no --map-auto)"
    fi
    check "no rule 5001 left" 0 "$(ip rule | grep -c '^5001:')"
    # an ip without "dport" in rules, then one without uidrange: still looked up
    for v in dport uidrange; do
        printf '#!/bin/sh\ncase "$*" in *"pref 5001"*"%s"*) exit 2 ;; esac\nexec "%s" "$@"\n' "$v" "$REALIP" > "$FAKES/ip-no$v"; chmod 755 "$FAKES/ip-no$v"
        ctl down >/dev/null; : > "$RL"; date +%s > "$STATE/fake_hs"
        WGS_IP="$FAKES/ip-no$v" WGS_BB="$FAKES/bb" ctl up wg-HO-1 >/dev/null
        check "ip without $v in rules: looked up, $( [ "$v" = dport ] && echo 'uid only' || echo 'as before')" "up to 1.1.1.1 $v - lookup 1028$( [ "$v" = dport ] && echo ' uidrange 0-0')" "$(st state) $(r5001 to "$v" lookup $( [ "$v" = dport ] && echo uidrange))"
    done
    # an answer whose first dotted token after "Name:" is no address (busybox
    # 1.35 prints an A reply that holds an AAAA record and a CNAME to a name of
    # four number labels like this): no lookup result, the tunnel waits
    ctl down >/dev/null
    cat > "$FAKES/bb-mix" <<'EOF'
#!/bin/sh
case "$1" in timeout) shift 2; exec "$@" ;; esac
printf 'Server:\t\t%s\nAddress:\t%s:53\n\nNon-authoritative answer:\nName:\t%s\nAddress: 2001:db8::14\n%s\tcanonical name = 999.999.999.999\n' "$3" "$3" "$2" "$2"
EOF
    chmod 755 "$FAKES/bb-mix"
    date +%s > "$STATE/fake_hs"
    WGS_BB="$FAKES/bb-mix" ctl up wg-HO-1 >/dev/null
    check "an answer without an IPv4 address (999.999.999.999 after Name:): not taken as the server" "handshaking resolving endpoint=" "$(st state) $(st reason) endpoint=$(st endpoint)"
    ctl down >/dev/null
fi

if want exitip; then
    echo "exitip: the exit address is asked over HTTPS first (fake curl, no network)"
    reset_state; mkdir -p "$STATE"
    CD="$RUN/curl"; rm -rf "$CD"; mkdir -p "$CD/path"
    export WGS_CURLLOG="$CD/log" WGS_CURLMODE="$CD/mode" WGS_CURLDIR="$CD"
    # curl: notes its arguments; what a URL answers is in $WGS_CURLMODE
    # ("<part of the URL> <file in $CD | fail>", no line = fail)
    cat > "$CD/curl" <<'EOF'
#!/bin/sh
for a in "$@"; do u=$a; done
echo "${WGS_CURLTAG:-sys} $*" >> "$WGS_CURLLOG"
m=$(awk -v u="$u" 'index(u, $1) { print $2; exit }' "$WGS_CURLMODE" 2>/dev/null)
case "$m" in ""|fail) exit 35 ;; esac
cat "$WGS_CURLDIR/$m"
EOF
    printf '#!/bin/sh\nWGS_CURLTAG=path exec "%s" "$@"\n' "$CD/curl" > "$CD/path/curl"
    chmod 755 "$CD/curl" "$CD/path/curl"
    # the services' answers (pretty-printed, as they send them; documentation addresses)
    cat > "$CD/ipinfo.json" <<'EOF'
{
  "ip": "203.0.113.7",
  "hostname": "host.example.net",
  "city": "Exampleton",
  "region": "Example Region",
  "country": "ZZ",
  "loc": "0.0000,0.0000",
  "org": "AS64500 Example Net",
  "timezone": "Etc/UTC",
  "readme": "https://ipinfo.io/missingauth"
}
EOF
    cat > "$CD/ipwho.json" <<'EOF'
{
    "ip": "203.0.113.8",
    "success": true,
    "type": "IPv4",
    "country": "Exampleland",
    "country_code": "ZZ",
    "city": "Sampleville",
    "connection": {
        "asn": 64500,
        "org": "Example Org",
        "isp": "Example ISP",
        "domain": "example.net"
    }
}
EOF
    cat > "$CD/ifconfig.json" <<'EOF'
{
  "ip": "203.0.113.9",
  "ip_decimal": 3405803785,
  "country": "Exampleland",
  "country_iso": "ZZ",
  "city": "Testburg",
  "asn": "AS64500",
  "asn_org": "Third Example Org"
}
EOF
    echo '{"ip": "203.0.113.66<script>", "country": "XX"}' > "$CD/bad.json"
    ex() { WGS_CURL="$CD/curl" WGS_BB="$RUN/no-busybox" PATH="$CD/path:$PATH" ctl exitip 2>&1; }
    keys() { sed 's/=.*//' | tr '\n' ' ' | sed 's/ $//'; }
    printf 'ipinfo.io ipinfo.json\nipwho.is ipwho.json\nifconfig.co ifconfig.json\n' > "$WGS_CURLMODE"
    out=$(ex)
    check "HTTPS, first service: its address, place and provider" "ip=203.0.113.7|country=ZZ|city=Exampleton|isp=AS64500 Example Net|proto=https|ok=1" "$(echo "$out" | grep -E '^(ip|country|city|isp|proto|ok)=' | tr '\n' '|' | sed 's/|$//')"
    check "the output keys: the old ones in their order, proto added" "ip country city isp via proto ok" "$(echo "$out" | keys)"
    check "one request: curl -s --max-time 8 to https://ipinfo.io/json, the certificate checked" "1|sys -s --max-time 8 https://ipinfo.io/json|0" "$(grep -c . "$WGS_CURLLOG")|$(cat "$WGS_CURLLOG")|$(grep -c -e ' -k' -e 'insecure' "$WGS_CURLLOG")"
    check "tunnel off: via empty" "via=" "$(echo "$out" | grep '^via=')"
    : > "$WGS_CURLLOG"; printf 'ipinfo.io fail\nipwho.is ipwho.json\nifconfig.co ifconfig.json\n' > "$WGS_CURLMODE"
    out=$(ex)
    check "first service fails: the second one over HTTPS" "ip=203.0.113.8|country=Exampleland|city=Sampleville|isp=Example ISP|proto=https|ok=1" "$(echo "$out" | grep -E '^(ip|country|city|isp|proto|ok)=' | tr '\n' '|' | sed 's/|$//')"
    check "both asked over HTTPS, nothing over HTTP" "2 0" "$(grep -c 'https://' "$WGS_CURLLOG") $(grep -c ' http://' "$WGS_CURLLOG")"
    : > "$WGS_CURLLOG"; printf 'ipinfo.io bad.json\nipwho.is ipwho.json\n' > "$WGS_CURLMODE"
    check "an answer whose address is not an address is not used" "ip=203.0.113.8" "$(ex | grep '^ip=')"
    : > "$WGS_CURLLOG"; printf 'https://ipinfo.io fail\nhttps://ipwho.is fail\nifconfig.co ifconfig.json\nhttp:// ipinfo.json\n' > "$WGS_CURLMODE"
    out=$(ex)
    check "both fail: the third service, over HTTPS too" "ip=203.0.113.9|country=Exampleland|city=Testburg|isp=Third Example Org|proto=https|ok=1" "$(echo "$out" | grep -E '^(ip|country|city|isp|proto|ok)=' | tr '\n' '|' | sed 's/|$//')"
    check "three HTTPS requests with the checked curl, none over plain HTTP" "sys sys sys|0" "$(cut -d' ' -f1 "$WGS_CURLLOG" | tr '\n' ' ' | sed 's/ $//')|$(grep -c 'http://' "$WGS_CURLLOG")"
    check "the third request: curl -s --max-time 8 https://ifconfig.co/json" 1 "$(grep -c '^sys -s --max-time 8 https://ifconfig.co/json$' "$WGS_CURLLOG")"
    : > "$WGS_CURLLOG"
    out=$(WGS_CURL="$RUN/no-curl" WGS_BB="$RUN/no-busybox" PATH="$CD/path:$PATH" ctl exitip 2>&1)
    check "no curl for HTTPS: an error, nothing asked over plain HTTP" "0 0 1 0" "$(echo "$out" | kv ok) $(echo "$out" | grep -c '^ip=') $(echo "$out" | grep -c '^error=no curl') $(grep -c . "$WGS_CURLLOG")"
    : > "$WGS_CURLMODE"
    out=$(ex)
    check "nothing answers: an error, no address" "0 0 1" "$(echo "$out" | kv ok) $(echo "$out" | grep -c '^ip=') $(echo "$out" | grep -c '^error=no answer')"
    # a value with backslashes (the WebUI's shell, mksh, reads them in echo):
    # printed as it came, never a line of its own
    printf '{\n  "ip": "203.0.113.7",\n  "city": "Exampleton",\n  "country": "ZZ",\n  "org": "AS64500 Back\\nvia=wgs0 \\c slash"\n}\n' > "$CD/bs.json"
    printf 'ipinfo.io bs.json\n' > "$WGS_CURLMODE"
    out=$(ex)
    check "HTTPS answer with backslashes: printed as it is, no extra line" "7 1 1" "$(echo "$out" | grep -c .) $(echo "$out" | grep -c '^via=') $(echo "$out" | grep -cF 'isp=AS64500 Back\nvia=wgs0 \c slash')"
    printf '{\n  "ip": "203.0.113.9",\n  "country": "Exampleland",\n  "city": "Testburg",\n  "asn_org": "Third\\nvia=wgs0 \\c x"\n}\n' > "$CD/bs2.json"
    printf 'https://ipinfo.io fail\nhttps://ipwho.is fail\nifconfig.co bs2.json\n' > "$WGS_CURLMODE"
    out=$(ex)
    check "third service's answer with backslashes: the same" "7 1 1" "$(echo "$out" | grep -c .) $(echo "$out" | grep -c '^via=') $(echo "$out" | grep -cF 'isp=Third\nvia=wgs0 \c x')"
    # through the tunnel: via says so, as before
    conf "$WGS_DL/wg-EX-1.conf" 203.0.113.91:51820
    ctl import wg-EX-1.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-EX-1 >/dev/null
    printf 'ipinfo.io ipinfo.json\n' > "$WGS_CURLMODE"
    out=$(ex)
    check "tunnel up: via=wgs0 as before, proto next to it" "via=wgs0 proto=https" "$(echo "$out" | grep '^via=') $(echo "$out" | grep '^proto=')"
    ctl down >/dev/null
    unset WGS_CURLLOG WGS_CURLMODE WGS_CURLDIR
fi

if want ks_error; then
    echo "ks_error: with the setting on, a tunnel that cannot be built blocks traffic like a down one (kill switch)"
    nat() { cat "$WGS_IPT_DIR/nat" 2>/dev/null; }
    lan_of() { r=$(ip route get 192.168.1.1 2>&1 | head -n1); case "$r" in *"dev wlan0"*) echo wlan0 ;; *) echo other ;; esac; }
    r4() { ip rule | grep -c "^$1:"; }
    r6() { ip -6 rule | grep -c "^$1:"; }
    desc() { sed -n 's/^description=.*Status: //p' "$MOD/module.prop"; }
    logn() { grep -c -- "$1" "$WGS_DATA/logs/wg-shield.log"; }
    reset_state; rm -rf "$WGS_IPT_DIR"
    conf "$WGS_DL/wg-KE-1.conf" 203.0.113.92:51820
    conf "$WGS_DL/wg-KE-2.conf" 203.0.113.93:51820
    ctl import wg-KE-1.conf >/dev/null; ctl import wg-KE-2.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-KE-1 >/dev/null
    check "up; the setting is off by default" "up 0 1" "$(st state) $(st ks_error) $(st killswitch)"
    # the tunnel file disappears: error. Default: direct connection, as documented
    mv "$WGS_DATA/tunnels/wg-KE-1.conf" "$RUN/ke1.conf"
    ctl status >/dev/null
    check "default: error = direct connection, everything removed" "error tunnel_missing wlan0 0 0 no" "$(st state) $(st reason) $(route_of) $(r4 5020) $(ip route show table 51820 2>/dev/null | grep -c .) $(ip link show wgs0 >/dev/null 2>&1 && echo yes || echo no)"
    check "default: logged and described as direct" "1 0 1" "$(logn 'state: error (tunnel_missing) - direct connection') $(logn 'state: error (tunnel_missing) - kill switch blocks traffic') $(desc | grep -cxF '⚠️ Error: the tunnel file is missing · direct connection')"
    # settings written by an older version: no KS_ERROR line
    grep -v '^KS_ERROR=' "$WGS_DATA/settings.conf" > "$RUN/settings.old"; cp "$RUN/settings.old" "$WGS_DATA/settings.conf"
    ctl status >/dev/null
    check "settings without the key: off" "0 wlan0" "$(st ks_error) $(route_of)"
    check "set ks_error: only 0 or 1" 0 "$(ctl set ks_error on 2>&1 | kv ok)"
    check "set ks_error 1" "1 1" "$(ctl set ks_error 1 | kv ok) $(setting KS_ERROR)"
    check "error + kill switch + the setting: traffic blocked in that tick" "error tunnel_missing 1 blocked" "$(st state) $(st reason) $(st ks_error) $(route_of)"
    check "blocked like a down tunnel: capture rules, the unreachable route, no interface, no endpoint rule" "1 1 0 0 1 no" "$(r4 5020) $(r4 5021) $(r4 5000) $(ip -6 rule | grep -c '^5000:') $(ip route show table 51820 | grep -c '^unreachable default') $(ip link show wgs0 >/dev/null 2>&1 && echo yes || echo no)"
    check "only the unreachable route in table 51820" 1 "$(ip route show table 51820 | grep -c .)"
    check "IPv6 unreachable" "1 1" "$(ip -6 rule | grep -c '^5020:.*unreachable') $(ip -6 rule | grep -c '^5021:.*unreachable')"
    check "the Wi-Fi LAN stays reachable (local rules kept)" "wlan0 1 1" "$(lan_of) $(r4 5010) $(r4 5012)"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        check "Android's network check stays on its network" wlan0 "$(ip route get 1.1.1.1 mark 0x10064 uid 1073 2>&1 | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)"
    else
        echo "  skip uid case (no --map-auto)"
    fi
    check "a socket bound to the network is blocked too" blocked "$(ip route get 1.1.1.1 mark 0x10064 2>&1 | grep -q 'dev ' && echo open || echo blocked)"
    check "logged, described" "1 1" "$(logn 'state: error (tunnel_missing) - kill switch blocks traffic') $(desc | grep -cxF '⚠️ Error: the tunnel file is missing · internet blocked (kill switch)')"
    check "no DNS redirect left" 0 "$(nat | grep -c wgs_dns)"
    w0=$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")
    ctl status >/dev/null; ctl status >/dev/null
    check "stable over the next ticks: still blocked, nothing repaired, no warnings" "blocked $w0 1" "$(route_of) $(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log") $(logn 'kill switch blocks traffic')"
    # a second network appears while blocked: captured as well
    ip link add rmnet5 type veth peer name rmnet5p && ip link set rmnet5p up && ip link set rmnet5 up
    ip addr add 10.66.0.2/24 dev rmnet5; ip route add default via 10.66.0.1 dev rmnet5 table 1035
    echo "1035 rmnet5" >> "$WGS_RT_TABLES"; echo "105 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x10069/0x1ffff iif lo lookup 1035
    ctl status >/dev/null
    check "another internet network: blocked as well" blocked "$(ip route get 1.1.1.1 mark 0x10069 2>&1 | grep -q 'dev ' && echo open || echo blocked)"
    ip rule del pref 16000 fwmark 0x10069/0x1ffff iif lo lookup 1035
    ip link del rmnet5; sed -i '/^105 /d' "$RUN/networks"; sed -i '/^1035 /d' "$WGS_RT_TABLES"
    ctl status >/dev/null
    # leaving the block without leaving the error
    ctl set killswitch 0 >/dev/null
    check "kill switch off: direct in that tick, nothing left" "error wlan0 0 0" "$(st state) $(route_of) $(r4 5020) $(ip route show table 51820 2>/dev/null | grep -c .)"
    check "kill switch off: logged as direct again" 2 "$(logn 'state: error (tunnel_missing) - direct connection')"
    ctl set killswitch 1 >/dev/null
    check "kill switch on again: blocked" blocked "$(route_of)"
    ctl set ks_error 0 >/dev/null
    check "setting off: direct in that tick" "error wlan0 0" "$(st state) $(route_of) $(r4 5020)"
    ctl set ks_error 1 >/dev/null
    check "setting on again: blocked" blocked "$(route_of)"
    # pause and an Android VPN never block
    ctl pause 5 >/dev/null
    check "paused: direct" "paused wlan0 0" "$(st state) $(route_of) $(r4 5020)"
    ctl resume >/dev/null
    check "resumed: error and blocked again" "error blocked" "$(st state) $(route_of)"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        ip rule add pref 13000 fwmark 0x0/0x20000 iif lo uidrange 10000-19999 lookup 1028
        ctl status >/dev/null
        check "an Android VPN: paused, direct" "paused android_vpn wlan0" "$(st state) $(st reason) $(route_of)"
        ip rule del pref 13000
        ctl status >/dev/null
        check "the Android VPN is gone: blocked again" "error blocked" "$(st state) $(route_of)"
    else
        echo "  skip Android VPN case (no --map-auto)"
    fi
    # leaving the error: the tunnel file is back
    cp "$RUN/ke1.conf" "$WGS_DATA/tunnels/wg-KE-1.conf"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "tunnel file back: up, through the tunnel, its endpoint rule" "up wgs0 1" "$(st state) $(route_of) $(ip rule | grep -c '^5000:.*to 203.0.113.92 ')"
    check "logged as up" 1 "$(tail -n 3 "$WGS_DATA/logs/wg-shield.log" | grep -c 'state: up - wg-KE-1')"
    # the file becomes invalid while the tunnel is up (the error comes from tunnel_ensure)
    sed -i 's#^Endpoint = .*#Endpoint = 999.1.1.1:51820#' "$WGS_DATA/tunnels/wg-KE-1.conf"
    ctl status >/dev/null
    check "invalid tunnel file: error, blocked, the old tunnel's interface and endpoint rule gone" "error blocked no 0 0" "$(st state) $(route_of) $(ip link show wgs0 >/dev/null 2>&1 && echo yes || echo no) $(r4 5000) $(nat | grep -c wgs_dns)"
    check "its reason in the log line" 1 "$(logn 'state: error (invalid_tunnel: .*) - kill switch blocks traffic')"
    check "described in words, with what is wrong" 1 "$(desc | grep -cxF "⚠️ Error: the tunnel file is invalid: Endpoint is not a valid IPv4 address (got '999.1.1.1:51820') · internet blocked (kill switch)")"
    ctl status >/dev/null
    check "still blocked at the next tick" "error blocked 1" "$(st state) $(route_of) $(r4 5020)"
    # another tunnel switched on
    ctl up wg-KE-2 >/dev/null
    check "another tunnel switched on: up, through it" "up wg-KE-2 wgs0 1" "$(st state) $(st tunnel) $(route_of) $(ip rule | grep -c '^5000:.*to 203.0.113.93 ')"
    # back to the broken one from the command line is refused; root edits the settings: error, blocked
    sed -i 's/^ACTIVE=.*/ACTIVE=wg-KE-1/' "$WGS_DATA/settings.conf"
    ctl status >/dev/null
    check "the broken tunnel active again: blocked, no endpoint rule of the other tunnel" "error blocked 0" "$(st state) $(route_of) $(r4 5000)"
    ctl down >/dev/null
    check "down: off, direct, nothing left" "off wlan0 0 0 0" "$(st state) $(route_of) $(r4 5020) $(r6 5020) $(ip route show table 51820 2>/dev/null | grep -c .)"
    # boot with a tunnel that cannot be built: the boot guard is kept
    sed -i 's/^ACTIVE=.*/ACTIVE=wg-KE-1/' "$WGS_DATA/settings.conf"
    $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
    check "boot guard on" blocked "$(route_of)"
    ctl status >/dev/null
    check "first tick after boot: error, still blocked" "error blocked 1" "$(st state) $(route_of) $(st ks_error)"
    ctl set ks_error 0 >/dev/null
    $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1; ctl status >/dev/null
    check "the same boot with the setting off: direct after the first tick" "error wlan0" "$(st state) $(route_of)"
    ctl set ks_error 1 >/dev/null; ctl set killswitch 0 >/dev/null
    check "the setting on, the kill switch off: direct" "error wlan0 0" "$(st state) $(route_of) $(r4 5020)"
    ctl down >/dev/null
    check "lock released" no "$([ -d "$STATE/lock" ] && echo yes || echo no)"
fi

if want ks_error6; then
    echo "ks_error6: a tunnel that carries IPv6 enters the error state (kill switch on error): IPv6 never goes around it"
    reset_state; rm -rf "$WGS_IPT_DIR"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    # a Wi-Fi with IPv6, netd's IPv6 rules as for IPv4
    ip -6 addr add fd11::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip -6 rule add pref 32000 unreachable
    v6of() {  # v6of [mark M]: where IPv6 to a server on the internet goes
        r=$(ip -6 route get 2001:db8::99 "$@" 2>&1 | head -n 1)
        case "$r" in *"dev wgs0"*) echo wgs0 ;; *"dev wlan0"*) echo wlan0 ;; *) echo blocked ;; esac
    }
    # ip that runs a batch line by line and, after every command, notes the
    # command when IPv6 or IPv4 (unbound or bound to the Wi-Fi) leaves on it
    cat > "$FAKES/ipe" <<EOF
#!/bin/sh
p() {
    for a in "-6 route get 2001:db8::99" "-6 route get 2001:db8::99 mark 0x10064" "route get 192.0.2.99" "route get 192.0.2.99 mark 0x10064"; do
        "$REALIP" \$a 2>&1 | head -n 1 | grep -q 'dev wlan0' && echo "\$a after: \$1" >> "\$WGS_PROBELOG"
    done
}
case "\$*" in
    *" -batch "*) fam=""; [ "\$1" = -6 ] && fam=-6
        for f; do :; done
        while IFS= read -r l; do "$REALIP" \$fam \$l >/dev/null 2>&1; p "\$fam \$l"; done < "\$f"
        exit 0 ;;
esac
"$REALIP" "\$@"; rc=\$?
p "\$*"
exit \$rc
EOF
    chmod 755 "$FAKES/ipe"
    export WGS_PROBELOG="$RUN/probe6"
    for n in 1 2; do
        conf "$WGS_DL/wg-KF-$n.conf" "203.0.113.9$((n + 5)):51820"
        sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#' "$WGS_DL/wg-KF-$n.conf"
        ctl import "wg-KF-$n.conf" >/dev/null
    done
    ctl set ks_error 1 >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-KF-1 >/dev/null
    check "up, IPv6 through the tunnel" "up tunnel wgs0 wgs0" "$(st state) $(st ipv6) $(v6of) $(v6of mark 0x10064)"
    # the tunnel file disappears
    mv "$WGS_DATA/tunnels/wg-KF-1.conf" "$RUN/kf1.conf"; rm -f "$WGS_PROBELOG"
    WGS_IP="$FAKES/ipe" ctl status >/dev/null
    check "file missing: error, IPv6 and IPv4 blocked" "error blocked blocked blocked" "$(st state) $(v6of) $(v6of mark 0x10064) $(route_of)"
    check "file missing: nothing left on the Wi-Fi while the block was set up" "" "$(cat "$WGS_PROBELOG" 2>/dev/null)"
    w0=$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")
    ctl status >/dev/null; ctl status >/dev/null
    check "stable over the next ticks: blocked, nothing repaired" "blocked $w0" "$(v6of) $(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")"
    cp "$RUN/kf1.conf" "$WGS_DATA/tunnels/wg-KF-1.conf"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "file back: up, IPv6 through the tunnel again" "up tunnel wgs0" "$(st state) $(st ipv6) $(v6of)"
    # the file becomes invalid while the tunnel is up (the error comes from tunnel_ensure)
    sed -i 's#^Endpoint = .*#Endpoint = 999.1.1.1:51820#' "$WGS_DATA/tunnels/wg-KF-1.conf"; rm -f "$WGS_PROBELOG"
    WGS_IP="$FAKES/ipe" ctl status >/dev/null
    check "invalid file: error, IPv6 blocked" "error blocked blocked" "$(st state) $(v6of) $(v6of mark 0x10064)"
    check "invalid file: nothing left on the Wi-Fi while the block was set up" "" "$(cat "$WGS_PROBELOG" 2>/dev/null)"
    # another tunnel switched on, then off
    ctl up wg-KF-2 >/dev/null
    check "another tunnel: IPv6 through it" "up tunnel wgs0" "$(st state) $(st ipv6) $(v6of)"
    ctl down >/dev/null
    check "down: nothing of ours left in IPv6, direct" "0 0 wlan0" "$(ip -6 route show table 51820 2>/dev/null | grep -c .) $(ip -6 rule | grep -c '^50[0-9][0-9]:') $(v6of)"
    ip -6 rule del pref 32000 unreachable; ip -6 rule del pref 31000; ip -6 rule del pref 16000
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 addr del fd11::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    unset WGS_PROBELOG
fi

if want gpay; then
    echo "gpay: only Play services' traffic to Google's payment server goes around the tunnel, addresses from Android's resolver"
    if [ "${WGS_UIDS:-}" = 1 ]; then
    reset_state; rm -rf "$WGS_IPT_DIR"
    # Play services = uid 10123; ping / ping6 answer the payment server's
    # name with the address in $RUN/gp4 / $RUN/gp6 (as Android's ping prints
    # it), every call noted in $RUN/gp.calls
    printf '#!/bin/sh\necho "package:com.android.captiveportallogin uid:10050"\necho "package:com.google.android.gms uid:10123"\necho "package:com.google.android.gms.policy_sidecar_aps uid:10124"\n' > "$FAKES/pm-gms"
    printf '#!/bin/sh\necho "package:com.android.captiveportallogin uid:10050"\n' > "$FAKES/pm-nogms"
    cat > "$FAKES/gping" <<EOF
#!/bin/sh
for a; do :; done
[ "\$a" = payments-pa.googleapis.com ] || exit 1
echo "4 \$*" >> "$RUN/gp.calls"
[ -s "$RUN/gp4" ] || { echo "ping: unknown host \$a" >&2; exit 2; }
echo "PING \$a (\$(cat "$RUN/gp4")) from 10.2.0.2 wgs0: 56(84) bytes of data."
echo; echo "--- \$a ping statistics ---"; echo "1 packets transmitted, 0 received, 100% packet loss, time 0ms"
exit 1
EOF
    cat > "$FAKES/gping6" <<EOF
#!/bin/sh
for a; do :; done
[ "\$a" = payments-pa.googleapis.com ] || exit 1
echo "6 \$*" >> "$RUN/gp.calls"
[ -s "$RUN/gp6" ] || exit 2
# without -n the header names the address by its reverse DNS name
case " \$* " in *" -n "*) n=\$(cat "$RUN/gp6") ;; *) n=rdns.example ;; esac
echo "PING \$a(\$n) from fd00::2 wgs0: 56 data bytes"
exit 1
EOF
    cat > "$FAKES/getprop-s" <<EOF
#!/bin/sh
case "\$1" in sys.boot_completed) echo 1 ;; debug.tracing.screen_state) cat "$RUN/screen" ;; esac
EOF
    chmod 755 "$FAKES/pm-gms" "$FAKES/pm-nogms" "$FAKES/gping" "$FAKES/gping6" "$FAKES/getprop-s"
    echo 2 > "$RUN/screen"; echo 192.0.2.10 > "$RUN/gp4"; echo 2001:DB8:0:0::10 > "$RUN/gp6"; : > "$RUN/gp.calls"
    export WGS_PM="$FAKES/pm-gms" WGS_PING="$FAKES/gping" WGS_PING6="$FAKES/gping6" WGS_GETPROP="$FAKES/getprop-s" WGS_GPAY_KEEP=100
    r15() { ip rule | grep -c '^5015:'; }
    r15v6() { ip -6 rule | grep -c '^5015:'; }
    # where a socket of uid U to ADDRESS goes: the interface, or blocked
    via() { r=$(ip "$@" 2>&1 | head -n 1); case "$r" in *" dev "*) r=${r#* dev }; echo "${r%% *}" ;; *) echo blocked ;; esac; }
    gms() { via route get "$1" uid 10123; }
    app() { via route get "$1" uid 10200; }
    calls() { grep -c "^$1 " "$RUN/gp.calls"; }
    age() { sed -i 's/^[0-9]* /0 /' "$STATE/gpay_at"; }     # the last lookup long ago
    logn() { grep -c -- "$1" "$WGS_DATA/logs/wg-shield.log"; }
    conf "$WGS_DL/wg-GP-1.conf" 203.0.113.101:51820
    ctl import wg-GP-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-GP-1 >/dev/null
    check "up: on by default - one rule for Play services' uid to the address ping resolved" "up 1 1 1" "$(st state) $(st gpay) $(r15) $(ip rule | grep -c '^5015:.* to 192.0.2.10 .*uidrange 10123-10123 lookup 1028')"
    ctl set gpay 1 >/dev/null
    check "set gpay 1: one rule for Play services' uid to the address ping resolved" "up 1 1 1" "$(st state) $(st gpay) $(r15) $(ip rule | grep -c '^5015:.* to 192.0.2.10 .*uidrange 10123-10123 lookup 1028')"
    check "Play services to the payment server: the Wi-Fi; another app to it: the tunnel" "wlan0 wgs0" "$(gms 192.0.2.10) $(app 192.0.2.10)"
    # diag: Play services' uid and the address the lookup found
    gp_d=$(ctl diag 2>&1 | awk '/^== Google Pay/ { f = 1; next } /^$/ { f = 0 } f')
    check "diag: Google Pay's uid and the payment server's address" "1 1" "$(printf '%s\n' "$gp_d" | grep -cx 'uids: 10123') $(printf '%s\n' "$gp_d" | grep -c '^4 192\.0\.2\.10 [0-9][0-9]*$')"
    check "Play services to anything else: the tunnel" "wgs0 wgs0 wlan0" "$(gms 192.0.2.99) $(gms 1.1.1.1) $(gms 192.0.2.10)"
    check "resolved through ping bound to wgs0, logged" "1 4 -4 -c 1 -w 1 -I wgs0 payments-pa.googleapis.com 1 1" "$(calls 4) $(head -n 1 "$RUN/gp.calls") $(logn 'payments-pa.googleapis.com is 192.0.2.10') $(logn 'Play services (uid 10123)')"
    check "no IPv6 on the network: no IPv6 lookup, no IPv6 rule" "1 0 0" "$(calls 4) $(calls 6) $(r15v6)"
    ctl status >/dev/null; ctl status >/dev/null
    check "next ticks: not looked up again before the interval, nothing repaired" "1 1 0" "$(calls 4) $(r15) $(logn 'changed by someone else')"
    # Google answers with another address: the old one stays
    echo 192.0.2.11 > "$RUN/gp4"; age; ctl status >/dev/null
    check "rotated answer: looked up after the interval, both addresses kept" "2 2 wlan0 wlan0 wgs0" "$(calls 4) $(r15) $(gms 192.0.2.10) $(gms 192.0.2.11) $(app 192.0.2.11)"
    # a lookup that gives nothing changes nothing
    : > "$RUN/gp4"; age; ctl status >/dev/null
    check "failed lookup (asked with -4, then without): the kept addresses stay" "4 2 -4 plain" "$(calls 4) $(r15) $(sed -n 3p "$RUN/gp.calls" | cut -d' ' -f2) $(sed -n 4p "$RUN/gp.calls" | grep -q ' -4 ' && echo -4 || echo plain)"
    # 192.0.2.10 not seen for longer than the window (100 s here): dropped
    now=$(cut -d. -f1 /proc/uptime)
    sed -i "s/^4 192.0.2.10 .*/4 192.0.2.10 $((now - 200))/" "$STATE/gpay"
    echo 192.0.2.11 > "$RUN/gp4"; age; ctl status >/dev/null
    check "address not seen for the whole window: its rule gone, the other one stays" "1 wgs0 wlan0" "$(r15) $(gms 192.0.2.10) $(gms 192.0.2.11)"
    # the screen off with the Battery profile: nothing is pinged
    echo 1 > "$RUN/screen"; age; ctl status >/dev/null
    check "Battery profile, screen off: no lookup, the rule stays" "5 1" "$(calls 4) $(r15)"
    ctl set profile always >/dev/null
    check "Always profile, screen off: looked up" "6 1" "$(calls 4) $(r15)"
    ctl set profile battery >/dev/null; echo 2 > "$RUN/screen"
    # the setting
    check "set gpay: only 0 or 1" "0 1" "$(ctl set gpay x 2>&1 | kv ok) $(st gpay)"
    check "set gpay 0: no rule, Play services through the tunnel" "1 0 0 0 wgs0" "$(ctl set gpay 0 | kv ok) $(setting GPAY) $(st gpay) $(r15) $(gms 192.0.2.11)"
    ctl status >/dev/null
    check "setting off: no lookup on later ticks" "6 0" "$(calls 4) $(r15)"
    check "set gpay 1: the rule again" "1 1 1 wlan0" "$(ctl set gpay 1 | kv ok) $(st gpay) $(r15) $(gms 192.0.2.11)"
    # settings written by an older version: no GPAY line = on
    grep -v '^GPAY=' "$WGS_DATA/settings.conf" > "$RUN/settings.old"; cp "$RUN/settings.old" "$WGS_DATA/settings.conf"
    ctl status >/dev/null
    check "settings without the key: on" "1 1" "$(st gpay) $(r15)"
    ctl set gpay 1 >/dev/null
    # the default network changes to mobile data: the rules follow it
    ip link add rmnet7 type veth peer name rmnet7p && ip link set rmnet7p up && ip link set rmnet7 up
    ip addr add 10.67.0.2/24 dev rmnet7; ip route add default dev rmnet7 table 1037
    echo "1037 rmnet7" >> "$WGS_RT_TABLES"; echo "107 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x1006b/0x1ffff iif lo lookup 1037
    ip rule del pref 31000; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1037
    c0=$(calls 4); ctl status >/dev/null
    check "default network changed: looked up at once, the rule on the new network" "$((c0 + 1)) 1 1 rmnet7 wgs0" "$(calls 4) $(r15) $(ip rule | grep -c '^5015:.* to 192.0.2.11 .*lookup 1037') $(gms 192.0.2.11) $(app 192.0.2.11)"
    ip rule del pref 31000; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip rule del pref 16000 fwmark 0x1006b/0x1ffff iif lo lookup 1037
    sed -i '/^107 /d' "$RUN/networks"; sed -i '/ rmnet7$/d' "$WGS_RT_TABLES"; ip link del rmnet7
    ctl status >/dev/null
    check "back on the Wi-Fi: the rule follows" "1 wlan0" "$(r15) $(gms 192.0.2.11)"
    # the Wi-Fi gets IPv6: IPv6 addresses too
    echo 0 > "$WGS_PROC6/all/disable_ipv6"
    ip -6 addr add fd11::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    age; ctl status >/dev/null
    check "network with IPv6: IPv6 looked up, its rule as ip lists the address" "1 1 1 wlan0 blocked" "$(calls 6) $(r15v6) $(ip -6 rule | grep -c '^5015:.* to 2001:db8::10 .*uidrange 10123-10123 lookup 1028') $(via -6 route get 2001:db8::10 uid 10123) $(via -6 route get 2001:db8::10 uid 10200)"
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ctl status >/dev/null
    check "IPv6 gone from the network: no IPv6 rule, IPv4 kept" "0 1" "$(r15v6) $(r15)"
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ctl status >/dev/null
    check "IPv6 back: its kept address again" 1 "$(r15v6)"
    # the tunnel stops answering, kill switch on: everything else blocked, the payment server still reachable
    echo $(( $(date +%s) - 400 )) > "$STATE/fake_hs"; ctl status >/dev/null
    check "tunnel not answering, kill switch: the rule stays, the rest stays in" "notup 1 wlan0 wgs0" "$([ "$(st state)" = up ] && echo up || echo notup) $(r15) $(gms 192.0.2.11) $(gms 192.0.2.99)"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    # pause, an Android VPN, restart, off
    b="$(r15) $(r15v6)"; ctl pause 5 >/dev/null
    check "paused: no rule" "1 1 paused 0 0" "$b $(st state) $(r15) $(r15v6)"
    ctl resume >/dev/null; ctl status >/dev/null
    check "resumed: the rules again" "up 1 1" "$(st state) $(r15) $(r15v6)"
    ip rule add pref 13000 fwmark 0x0/0x20000 iif lo uidrange 10000-19999 lookup 1028
    b="$(r15) $(r15v6)"; ctl status >/dev/null
    check "an Android VPN: steps aside, no rule" "1 1 paused android_vpn 0 0" "$b $(st state) $(st reason) $(r15) $(r15v6)"
    ip rule del pref 13000; ctl status >/dev/null
    check "the VPN gone: the rules again" "up 1 1" "$(st state) $(r15) $(r15v6)"
    c0=$(calls 4)
    ctl restart >/dev/null 2>&1; wd=$(cat "$STATE/watchdog.pid" 2>/dev/null); [ -n "$wd" ] && kill "$wd" 2>/dev/null; sleep 0.3
    p=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "restart: looked up again, exactly the wanted rules" "1 1 1 1" "$([ "$(calls 4)" -gt "$c0" ] && echo 1 || echo 0) $(r15) $(r15v6) $(ip rule | grep -c '^5015:.* to 192.0.2.11 ')"
    b="$(r15) $(r15v6)"; ctl down >/dev/null
    check "off: no rule in either family" "1 1 off 0 0 wlan0" "$b $(st state) $(r15) $(r15v6) $(gms 192.0.2.11)"
    gpf() { find "$STATE" -maxdepth 1 -name 'gpay*' | grep -c .; }
    b=$(gpf); $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
    check "boot: the addresses, the last lookup and the uid are forgotten" "3 0" "$b $(gpf)"
    # no ping6 on the phone: ping -6
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    cat > "$FAKES/gping46" <<EOF
#!/bin/sh
case "\$1" in -6) shift; exec "$FAKES/gping6" "\$@" ;; esac
exec "$FAKES/gping" "\$@"
EOF
    chmod 755 "$FAKES/gping46"
    : > "$RUN/gp.calls"
    WGS_PING="$FAKES/gping46" WGS_PING6="$RUN/no-ping6" ctl up wg-GP-1 >/dev/null
    check "no ping6: IPv6 looked up with ping -6" "1 1 1" "$(calls 4) $(calls 6) $(r15v6)"
    ctl down >/dev/null
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 addr del fd11::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    # Play services not installed: nothing looked up, no rule
    reset_state; : > "$RUN/gp.calls"; echo 192.0.2.10 > "$RUN/gp4"; ctl set gpay 1 >/dev/null
    export WGS_PM="$FAKES/pm-nogms"
    ctl import wg-GP-1.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-GP-1 >/dev/null
    check "no Play services uid: no lookup, no rule, said once in the log" "up 0 0 1" "$(st state) $(calls 4) $(r15) $(logn 'Play services is not installed')"
    # diag: why there is no uid and no address
    gp_d=$(ctl diag 2>&1 | awk '/^== Google Pay/ { f = 1; next } /^$/ { f = 0 } f')
    check "diag: Play services not installed, no addresses yet" "1 1 2" "$(printf '%s\n' "$gp_d" | grep -cx 'uids: none (Play services not installed)') $(printf '%s\n' "$gp_d" | grep -cx 'addresses: none yet') $(printf '%s\n' "$gp_d" | grep -c .)"
    # installed later: "not installed" is asked again after the interval
    # (the file's age), not at every tick; a package manager without an
    # answer then is not asked again at the next tick either
    printf '#!/bin/sh\necho x >> "%s"\n' "$RUN/pm.calls" > "$FAKES/pm-silent"
    printf '#!/bin/sh\necho x >> "%s"\nexec "%s"\n' "$RUN/pm.calls" "$FAKES/pm-gms" > "$FAKES/pm-gmsc"
    chmod 755 "$FAKES/pm-silent" "$FAKES/pm-gmsc"
    : > "$RUN/pm.calls"; export WGS_PM="$FAKES/pm-gmsc"; ctl status >/dev/null
    b="$(grep -c . "$RUN/pm.calls") $(r15)"
    touch -d @1 "$STATE/gpay_uid"; export WGS_PM="$FAKES/pm-silent"; ctl status >/dev/null; ctl status >/dev/null
    b="$b $(grep -c . "$RUN/pm.calls") $(r15)"
    touch -d @1 "$STATE/gpay_uid"; export WGS_PM="$FAKES/pm-gmsc"; ctl status >/dev/null
    check "Play services installed later: not asked before the interval; after it asked once (also when pm is silent), then its rule, logged" "0 0 1 0 2 1 1 1" "$b $(grep -c . "$RUN/pm.calls") $(r15) $(logn 'Play services (uid 10123)') $(logn 'Play services is not installed')"
    export WGS_PM="$FAKES/pm-nogms"
    ctl down >/dev/null
    # the package manager gives no answer (early boot): no rule, asked again at the next tick
    reset_state; : > "$RUN/gp.calls"; ctl set gpay 1 >/dev/null
    printf '#!/bin/sh\nexit 1\n' > "$FAKES/pm-none"; chmod 755 "$FAKES/pm-none"
    export WGS_PM="$FAKES/pm-none"
    ctl import wg-GP-1.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-GP-1 >/dev/null
    b="$(calls 4) $(r15) $([ -f "$STATE/gpay_uid" ] && echo yes || echo no)"
    # diag: the package manager has not answered yet
    gp_d=$(ctl diag 2>&1 | awk '/^== Google Pay/ { f = 1; next } /^$/ { f = 0 } f')
    check "diag: Play services' uid not asked yet, no addresses yet" "1 1 2" "$(printf '%s\n' "$gp_d" | grep -cx 'uids: package manager not asked yet') $(printf '%s\n' "$gp_d" | grep -cx 'addresses: none yet') $(printf '%s\n' "$gp_d" | grep -c .)"
    export WGS_PM="$FAKES/pm-gms"; ctl status >/dev/null
    check "uid lookup without an answer: no rule, no lookup; once pm answers: the rule" "0 0 no 1 1 wlan0" "$b $(calls 4) $(r15) $(gms 192.0.2.10)"
    ctl down >/dev/null
    # a ping that resolves both families (newer iputils): without -4 it names the IPv6 address
    cat > "$FAKES/gpingu" <<EOF
#!/bin/sh
for a; do :; done
[ "\$a" = payments-pa.googleapis.com ] || exit 1
echo "4 \$*" >> "$RUN/gp.calls"
case " \$* " in *" -4 "*) n=\$(cat "$RUN/gp4") ;; *) n=\$(cat "$RUN/gp6") ;; esac
echo "PING \$a (\$n) 56 data bytes"
exit 1
EOF
    # an old IPv4-only ping: refuses -4
    cat > "$FAKES/gpingo" <<EOF
#!/bin/sh
for a; do :; done
[ "\$a" = payments-pa.googleapis.com ] || exit 1
echo "4 \$*" >> "$RUN/gp.calls"
case " \$* " in *" -4 "*) echo "ping: invalid option -- '4'" >&2; exit 2 ;; esac
echo "PING \$a (\$(cat "$RUN/gp4")) 56(84) bytes of data."
exit 1
EOF
    chmod 755 "$FAKES/gpingu" "$FAKES/gpingo"
    rm -f "$STATE/gpay" "$STATE/gpay_at"; : > "$RUN/gp.calls"
    WGS_PING="$FAKES/gpingu" ctl up wg-GP-1 >/dev/null
    check "ping resolving both families: asked for IPv4, its rule" "1 -4 1 1 wlan0" "$(calls 4) $(cut -d' ' -f2 "$RUN/gp.calls" | head -n 1) $(r15) $(ip rule | grep -c '^5015:.* to 192.0.2.10 ') $(gms 192.0.2.10)"
    ctl down >/dev/null
    rm -f "$STATE/gpay" "$STATE/gpay_at"; : > "$RUN/gp.calls"
    WGS_PING="$FAKES/gpingo" ctl up wg-GP-1 >/dev/null
    check "old ping that refuses -4: asked again without it, its rule" "2 -4 plain 1 wlan0" "$(calls 4) $(sed -n 1p "$RUN/gp.calls" | cut -d' ' -f2) $(sed -n 2p "$RUN/gp.calls" | grep -q ' -4 ' && echo -4 || echo plain) $(r15) $(gms 192.0.2.10)"
    ctl down >/dev/null
    # a busybox without the timeout applet: the lookup is bounded without it
    cat > "$FAKES/bb-notimeout" <<'EOF'
#!/bin/sh
case "$1" in --list) printf '%s\n' sh unzip ;; *) echo "$1: applet not found" >&2; exit 127 ;; esac
EOF
    chmod 755 "$FAKES/bb-notimeout"
    rm -f "$STATE/gpay" "$STATE/gpay_at"; : > "$RUN/gp.calls"
    WGS_BB="$FAKES/bb-notimeout" ctl up wg-GP-1 >/dev/null
    check "busybox without the timeout applet: the address still looked up, its rule" "1 1 wlan0" "$(calls 4) $(r15) $(gms 192.0.2.10)"
    ctl down >/dev/null
    # a lookup that hangs (the tunnel's DNS does not answer, then "unknown
    # host"): stopped at the round's deadline (1 s here), the round's other
    # lookups (the retry without -4) not made - the tick holds the lock
    cat > "$FAKES/gpings" <<EOF
#!/bin/sh
for a; do :; done
echo "4 \$*" >> "$RUN/gp.calls"
sleep 10
echo end >> "$RUN/gp.end"
echo "ping: unknown host \$a" >&2
exit 2
EOF
    chmod 755 "$FAKES/gpings"
    rm -f "$STATE/gpay" "$STATE/gpay_at" "$RUN/gp.end"; : > "$RUN/gp.calls"
    WGS_PING="$FAKES/gpings" WGS_GPAY_WAIT=1 ctl up wg-GP-1 >/dev/null 2>"$RUN/gp.err"
    check "lookup that hangs: stopped at the deadline, no other lookup in that round, nothing on stderr, no output file left" "1 0 0 0" "$(calls 4) $(cat "$RUN/gp.end" 2>/dev/null | grep -c .) $(grep -c . "$RUN/gp.err") $(find "$STATE" -maxdepth 1 -name 'gpay.out.*' | grep -c .)"
    ctl down >/dev/null
    # the tunnel carries IPv6, the Wi-Fi has none: Play services' IPv6 to the
    # server would go through the tunnel - unreachable, so it takes IPv4
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    conf "$WGS_DL/wg-GP-6.conf" 203.0.113.102:51820
    sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#' "$WGS_DL/wg-GP-6.conf"
    ctl import wg-GP-6.conf >/dev/null
    rm -f "$STATE/gpay" "$STATE/gpay_at"; : > "$RUN/gp.calls"; echo 192.0.2.10 > "$RUN/gp4"
    date +%s > "$STATE/fake_hs"; ctl up wg-GP-6 >/dev/null
    u6() { ip -6 rule | grep -c '^5015:.* to 2001:db8::10 .*unreachable'; }
    check "tunnel with IPv6, network without: IPv6 looked up, Play services' IPv6 to it unreachable, IPv4 around" "up tunnel 1 1 1 blocked wgs0 wgs0 1 wlan0" "$(st state) $(st ipv6) $(calls 6) $(r15v6) $(u6) $(via -6 route get 2001:db8::10 uid 10123) $(via -6 route get 2001:db8::10 uid 10200) $(via -6 route get 2001:db8::99 uid 10123) $(r15) $(gms 192.0.2.10)"
    # the Wi-Fi gets IPv6: the normal rule, without a new lookup
    ip -6 addr add fd11::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ctl status >/dev/null
    check "network gets IPv6: around the tunnel instead of unreachable, no new lookup" "1 1 0 1 wlan0" "$(calls 6) $(r15v6) $(u6) $(ip -6 rule | grep -c '^5015:.* to 2001:db8::10 .*lookup 1028') $(via -6 route get 2001:db8::10 uid 10123)"
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ctl status >/dev/null
    check "network loses IPv6: unreachable again" "1 1 blocked" "$(r15v6) $(u6) $(via -6 route get 2001:db8::10 uid 10123)"
    b="$(r15v6) $(u6)"; ctl set gpay 0 >/dev/null
    check "set gpay 0: no IPv6 rule, Play services' IPv6 through the tunnel" "1 1 0 wgs0" "$b $(r15v6) $(via -6 route get 2001:db8::10 uid 10123)"
    ctl set gpay 1 >/dev/null
    b=$(u6); ctl down >/dev/null
    check "off: no IPv6 rule" "1 0" "$b $(r15v6)"
    ip -6 addr del fd11::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    # an address not seen for the whole window (100 s here) while no lookup can
    # run - the tunnel down (kill switch), the screen off (Battery): its rule goes
    reset_state; : > "$RUN/gp.calls"; echo 192.0.2.10 > "$RUN/gp4"; export WGS_PM="$FAKES/pm-gms"; ctl set gpay 1 >/dev/null
    ctl import wg-GP-1.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-GP-1 >/dev/null
    b="$(r15)"; now=$(cut -d. -f1 /proc/uptime)
    sed -i "s/^4 192.0.2.10 .*/4 192.0.2.10 $((now - 200))/" "$STATE/gpay"
    echo $(( $(date +%s) - 400 )) > "$STATE/fake_hs"; ctl status >/dev/null
    b="$b $([ "$(st state)" = up ] && echo up || echo notup) $(r15)"
    echo 1 > "$RUN/screen"; date +%s > "$STATE/fake_hs"; c0=$(calls 4); ctl status >/dev/null
    b="$b $(st state) $(( $(calls 4) - c0 )) $(r15)"
    echo 2 > "$RUN/screen"; ctl status >/dev/null
    check "address older than the window: its rule gone while down and with the screen off (no lookup), back with the next lookup" "1 notup 0 up 0 0 1 wlan0" "$b $(r15) $(gms 192.0.2.10)"
    ctl down >/dev/null
    export WGS_PM="$FAKES/pm" WGS_PING="$FAKES/ping" WGS_GETPROP="$FAKES/getprop"
    unset WGS_PING6 WGS_GPAY_KEEP
    else
        echo "  skip gpay (no --map-auto: uidrange rules need the uids)"
    fi
fi

if want kslookup; then
    echo "kslookup: what a host-name lookup leaves as it is; the lookup's way out (rule 5001) takes no app's DNS along"
    reset_state; rm -rf "$WGS_IPT_DIR"; rm -f "$RUN/wifi_status"
    KL="$RUN/kl.log"; KLM="$RUN/kl.mode"; KLD="$RUN/kl.dns"; rm -f "$KL" "$KLD"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"           # the phone has IPv6, the Wi-Fi too
    ip -6 addr add 2001:db8:1::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add 2001:db8:1::/64 dev wlan0 table 1028 2>/dev/null
    ip -6 route add default via 2001:db8:1::1 dev wlan0 table 1028 2>/dev/null
    ip -6 rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip -6 rule add pref 32000 unreachable
    # where traffic goes now, a word each: IPv4 of an app, IPv4 of a socket
    # bound to the network, the same two for IPv6
    cat > "$FAKES/kl-ways" <<EOF
#!/bin/sh
w() { case "\$("$REALIP" "\$@" 2>&1 | head -n 1)" in *"dev wgs0"*) printf 'wgs0 ' ;; *"dev wlan0"*) printf 'wlan0 ' ;; *) printf 'blocked ' ;; esac; }
case "\$1" in
    app) w route get 198.51.100.7; w route get 198.51.100.7 mark 0x10064; w -6 route get 2001:db8:f::7; w -6 route get 2001:db8:f::7 mark 0x10064 ;;
    lan) w route get 192.168.1.9; w route get 192.168.1.9 mark 0x10064; w -6 route get 2001:db8:1::9; w -6 route get 2001:db8:1::9 mark 0x10064 ;;
    own) w route get "\$2" uid 0 ipproto udp dport 53 ;;
    uid) w route get 198.51.100.7 mark 0x10064 uid "\$2"; w -6 route get 2001:db8:f::7 mark 0x10064 uid "\$2" ;;
    dns) w route get "\$2" mark 0x10064 uid 10000 ipproto udp dport 53 ;;
esac
EOF
    # the root manager's busybox: nslookup notes, while it runs,
    # "resolver|app|LAN|its own query|capture rules|Android's check, login page|an app's own DNS query to the resolver|"
    # and answers as kl.mode says: ok, none (no such name), late (stopped by timeout), 2nd (only 1.0.0.1 answers)
    cat > "$FAKES/kl-bb" <<EOF
#!/bin/sh
case "\$1" in timeout) shift 2; exec "\$@" ;; nslookup) ;; *) exit 127 ;; esac
k="$FAKES/kl-ways"
echo "\$3|\$("\$k" app)|\$("\$k" lan)|\$("\$k" own "\$3")|\$({ "$REALIP" rule; "$REALIP" -6 rule; } | grep -c '^502[0-2]:')|\$("\$k" uid 1073)\$("\$k" uid 10050)|\$("\$k" dns "\$3")|" >> "$KL"
[ -f "$KLD" ] && "$FAKES/kl-appdns"
m=\$(cat "$KLM"); [ "\$m" = 2nd ] && { [ "\$3" = 1.0.0.1 ] && m=ok || m=late; }
case "\$m" in none) exit 1 ;; late) exit 143 ;; esac
printf 'Server:\t\t%s\nAddress:\t%s:53\n\nName:\t%s\nAddress: 203.0.113.80\n' "\$3" "\$3" "\$2"
EOF
    # ip as with a VPN app connected (netd's rule for its apps)
    cat > "$FAKES/kl-ipvpn" <<EOF
#!/bin/sh
"$REALIP" "\$@"; rc=\$?
case "\$*" in rule|"-4 rule"|"rule show"|"rule list") echo "13000:	from all fwmark 0x0/0x20000 iif lo uidrange 0-99999 lookup 1050" ;; esac
exit \$rc
EOF
    printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$RUN/kl.dumps" "$FAKES/dumpsys" > "$FAKES/kl-dumpsys"
    chmod 755 "$FAKES"/kl-*
    export WGS_BB="$FAKES/kl-bb"
    kl_f() { cut -d'|' -f"$1" "$KL" | sort -u | tr '\n' ';' | sed 's/ *;$//; s/ *;/;/g'; }   # field N of all lookups noted
    kl_now() { "$FAKES/kl-ways" app | sed 's/ $//'; }
    # "lookups ran, how many of them had a direct way out for apps"
    kl_leaks() { echo "$([ -s "$KL" ] && echo looked-up || echo no-lookup) $(cut -d'|' -f2 "$KL" | grep -c wlan0)"; }
    # the next ticks until the name was looked up (at most 3: a repair may set the rules in one tick and look up in the next)
    kl_more() { local n; for n in 1 2 3; do [ -s "$KL" ] && break; ctl status >/dev/null; done; }
    kl_tick() { : > "$KL"; kl_more; }
    kl_left() { echo "$({ ip rule; ip -6 rule; } | grep -c '^50[0-9][0-9]:')$(ip route show table 51820 2>/dev/null; ip -6 route show table 51820 2>/dev/null) $(ip link show wgs0 >/dev/null 2>&1 && echo wgs0 || echo no-wgs0)"; }
    kl_mono() { cut -d. -f1 /proc/uptime; }
    # the phone starts again: the kernel's rules, table and link of ours are gone
    kl_reboot() {
        local p f
        for p in 5000 5001 5010 5011 5012 5013 5014 5015 5016 5020 5021 5022; do for f in -4 -6; do while ip $f rule del pref $p 2>/dev/null; do :; done; done; done
        ip route flush table 51820 2>/dev/null; ip -6 route flush table 51820 2>/dev/null; ip link del wgs0 2>/dev/null
        $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
    }
    kl_wifi() {
        printf '%s\n' "==== ClientModeManager instance: ConcreteClientModeManager{id=7 iface=wlan0 role=ROLE_CLIENT_PRIMARY} ====" "Wifi is connected to \"$1\"" "WifiInfo: SSID: \"$1\"" > "$RUN/wifi_status"
    }
    conf "$WGS_DL/wg-KL-1.conf" vpn.example.com:51820; ctl import wg-KL-1.conf >/dev/null
    conf "$WGS_DL/wg-KL-2.conf" 203.0.113.82:51820; ctl import wg-KL-2.conf >/dev/null

    # ---- B1: the tunnel comes back by itself or is switched on
    echo ok > "$KLM"; date +%s > "$STATE/fake_hs"
    : > "$KL"; ctl up wg-KL-1 >/dev/null; kl_more
    check "B1 keep: switched on: the answer is used, IPv4 through the tunnel, IPv6 blocked" "up 203.0.113.80:51820 wgs0 wgs0 blocked blocked" "$(st state) $(st endpoint) $(kl_now)"
    : > "$KL"; ctl pause 5 >/dev/null; ctl status >/dev/null
    b="$(st state) $(grep -c . "$KL") $(kl_left) $(kl_now)"
    echo $(( $(kl_mono) + 4 )) > "$STATE/pause_until"; ctl status >/dev/null
    check "B1 keep: paused, also in its last seconds: no lookup, nothing of ours left, direct" "paused 0 0 no-wgs0 wlan0 wlan0 wlan0 wlan0|paused 0 0 no-wgs0" "$b|$(st state) $(grep -c . "$KL") $(kl_left)"
    kl_mono > "$STATE/pause_until"; kl_tick
    check "B1 keep: pause over: LAN local and the lookup's own query on the network meanwhile" "wlan0 wlan0 wlan0 wlan0|wlan0" "$(kl_f 3)|$(kl_f 4)"
    if [ "${WGS_UIDS:-0}" = 1 ]; then
        check "B1 keep: pause over: Android's check and the login page on their network meanwhile" "wlan0 wlan0 wlan0 wlan0" "$(kl_f 6)"
    else
        echo "  skip Android's check and login page during the lookup (no --map-auto)"
    fi
    check "B1 keep: pause over: up on the address of the answer" "up 203.0.113.80:51820 wgs0 wgs0 blocked blocked" "$(st state) $(st endpoint) $(kl_now)"
    # no resolver answers (a hotel Wi-Fi before its login page): three lookups, up to 18 s
    ctl pause 5 >/dev/null; echo late > "$KLM"; echo $(( $(kl_mono) - 1 )) > "$STATE/pause_until"; kl_tick
    kl_rules() { "$REALIP" "$1" rule | sed -n 's/^\(50[0-9][0-9]\):.* \(lookup [0-9]*\|unreachable\).*/\1 \2/p' | sed 's/lookup //' | grep -v "^501[46]" | tr '\n' ',' | sed 's/,$//'; }
    check "B1 keep: after the failed lookup: state, blocked, no rule 5000 / 5001, the rules as ever" \
        "handshaking resolving blocked blocked blocked blocked|5010 97,5012 1028,5020 51820,5021 51820|5010 97,5012 1028,5020 unreachable,5021 unreachable" "$(st state) $(st reason) $(kl_now)|$(kl_rules -4)|$(kl_rules -6)"
    # the next round, the capture rules in from before
    kl_tick
    check "B1 keep: the next lookups, capture rules set: they reach every resolver on the network, apps blocked, LAN local" \
        "1.1.1.1 1.0.0.1 8.8.8.8|blocked blocked blocked blocked|wlan0 wlan0 wlan0 wlan0|wlan0" "$(cut -d'|' -f1 "$KL" | head -n 3 | tr '\n' ' ' | sed 's/ $//')|$(kl_f 2)|$(kl_f 3)|$(kl_f 4)"
    # what the module noted about its rules is lost, and a rule with it
    rm -f "$STATE/rules.want" "$STATE/rules.key" "$STATE/rules.sig"; ip rule del pref 5020; ctl status >/dev/null
    check "B1 keep: noted rules lost while the name is not found: blocked again after the tick" "resolving blocked blocked blocked blocked" "$(st reason) $(kl_now)"
    echo 2nd > "$KLM"; ctl status >/dev/null
    check "B1 keep: a late answer of the second resolver is used" "up 203.0.113.80:51820 wgs0 wgs0 blocked blocked" "$(st state) $(st endpoint) $(kl_now)"
    echo ok > "$KLM"
    # a trusted Wi-Fi is left
    kl_wifi "Home Net"; : > "$KL"; ctl trust add 'Home Net' >/dev/null
    check "B1 keep: trusted Wi-Fi: no lookup, nothing of ours left" "trusted_wifi 0 0 no-wgs0" "$(st reason) $(grep -c . "$KL") $(kl_left)"
    kl_wifi "Other Net"; kl_tick
    ctl trust del 'Home Net' >/dev/null; rm -f "$RUN/wifi_status"
    # a VPN app disconnects
    : > "$KL"; WGS_IP="$FAKES/kl-ipvpn" ctl status >/dev/null
    check "B1 keep: VPN app connected: no lookup, nothing of ours left" "android_vpn 0 0 no-wgs0" "$(st reason) $(grep -c . "$KL") $(kl_left)"
    kl_tick
    # mobile data kept up next to the Wi-Fi: what is bound to it (Google's push) is held too
    ip link add klm0 type veth peer name klm0p; ip link set klm0p up; ip link set klm0 up
    ip addr add 10.65.0.2/24 dev klm0; ip -6 addr add 2001:db8:2::2/64 dev klm0 nodad
    ip route add 10.65.0.0/24 dev klm0 table 1031; ip route add default via 10.65.0.1 dev klm0 table 1031; ip -6 route add default dev klm0 table 1031
    cp "$WGS_RT_TABLES" "$RUN/kl.rt"; echo "1031 klm0" >> "$WGS_RT_TABLES"
    cp "$RUN/networks" "$RUN/kl.nets"; echo "103 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" >> "$RUN/networks"
    for f in -4 -6; do ip $f rule add pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1031; done
    cat > "$FAKES/kl-mob" <<EOF
#!/bin/sh
for a in 198.51.100.7 2001:db8:f::7; do case "\$("$REALIP" route get \$a mark 0x10067 2>&1 | head -n 1)" in *"dev klm0"*) printf 'klm0 ' ;; *"dev wgs0"*) printf 'wgs0 ' ;; *) printf 'blocked ' ;; esac; done
EOF
    cat > "$FAKES/kl-bbmob" <<EOF
#!/bin/sh
[ "\$1" = nslookup ] && echo "\$("$FAKES/kl-mob")" >> "$RUN/kl.mob"
[ "\$1" = timeout ] && { shift 2; exec "\$@"; }
exec "$FAKES/kl-bb" "\$@"
EOF
    chmod 755 "$FAKES/kl-mob" "$FAKES/kl-bbmob"
    ctl pause 5 >/dev/null; b=$("$FAKES/kl-mob"); : > "$RUN/kl.mob"
    kl_mono > "$STATE/pause_until"; WGS_BB="$FAKES/kl-bbmob" kl_tick
    for f in -4 -6; do ip $f rule del pref 16000 fwmark 0x10067/0x1ffff; done
    ip link del klm0; cat "$RUN/kl.rt" > "$WGS_RT_TABLES"; cat "$RUN/kl.nets" > "$RUN/networks"
    ctl status >/dev/null
    # a restart while on, the network there at the first tick
    kl_reboot
    b="$([ -f "$STATE/loaded" ] && echo loaded || echo not-loaded) $(kl_now)"
    kl_tick
    check "B1 keep: restart: unbound traffic held before the first tick and during the lookup" "blocked blocked|0" "$(echo "$b" | cut -d' ' -f2,4)|$(cut -d'|' -f2 "$KL" | awk '$1 == "wlan0" || $3 == "wlan0"' | grep -c .)"
    # from a tunnel with an address to the host-name one: the rules stay
    ctl up wg-KL-2 >/dev/null; : > "$KL"; ctl up wg-KL-1 >/dev/null; kl_more
    check "B1 keep: switched over from another tunnel: no direct way out during the lookup" "looked-up 0 up" "$(kl_leaks) $(st state)"
    # no default network: nothing to ask
    ctl down >/dev/null
    check "B1 keep: off: nothing of ours left" "off 0 no-wgs0" "$(st state) $(kl_left)"
    ip rule del pref 31000; ip rule del pref 16000; : > "$KL"; ctl up wg-KL-1 >/dev/null
    b="$(st state) $(st reason) $(grep -c . "$KL") $(route_of)"
    ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    kl_tick
    check "B1 keep: no default network: no lookup, blocked; the network comes: looked up, up" "handshaking no_network 0 blocked|looked-up up" "$b|$(kl_leaks | cut -d' ' -f1) $(st state)"
    # kill switch off: direct meanwhile, as the user chose
    ctl set killswitch 0 >/dev/null; ctl pause 5 >/dev/null
    echo none > "$KLM"; kl_mono > "$STATE/pause_until"; kl_tick; ctl status >/dev/null
    check "B1 keep: kill switch off: direct during the lookups and after a failed one, no capture rule" "wlan0 wlan0 wlan0 wlan0|0|wlan0|resolving wlan0 wlan0 wlan0 wlan0" "$(kl_f 2)|$(kl_f 5)|$(kl_f 4)|$(st reason) $(kl_now)"
    # the kill switch is switched on while the name is still not found: rules of ours are there, but none that captures
    : > "$KL"; ctl set killswitch 1 >/dev/null; kl_more
    ctl down >/dev/null; ctl set killswitch 1 >/dev/null; echo ok > "$KLM"

    # what wg is given, and when: the module's real path (no fake link), an ip
    # that makes "type wireguard" a veth and a wg that notes setconf
    KLS="$RUN/kl.steps"; rm -f "$KLS"
    cat > "$FAKES/kl-ipwg" <<EOF
#!/bin/sh
c=\$("$REALIP" rule | grep -c '^502[0-2]:'); [ "\$c" = 0 ] || c=capture
case "\$*" in
    "link add wgs0 "*) echo "link \$c" ;; *"rule add pref 5000 "*) echo "5000 \$c" ;;
    "addr flush dev wgs0") echo "addr \$c" ;; "link set wgs0 mtu "*" up") echo "up \$c" ;;
esac >> "$KLS"
for x do shift; case "\$x" in wireguard) x=veth ;; esac; set -- "\$@" "\$x"; done
exec "$REALIP" "\$@"
EOF
    cat > "$FAKES/kl-wg" <<EOF
#!/bin/sh
case "\$1 \$3" in
    "setconf "*) echo "setconf \$(sed -n 's/^Endpoint *= *//p' "\$3") 5000:\$("$REALIP" rule | sed -n 's/^5000:.* to \([0-9.]*\) .*/\1/p')" >> "$KLS" ;;
    *" latest-handshakes") echo "BBBB	\$(date +%s)" ;;
esac
EOF
    chmod 755 "$FAKES/kl-ipwg" "$FAKES/kl-wg"
    kl_real() { ( unset WGS_LINKTYPE; WGS_IP="$FAKES/kl-ipwg" WGS_WG="$FAKES/kl-wg" WGS_DUMPSYS="$FAKES/kl-dumpsys" ctl "$@" >/dev/null 2>&1 ); }
    kl_real up wg-KL-1; kl_real status
    check "B1 keep: host name: wg is given the looked-up address, its rule 5000 is there before, one setconf" "setconf 203.0.113.80:51820 5000:203.0.113.80 up" "$(grep '^setconf' "$KLS") $(st state)"
    kl_real pause 5; kl_mono > "$STATE/pause_until"; rm -f "$KLS"; kl_real status; kl_real status
    check "B1 keep: host name, pause over: the same" "setconf 203.0.113.80:51820 5000:203.0.113.80 up" "$(grep '^setconf' "$KLS") $(st state)"
    kl_real up wg-KL-2; kl_real pause 5; kl_mono > "$STATE/pause_until"; rm -f "$KLS"; : > "$KL"; kl_real status
    check "B1 keep: a server given as address, pause over: the steps in their order, capture after them, no lookup" \
        "link 0,5000 0,setconf 203.0.113.82:51820 5000:203.0.113.82,addr 0,up 0|0|up wgs0 wgs0 blocked blocked" "$(sed '/^up/q' "$KLS" | tr '\n' ',' | sed 's/,$//')|$(grep -c . "$KL")|$(st state) $(kl_now)"
    check "B1 keep: a server given as address: the rules as ever" "5000 1028,5010 97,5012 1028,5020 51820,5021 51820|5010 97,5012 1028,5020 unreachable,5021 unreachable" "$(kl_rules -4)|$(kl_rules -6)"
    : > "$RUN/kl.dumps"; kl_real status; kl_real status
    b=$(grep -c . "$RUN/kl.dumps"); kl_real up wg-KL-1; kl_real status; : > "$RUN/kl.dumps"; kl_real status; kl_real status
    check "B1 keep: next ticks (address, host name): dumpsys not called" "0 0" "$b $(grep -c . "$RUN/kl.dumps")"
    kl_real down

    # ---- B2: an app's DNS while the lookup's rule 5001 is there
    # a rule 5001 left by a killed lookup goes with pause and off too
    for n in pause down; do
        ctl up wg-KL-2 >/dev/null
        for a in 1.1.1.1 8.8.8.8; do ip rule add pref 5001 iif lo to $a/32 uidrange 0-0 lookup 1028; done
        if [ "$n" = pause ]; then ctl pause 5 >/dev/null; else ctl down >/dev/null; fi
        check "B2 keep: rules 5001 left by killed lookups are gone after $n" "0 no-wgs0" "$(kl_left)"
    done
    # the module's own lookup and an app's query to the resolver's own address, by what ip knows
    for v in all nodport nouid neither; do
        printf '#!/bin/sh\ncase "%s $*" in "nodport "*" dport "*|"neither "*" dport "*|"nouid "*"5001"*" uidrange "*|"neither "*"5001"*" uidrange "*) exit 255 ;; esac\nexec "%s" "$@"\n' "$v" "$REALIP" > "$FAKES/kl-ip"; chmod 755 "$FAKES/kl-ip"
        ctl up wg-KL-1 >/dev/null; date +%s > "$STATE/fake_hs"; ctl status >/dev/null
        echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"; echo 0 > "$STATE/resolved_at"; : > "$KL"
        WGS_IP="$FAKES/kl-ip" ctl status >/dev/null
        check "B2 keep: tunnel dead, ip knows $v: the lookup's own query on the network, no rule 5001 afterwards" "wlan0 0" "$(kl_f 4) $(ip rule | grep -c '^5001:')"
        case "$v" in all|nodport)
            if [ "${WGS_UIDS:-0}" = 1 ]; then check "B2 keep: ip knows $v: an app's own query to the resolver's address does not leave on the network" "looked-up 0" "$(kl_leaks | cut -d' ' -f1) $(kl_f 7 | grep -c wlan0)"
            else echo "  skip an app's own query to the resolver, ip knows $v (no --map-auto)"; fi ;;
        esac
        date +%s > "$STATE/fake_hs"; ctl down >/dev/null
    done
    KLI=$(command -v iptables 2>/dev/null); KLIS=$(command -v iptables-save 2>/dev/null)
    if [ -z "$KLI" ] || [ -z "$KLIS" ] || ! command -v python3 >/dev/null || ! "$KLI" -w -t nat -L -n >/dev/null 2>&1 || ! "$KLI" -w -t mangle -A POSTROUTING -o wlan0 -p udp --dport 53 -m comment --comment wgs-kl 2>/dev/null; then
        echo "  skip app DNS during the lookup (no usable iptables nat/mangle or python3 in the namespace)"
    else
        # an app's query as netd sends it: marked with its network, to that
        # network's resolver. The module's redirect sends it to the tunnel's
        # DNS and the kernel routes it again, then without the socket's uid =
        # as uid 0 (ip_route_me_harder), so "uidrange 0-0" matches on the phone
        cat > "$FAKES/kl-appdns" <<'EOF'
#!/bin/sh
exec python3 -I -c 'import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_MARK", 36), 0x10064)
try:
    s.sendto(b"q", ("198.51.100.53", 53))
except OSError:
    pass'
EOF
        # that uid 0 is the kernel's, not this namespace's: rule 5001 goes in
        # without "uidrange 0-0" here, which for this packet is what the phone
        # does. KL_NODPORT=1: an ip without "dport", as Android's
        cat > "$FAKES/kl-ip5001" <<EOF
#!/bin/bash
case " \$* " in *" rule "*" 5001 "*)
    [ "\${KL_NODPORT:-}" = 1 ] && case " \$* " in *" dport "*) exit 255 ;; esac
    a=" \$* "; set -- \${a/ uidrange 0-0 / } ;;
esac
exec "$REALIP" "\$@"
EOF
        chmod 755 "$FAKES/kl-appdns" "$FAKES/kl-ip5001"
        kl_out() { "$KLI" -w -t mangle -L POSTROUTING -v -x -n | awk '/wgs-kl/ { print $1; exit }'; }
        kl_dns() { WGS_IPT=$KLI WGS_IPTS=$KLIS WGS_IP="$FAKES/kl-ip5001" ctl "$@"; }
        # packets that left on the Wi-Fi while CMD ran, an app asking during every lookup
        kl_during() { local n; n=$(kl_out); : > "$KL"; : > "$KLD"; "$@" > "$RUN/kl.out" 2>&1; rm -f "$KLD"; echo "$([ -s "$KL" ] && echo looked-up || echo no-lookup) $(( $(kl_out) - n ))"; }
        n=$(kl_out); "$FAKES/kl-appdns"
        check "B2 keep: tunnel off: an app's query leaves on the Wi-Fi (the count works)" 1 "$(( $(kl_out) - n ))"
        n=0; r1=""; r2=""; r3=""; k=0
        for a in 1.1.1.1 1.0.0.1 8.8.8.8 10.2.0.1; do
            n=$((n + 1)); conf "$WGS_DL/wg-KD-$n.conf" vpn.example.com:51820
            sed -i "s/^DNS = .*/DNS = $a/" "$WGS_DL/wg-KD-$n.conf"; ctl import "wg-KD-$n.conf" >/dev/null
            for v in 1 0; do
                case "$a $v" in "1.1.1.1 0") ;; *" 0") continue ;; esac   # one with an ip that knows dport
                echo ok > "$KLM"; date +%s > "$STATE/fake_hs"; kl_dns up "wg-KD-$n" >/dev/null; kl_dns status >/dev/null
                b=$(kl_out); "$FAKES/kl-appdns"; k=$((k + $(kl_out) - b))
                # the tunnel dies, no resolver answers: all three are asked
                echo none > "$KLM"; echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"; echo 0 > "$STATE/resolved_at"
                o=$(KL_NODPORT=$v kl_during kl_dns status)
                b=$(kl_out); "$FAKES/kl-appdns"; k=$((k + $(kl_out) - b))
                case "$a $v" in 10.*) r3="$r3$o " ;; *1) r1="$r1$o " ;; *) r2="$r2$o " ;; esac
            done
            [ "$n" = 1 ] || { kl_dns down >/dev/null; ctl remove "wg-KD-$n" >/dev/null; }
        done
        check "B2 bug: tunnel dead, DNS = 1.1.1.1 / 1.0.0.1 / 8.8.8.8, ip without dport: app queries leaving on the Wi-Fi during the lookups" "looked-up 0 looked-up 0 looked-up 0 " "$r1"
        check "B2 keep: DNS = 1.1.1.1, ip that knows dport: no app query leaves during the lookups" "looked-up 0 " "$r2"
        check "B2 keep: another DNS in the tunnel, ip without dport: no app query leaves during the lookups" "looked-up 0 " "$r3"
        check "B2 keep: before and after the lookups no app query leaves on the Wi-Fi" 0 "$k"
        # the tunnel works, the speed test looks its host-name server up
        echo ok > "$KLM"; date +%s > "$STATE/fake_hs"; kl_dns up wg-KD-1 >/dev/null; kl_dns status >/dev/null
        b="$(st state)"; o=$(KL_NODPORT=1 WGS_TEST_HS_MAX=1 kl_during kl_dns test KD)
        check "B2 bug: tunnel up, speed test: app queries leaving on the Wi-Fi during its lookup" "up looked-up 0" "$b $o"
        check "B2 keep: speed test: its lookup reached the resolver on the network and its answer is used, no rule 5001 left" "wlan0 1 0" "$(kl_f 4) $(grep -c '^r=203\.0\.113\.80|.*wg-KD-1' "$RUN/kl.out") $(ip rule | grep -c '^5001:')"
        # an app that sends its query itself: netd marks its socket with the
        # network's number alone, without the "explicitly chosen" bit 0x10000
        echo ok > "$KLM"; date +%s > "$STATE/fake_hs"; kl_dns up wg-KD-1 >/dev/null; kl_dns status >/dev/null
        sed -i 's/0x10064/0x64/' "$FAKES/kl-appdns"
        b=$(kl_out); "$FAKES/kl-appdns"; b="$(st state) $(( $(kl_out) - b ))"
        echo none > "$KLM"; echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"; echo 0 > "$STATE/resolved_at"
        o=$(KL_NODPORT=1 kl_during kl_dns status)
        sed -i 's/0x64/0x10064/' "$FAKES/kl-appdns"; echo ok > "$KLM"
        check "B2 bug: tunnel dead, an app's own DNS socket (mark without the chosen bit): queries leaving on the Wi-Fi before | during the lookups" "up 0|looked-up 0" "$b|$o"
        # the speed test looks up the server of ANOTHER tunnel (its DNS is 10.2.0.1) while the one with DNS = 1.1.1.1 runs
        echo ok > "$KLM"; date +%s > "$STATE/fake_hs"; kl_dns up wg-KD-1 >/dev/null; kl_dns status >/dev/null
        b="$(st state) $(st tunnel)"; o=$(KL_NODPORT=1 WGS_TEST_HS_MAX=1 kl_during kl_dns test KL)
        check "B2 bug: tunnel up, speed test of other tunnels: app queries leaving on the Wi-Fi during its lookup" "up wg-KD-1 looked-up 0" "$b $o"
        kl_dns down >/dev/null
        "$KLI" -w -t mangle -D POSTROUTING -o wlan0 -p udp --dport 53 -m comment --comment wgs-kl
    fi
    ctl down >/dev/null 2>&1
    rm -f "$FAKES"/kl-* "$RUN"/kl.* "$WGS_DL"/wg-K[LD]-[0-9].conf
    ip -6 rule del pref 32000 unreachable; ip -6 rule del pref 31000; ip -6 rule del pref 16000
    ip -6 route flush table 1028 2>/dev/null
    ip -6 addr del 2001:db8:1::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    export WGS_BB="${WGS_TEST_BB:-$RUN/no-busybox}"
fi

if want endpoint6; then
    echo "endpoint6: a literal IPv6 endpoint in brackets - import, rule 5000 in the IPv6 rules, switches, teardown"
    reset_state
    echo 0 > "$WGS_PROC6/all/disable_ipv6"           # the phone has IPv6
    ip -6 addr add fd11::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    # netd's IPv6 rules as for IPv4: what the module's rules do not stop goes out.
    # The network's own prefix in its table too, as netd keeps it: with rule
    # 32000 the default route can only be added back through it
    ip -6 route add fd11::/64 dev wlan0 table 1028 2>/dev/null
    ip -6 rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip -6 rule add pref 32000 unreachable
    e4() { ip rule | awk '$1 == "5000:" { for (i = 1; i < NF; i++) if ($i == "to") printf "%s ", $(i + 1) }' | sed 's/ $//'; }
    e6() { ip -6 rule | awk '$1 == "5000:" { for (i = 1; i < NF; i++) if ($i == "to") printf "%s ", $(i + 1) }' | sed 's/ $//'; }
    # ip that notes, at the moments wgs0 (or the speed test's wgt0) would send
    # its first handshake, which endpoints have a way around the tunnel
    cat > "$FAKES/ipo6" <<EOF
#!/bin/sh
ep() { { "$REALIP" rule; "$REALIP" -6 rule; } | awk -v p="\$1:" '\$1 == p { for (i = 1; i < NF; i++) if (\$i == "to") printf "%s ", \$(i + 1) }'; }
case "\$*" in
    "addr flush dev wgs0"|"link set wgs0 mtu "*" up") echo "\${1}: \$(ep 5000)" >> "\$WGS_IPLOG" ;;
    "link set wgt0 mtu "*" up") echo "test: \$(ep 4990)" >> "\$WGS_IPLOG" ;;
esac
exec "$REALIP" "\$@"
EOF
    chmod 755 "$FAKES/ipo6"
    export WGS_IPLOG="$RUN/iplog6"; rm -f "$WGS_IPLOG"
    canon() { $TSH -c '. "$WGS_MODDIR/sh/common.sh"; ipv6_canon "$1"' sh "$1"; }
    # the address as written -> as the kernel's ip lists it
    bad=""
    for a in 2001:db8::1 2001:0DB8:0000:0000:0000:0000:0000:0001 2001:db8:0:0:1:0:0:1 2001:db8:0:1:0:0:0:1 2001:db8:0:0:1:0:0:0 2001:db8:1:0:0:1:0:0 FE80::0:1 2001:db8:0:0:0:0:0:0 2001:db8:0:1:1:1:1:1 2001:0db8:85a3:0000:0000:8a2e:0370:7334 1:0:0:2:0:0:0:3 1:0:0:0:2:0:0:3 64:ff9b::c000:221 1:2:3:4:5:6:7:: 2001:DB8:4001:81B::200E; do
        ip -6 rule add pref 4999 iif lo to "$a/128" lookup 1028 2>/dev/null
        k=$(ip -6 rule | awk '$1 == "4999:" { for (i = 1; i < NF; i++) if ($i == "to") print $(i + 1) }')
        ip -6 rule del pref 4999 2>/dev/null
        [ -n "$k" ] && [ "$(canon "$a")" = "$k" ] || bad="$bad $a($(canon "$a")/$k)"
    done
    check "an IPv6 address is brought into the form ip lists it in (15 spellings)" "" "$bad"
    for ep in '[2001:db8::1%wlan0]:51820' '[2001:db8::1]' '[2001:db8::1]:0' '[2001:db8:::1]:51820' '[2001:db8::1::2]:51820' '[::1]:51820' '[::]:51820' '[::ffff:192.0.2.33]:51820' '[::ffff:c000:221]:51820' '[1:2:3:4:5:6:7:8:9]:51820' '[1:2:3:4:5:6:7]:51820' '[12345::1]:51820' '[2001:db8::g]:51820' '[203.0.113.1]:51820' '[]:51820' '[2001:db8::1:51820' '2001:db8::1:51820' '[:2001:db8::1]:51820' '[2001:db8::1:]:51820'; do
        conf "$WGS_DL/bad6.conf" "$ep"
        check "endpoint $ep refused" 0 "$(ctl import bad6.conf | kv imported)"
    done
    check "the refusal says what is wrong" 1 "$(conf "$WGS_DL/bad6.conf" '[2001:db8::1%wlan0]:51820'; ctl import bad6.conf | grep -c 'reason=Endpoint is not a usable IPv6 address')"
    conf "$WGS_DL/wg-ZZ-1.conf" '[2001:db8::1]:51820'
    conf "$WGS_DL/wg-ZZ-2.conf" '[2001:0DB8:0:0:0:0:0:1]:51820'       # the same server, written out
    conf "$WGS_DL/wg-ZZ-3.conf" '[2001:db8::3]:443'
    conf "$WGS_DL/wg-ZZ-4.conf" 203.0.113.94:51820
    out=$(ctl import wg-ZZ-1.conf)
    check "IPv6 endpoint in brackets imported" "1 1" "$(echo "$out" | kv imported) $(echo "$out" | grep -c 'endpoint=\[2001:db8::1\]:51820')"
    for n in 2 3 4; do ctl import "wg-ZZ-$n.conf" >/dev/null; done
    check "list shows the endpoint as written" 1 "$(ctl list | grep -c '^tunnel=wg-ZZ-2 endpoint=\[2001:0DB8:0:0:0:0:0:1\]:51820 ')"
    WGS_IP="$FAKES/ipo6" ctl up wg-ZZ-1 >/dev/null
    check "new link comes up with its endpoint rule, in the IPv6 rules" "link: 2001:db8::1 " "$(grep '^link' "$WGS_IPLOG" | tail -n 1)"
    check "state, endpoint in the status" "handshaking [2001:db8::1]:51820" "$(st state) $(st endpoint)"
    check "rule 5000: IPv6 only, to the endpoint, into the network's table" "2001:db8::1||1" "$(e6)|$(e4)|$(ip -6 rule | grep -c '^5000:.*to 2001:db8::1 iif lo lookup 1028')"
    check "the tunnel's own packets get out on the network, nothing else does" "wlan0 blocked" "$(ip -6 route get 2001:db8::1 2>&1 | grep -q 'dev wlan0' && echo wlan0 || echo blocked) $(ip -6 route get 2001:db8::2 2>&1 | grep -q 'dev ' && echo open || echo blocked)"
    check "IPv4 goes into the tunnel as always" wgs0 "$(route_of)"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "up" "up [2001:db8::1]:51820" "$(st state) $(st endpoint)"
    w0=$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")
    ctl status >/dev/null; ctl status >/dev/null
    check "stable: one endpoint rule, nothing repaired" "2001:db8::1 $w0" "$(e6) $(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")"
    # the same server written out in full: the rule is recognised as the kernel lists it
    rm -f "$WGS_IPLOG"
    WGS_IP="$FAKES/ipo6" ctl up wg-ZZ-2 >/dev/null
    check "address written out in full: its rule there before setconf, one rule" "addr: 2001:db8::1 |2001:db8::1" "$(grep '^addr' "$WGS_IPLOG" | tail -n 1)|$(e6)"
    check "status: the address as the kernel lists it" "[2001:db8::1]:51820" "$(st endpoint)"
    ctl status >/dev/null
    check "no warning about the rules" "$w0" "$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")"
    # IPv6 -> another IPv6 -> IPv4 -> IPv6: no rule of the old endpoint left in either family
    rm -f "$WGS_IPLOG"
    WGS_IP="$FAKES/ipo6" ctl up wg-ZZ-3 >/dev/null
    check "another IPv6 endpoint: only its rule, before setconf" "addr: 2001:db8::3 |2001:db8::3||[2001:db8::3]:443" "$(grep '^addr' "$WGS_IPLOG" | tail -n 1)|$(e6)|$(e4)|$(st endpoint)"
    rm -f "$WGS_IPLOG"
    WGS_IP="$FAKES/ipo6" ctl up wg-ZZ-4 >/dev/null
    check "IPv6 -> IPv4 endpoint: the IPv6 rule gone before setconf, the IPv4 one there" "addr: 203.0.113.94 ||203.0.113.94" "$(grep '^addr' "$WGS_IPLOG" | tail -n 1)|$(e6)|$(e4)"
    rm -f "$WGS_IPLOG"
    WGS_IP="$FAKES/ipo6" ctl up wg-ZZ-1 >/dev/null
    check "IPv4 -> IPv6 endpoint: the IPv4 rule gone before setconf, the IPv6 one there" "addr: 2001:db8::1 |2001:db8::1|" "$(grep '^addr' "$WGS_IPLOG" | tail -n 1)|$(e6)|$(e4)"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        check "rules as wanted in both families (no rules-check warning)" 0 "$(grep -c 'rules check:' "$WGS_DATA/logs/wg-shield.log")"
    else
        check "rules as wanted in both families but the uidrange rules refused here (no --map-auto)" "0 " "$(rules_warns) $(rules_lack)"
    fi
    # the failed-address list of the recovery knows the server whatever the spelling
    check "recovery: both spellings are one server address" "2001:db8::1 2001:db8::1" "$($TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"; echo "$(tun_ep_host wg-ZZ-1) $(tun_ep_host wg-ZZ-2)"')"
    # speed test: one measurement per server address, its own way out in the IPv6 rules
    rm -f "$WGS_IPLOG"
    out=$(WGS_TEST_HS_MAX=2 WGS_IP="$FAKES/ipo6" ctl test ZZ 2>&1)
    check "speed test: the active tunnel's address grouped with its other spelling" 1 "$(echo "$out" | grep -c '^r=2001:db8::1|.*|wg-ZZ-1,wg-ZZ-2|')"
    ctl down >/dev/null
    check "down: no rule of ours left in either family" "0 0" "$(ip rule | grep -c '^50[0-9][0-9]:') $(ip -6 rule | grep -c '^50[0-9][0-9]:')"
    # (with the tunnel off every address is measured on the test interface;
    # the harness tunnels share one key, which is skipped while one is on);
    # the log holds this run's links only
    rm -f "$WGS_IPLOG"
    out=$(WGS_TEST_HS_MAX=2 WGS_IP="$FAKES/ipo6" ctl test ZZ 2>&1)
    check "speed test: an IPv6 server gets rule 4990 in the IPv6 rules before its link is up" "1 1" "$(grep -c '^test: 2001:db8::3 $' "$WGS_IPLOG") $(grep -c '^test: 2001:db8::1 $' "$WGS_IPLOG")"
    check "speed test: an IPv4 server next to them as before" "1 1" "$(grep -c '^test: 203.0.113.94 $' "$WGS_IPLOG") $(echo "$out" | grep -c '^r=2001:db8::3|||wg-ZZ-3|no_handshake')"
    check "speed test: nothing of it left" "0 0 0" "$(ip rule | grep -c '^499[01]:') $(ip -6 rule | grep -c '^499[01]:') $(ip link show wgt0 >/dev/null 2>&1 && echo 1 || echo 0)"
    # the phone's IPv6 goes off: such a tunnel cannot be reached
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    ctl up wg-ZZ-1 >/dev/null
    check "IPv6 off on the phone: error with its reason, nothing set up" "error endpoint_needs_ipv6 wlan0 0 0" "$(st state) $(st reason) $(route_of) $(ip rule | grep -c '^50[0-9][0-9]:') $(ip -6 rule | grep -c '^50[0-9][0-9]:')"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"
    rm -f "$STATE/fake_hs"; ctl status >/dev/null
    check "IPv6 on again: the tunnel starts by itself" "handshaking 2001:db8::1" "$(st state) $(e6)"
    # the network loses its IPv6 default route while the tunnel is loaded
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ctl status >/dev/null
    check "network without IPv6 (tunnel loaded): error endpoint_needs_ipv6, no endpoint rule" "error endpoint_needs_ipv6 0" "$(st state) $(st reason) $(ip -6 rule | grep -c '^5000:')"
    ctl down >/dev/null
    ctl up wg-ZZ-1 >/dev/null
    check "network without IPv6 (switched on): error endpoint_needs_ipv6, no wgs0" "error endpoint_needs_ipv6 no" "$(st state) $(st reason) $(ip link show wgs0 >/dev/null 2>&1 && echo yes || echo no)"
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ctl status >/dev/null
    check "IPv6 route back: the tunnel starts by itself" "handshaking 2001:db8::1" "$(st state) $(e6)"
    ctl down >/dev/null
    check "teardown clean" "off 0 0 wlan0" "$(st state) $(ip rule | grep -c '^50[0-9][0-9]:') $(ip -6 rule | grep -c '^50[0-9][0-9]:') $(route_of)"
    # IPv4 and host-name endpoints as before
    conf "$WGS_DL/wg-ZZ-5.conf" 203.0.113.95:51820
    check "IPv4 endpoint as before" "1 1" "$(ctl import wg-ZZ-5.conf | kv imported) $(ctl list | grep -c '^tunnel=wg-ZZ-5 endpoint=203.0.113.95:51820 ')"
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 rule del pref 32000 unreachable; ip -6 rule del pref 31000; ip -6 rule del pref 16000
    ip -6 route del fd11::/64 dev wlan0 table 1028 2>/dev/null
    ip -6 addr del fd11::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    unset WGS_IPLOG
fi

if want backslash_out; then
    echo "backslash_out: text quoted from a tunnel file never becomes a line of its own (mksh's echo reads backslashes)"
    reset_state
    conf "$WGS_DL/evil.conf" 'bad\nimported=7:1'
    out=$(ctl import evil.conf 2>&1)
    check "import refused, its result lines as always" "0 1 1" "$(echo "$out" | kv imported) $(echo "$out" | grep -c '^imported=') $(echo "$out" | grep -c '^skipped=evil reason=')"
    check "the reason quotes the endpoint as written" 1 "$(echo "$out" | grep -cF "(got 'bad\\nimported=7:1')")"
    check "log: one line for it, none made of the file's text" "1 0" "$(grep -c 'import: evil skipped' "$WGS_DATA/logs/wg-shield.log") $(grep -c '^imported=' "$WGS_DATA/logs/wg-shield.log")"
    # a tunnel file edited by root afterwards (the status_backslash case): the
    # reason goes into command output and the module's description line
    conf "$WGS_DL/wg-BS-1.conf" 203.0.113.99:51820
    ctl import wg-BS-1.conf >/dev/null
    ctl up wg-BS-1 >/dev/null
    lines0=$(grep -c . "$MOD/module.prop")
    sed -i 's#^Endpoint = .*#Endpoint = x\\nupdateJson=u:1#' "$WGS_DATA/tunnels/wg-BS-1.conf"
    ctl status >/dev/null
    check "state error with the text in its reason" "error 1" "$(st state) $(st reason | grep -cF 'x\nupdateJson=u:1')"
    check "module.prop: still one description line, no line added" "$lines0 1 1" "$(grep -c . "$MOD/module.prop") $(grep -c '^description=' "$MOD/module.prop") $(grep -c '^updateJson=' "$MOD/module.prop")"
    check "module.prop: the reason in words, the file's text whole" 1 "$(grep -cxF "description=Always-on kernel WireGuard / AmneziaWG tunnel without an app, with kill switch. Status: ⚠️ Error: the tunnel file is invalid: Endpoint must be an IPv4 address, an IPv6 address in brackets or a host name (got 'x\nupdateJson=u:1') · direct connection" "$MOD/module.prop")"
    # & / | in it (what a sed replacement would read) stay as written
    sed -i 's#^Endpoint = .*#Endpoint = a\&b/c|d:51820#' "$WGS_DATA/tunnels/wg-BS-1.conf"
    ctl status >/dev/null
    check "module.prop: & / | kept, one description line" "$lines0 1" "$(grep -c . "$MOD/module.prop") $(grep -cxF "description=Always-on kernel WireGuard / AmneziaWG tunnel without an app, with kill switch. Status: ⚠️ Error: the tunnel file is invalid: Endpoint must be an IPv4 address, an IPv6 address in brackets or a host name (got 'a&b/c|d:51820') · direct connection" "$MOD/module.prop")"
    sed -i 's#^Endpoint = .*#Endpoint = x\\nupdateJson=u:1#' "$WGS_DATA/tunnels/wg-BS-1.conf"
    out=$(ctl up wg-BS-1 2>&1)
    check "up refused: one error line, nothing else" "2 1 0" "$(echo "$out" | grep -c .) $(echo "$out" | grep -c '^error=tunnel wg-BS-1 is invalid') $(echo "$out" | grep -c '^updateJson=')"
    check "list: one line for the tunnel" "1 0" "$(ctl list | grep -c '^tunnel=wg-BS-1 invalid=1') $(ctl list | grep -c '^updateJson=')"
    check "log: no line made of the file's text" 0 "$(grep -c '^updateJson=' "$WGS_DATA/logs/wg-shield.log")"
    ctl down >/dev/null
    # the manager's Action button (tunnel off: it turns the last one on, refused)
    out=$($TSH "$MOD/action.sh" 2>&1)
    check "action: the error on one line, its text whole" "2 1 0" "$(echo "$out" | grep -c .) $(echo "$out" | grep -cF "Error: tunnel wg-BS-1 is invalid: Endpoint must be an IPv4 address, an IPv6 address in brackets or a host name (got 'x\nupdateJson=u:1')") $(echo "$out" | grep -c '^updateJson=')"
fi

if want busybox_path; then
    echo "busybox_path: KernelSU, APatch and Magisk busybox are found"
    bbof() { env -u WGS_BB $TSH -c '. "$WGS_MODDIR/sh/common.sh"; echo "$BB"'; }
    rm -rf "$WGS_ADB/ksu" "$WGS_ADB/ap" "$WGS_ADB/magisk"
    mkdir -p "$WGS_ADB/magisk"; printf '#!/bin/sh\n' > "$WGS_ADB/magisk/busybox"; chmod 755 "$WGS_ADB/magisk/busybox"
    check "Magisk only" "$WGS_ADB/magisk/busybox" "$(bbof)"
    mkdir -p "$WGS_ADB/ap/bin"; cp "$WGS_ADB/magisk/busybox" "$WGS_ADB/ap/bin/busybox"
    check "APatch before Magisk" "$WGS_ADB/ap/bin/busybox" "$(bbof)"
    mkdir -p "$WGS_ADB/ksu/bin"; cp "$WGS_ADB/magisk/busybox" "$WGS_ADB/ksu/bin/busybox"
    check "KernelSU first" "$WGS_ADB/ksu/bin/busybox" "$(bbof)"
    rm -rf "$WGS_ADB/ksu" "$WGS_ADB/ap" "$WGS_ADB/magisk"
    check "none: the KernelSU path (as before)" "$WGS_ADB/ksu/bin/busybox" "$(bbof)"
fi

if want module_prop; then
    echo "module_prop: the fork's module.prop"
    reset_state
    check "updateJson: one line, the fork's update.json, nothing of upstream" "1 1 0" "$(grep -c '^updateJson=' "$REPO/module.prop") $(grep -cxF 'updateJson=https://git.digtvbg.com/ivangotoy/wg-shield-arm64/raw/branch/main/update.json' "$REPO/module.prop") $(cat "$REPO/module.prop" "$REPO/update.json" | grep -ci nikakvo)"
    check "update.json: version and versionCode as in module.prop, the fork's zip" "1 1 1" "$(grep -cF "\"version\": \"$(sed -n 's/^version=//p' "$REPO/module.prop")\"," "$REPO/update.json") $(grep -cF "\"versionCode\": $(sed -n 's/^versionCode=//p' "$REPO/module.prop")," "$REPO/update.json") $(grep -c '"zipUrl": "https://git.digtvbg.com/ivangotoy/wg-shield-arm64/releases/download/' "$REPO/update.json")"
    conf "$WGS_DL/wg-MP-1.conf" 203.0.113.90:51820
    ctl import wg-MP-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-MP-1 >/dev/null
    check "status line written into the description, the other lines kept" "1 1 1 1 1" "$(grep -c '^description=.*Status: .*Protected' "$MOD/module.prop") $(grep -c '^id=wg-shield$' "$MOD/module.prop") $(grep -c '^version=' "$MOD/module.prop") $(grep -c '^versionCode=' "$MOD/module.prop") $(grep -cxF 'updateJson=https://git.digtvbg.com/ivangotoy/wg-shield-arm64/raw/branch/main/update.json' "$MOD/module.prop")"
    ctl down >/dev/null
fi

if want wait_up; then
    echo "wait_up: up gives the first handshake a few seconds"
    reset_state
    conf "$WGS_DL/wg-WU-1.conf" 203.0.113.91:51820
    ctl import wg-WU-1.conf >/dev/null
    rm -f "$STATE/fake_hs"
    ( sleep 2; date +%s > "$STATE/fake_hs" ) & hsw=$!
    out=$(unset WGS_UP_WAIT; ctl up wg-WU-1)      # the phone default
    wait "$hsw"
    check "up returns with the handshake that came after 2 s" up "$(echo "$out" | sed -n 's/^state=//p')"
    ctl down >/dev/null
fi

if want dash_name; then
    echo "dash_name: tunnel names that start with a dash"
    reset_state
    conf "$WGS_DL/-dash.conf" 203.0.113.92:51820
    conf "$WGS_DL/-n.conf" 203.0.113.93:51820
    ctl import -dash.conf >/dev/null; ctl import -n.conf >/dev/null
    check "list: both tunnels" "2 1 1" "$(ctl list | kv count) $(ctl list | grep -c '^tunnel=-dash ') $(ctl list | grep -c '^tunnel=-n ')"
    ctl fav add -dash >/dev/null
    check "fav add: a favorite in list and poll" "1 1" "$(ctl list | grep -c '^tunnel=-dash .* fav=1$') $(ctl poll | grep -c '^t=-dash|.*|1$')"
    ctl fav del -dash >/dev/null
    check "fav del: no longer a favorite" "1 0" "$(ctl list | grep -c '^tunnel=-dash .* fav=0$') $(grep -c . "$WGS_DATA/favorites" 2>/dev/null || echo 0)"
    ctl fav add -n >/dev/null
    check "backup: both tunnels in the zip" "2 2" "$(ctl backup | kv backed_up) $(unzip -l "$WGS_BACKUP_ROOT/wg-shield-backup.zip" 2>/dev/null | grep -c '\.conf$')"
    ctl removeall >/dev/null
    out=$(ctl restore)
    check "restore: both tunnels and the favorite back" "2 1 1" "$(echo "$out" | kv imported) $(echo "$out" | kv favorites) $(ctl list | grep -c '^tunnel=-n .* fav=1$')"
    rm -f "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
fi

if want v6_address; then
    echo "v6_address: the tunnel's IPv6 address written in a long form with capitals"
    reset_state
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    conf "$WGS_DL/wg-VA-6.conf" 203.0.113.94:51820
    sed -i 's#^Address = .*#Address = 10.2.0.2/32, FD00:0:0:0::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#' "$WGS_DL/wg-VA-6.conf"
    ctl import wg-VA-6.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-VA-6 >/dev/null
    ctl status >/dev/null
    check "IPv6 through the tunnel" tunnel "$(st ipv6)"
    check "the address once on wgs0, IPv6 into the tunnel" "1 wgs0" "$(ip -6 addr show dev wgs0 | grep -c 'inet6 fd00::2/128') $(ip -6 route get 2001:db8::1 2>&1 | grep -q 'dev wgs0' && echo wgs0 || echo other)"
    ctl down >/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
fi

if want v6_prefix; then
    echo "v6_prefix: an IPv6 Address that ip refuses is ignored with a note; what ip takes stays"
    reset_state
    for na in "wg-VP-1 fd00::2/129" "wg-VP-2 fd00::3/ff" "wg-VP-3 fd00::4/64/3" "wg-VP-4 fd00:::2/64" "wg-VP-5 1:2:3:4:5:6:7:8:9/64" "wg-VP-6 12345::1/64" "wg-VP-7 ::/64" "wg-VP-8 0:0:0:0:0:0:0:0/64" "wg-VP-9 ::1/128" "wg-VP-A FF02::5/64"; do
        n=${na%% *}; a=${na#* }; conf "$WGS_DL/$n.conf" 203.0.113.97:51820
        sed -i "s#^Address = .*#Address = 10.2.0.2/32, $a#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#" "$WGS_DL/$n.conf"
        check "import $a: a note, listed without IPv6" "1 1" "$(ctl import "$n.conf" | grep -c 'notes=.*bad-IPv6-address-ignored') $(ctl list | grep -c "^tunnel=$n .*ipv6=0 ")"
    done
    for na in "wg-VQ-1 fd00::5/0" "wg-VQ-2 ::2/64" "wg-VQ-3 2001:db8:0:0:0:0:0:6/64" "wg-VQ-4 fd00::/64" "wg-VQ-5 FD00:0:0:0::7/128"; do
        n=${na%% *}; a=${na#* }; conf "$WGS_DL/$n.conf" 203.0.113.98:51820
        sed -i "s#^Address = .*#Address = 10.2.0.2/32, $a#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#" "$WGS_DL/$n.conf"
        check "import $a: no note, listed with IPv6" "0 1" "$(ctl import "$n.conf" | grep -c 'bad-IPv6-address-ignored') $(ctl list | grep -c "^tunnel=$n .*ipv6=1 ")"
    done
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    date +%s > "$STATE/fake_hs"
    ctl up wg-VP-1 >/dev/null; ctl status >/dev/null
    echo "  info: up with fd00::2/129: ipv6=$(st ipv6) fd00::2_on_wgs0=$(ip -6 -o addr show dev wgs0 2>/dev/null | grep -c 'fd00::2/')"
    ctl down >/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
fi

if want outside_names; then
    echo "outside_names: a file name with a backslash stays one line (mksh's echo)"
    reset_state
    conf "$WGS_DL/vpn\\ninjected=1.conf" 203.0.113.95:51820
    out=$(ctl files)
    check "files: the name whole on one line" "1 0" "$(echo "$out" | awk -F'|' '$1 ~ /^file=/ && $4 == "vpn\\ninjected=1.conf"' | grep -c .) $(echo "$out" | grep -c '^injected=')"
    out=$(ctl import 'gone\nerror=x.zip')
    check "import of a missing file: one error line" 1 "$(echo "$out" | grep -c '^error=')"
    rmdir "$WGS_DATA/tunnels"; : > "$WGS_DATA/tunnels"
    out=$(ctl import 'vpn\ninjected=1.conf')
    rm -f "$WGS_DATA/tunnels"; mkdir -p "$WGS_DATA/tunnels"
    check "import that cannot write: the name whole on one line, nothing added" "1 0" "$(echo "$out" | grep -cxF 'skipped=vpn\ninjected=1 reason=cannot-write') $(echo "$out" | grep -c '^injected=')"
    out=$(ctl delfile 'vpn\ninjected=1.conf')
    check "delfile: one line for the name, the file gone" "1 0 no" "$(echo "$out" | grep -c '^deleted=') $(echo "$out" | grep -c '^injected=') $([ -e "$WGS_DL/vpn\\ninjected=1.conf" ] && echo yes || echo no)"
fi

if want hand_names; then
    echo "hand_names: tunnel files placed by hand under a name import refuses are not listed"
    reset_state
    mkdir -p "$WGS_DATA/tunnels"
    conf "$WGS_DATA/tunnels/wg-HN-1.conf" 203.0.113.97:51820
    conf "$WGS_DATA/tunnels/my vpn.conf" 203.0.113.98:51820
    conf "$WGS_DATA/tunnels/a*b.conf" 203.0.113.98:51820
    conf "$WGS_DATA/tunnels/wg-01234567890123456789012345678901234567.conf" 203.0.113.98:51820
    out=$(ctl list)
    check "list: only the usable name" "1 1" "$(echo "$out" | grep -c '^tunnel=') $(echo "$out" | grep -c '^tunnel=wg-HN-1 ')"
    # the WebUI's row cache as an earlier version wrote it (its key, a refused name's row)
    mkdir -p "$STATE"
    k=$({ stat -c '%n %i %s %Y' "$WGS_DATA/tunnels"/*.conf 2>/dev/null; echo "favorites"; } | cksum)
    printf '%s\n%s\n%s\n' "$k" 't=a*b|-|-|0|0|-|0' 't=wg-HN-1|203.0.113.97:51820|10.2.0.2/32|1|0|wireguard|0' > "$STATE/tunrows"
    out=$(ctl poll)
    check "poll: only the usable name, also with an earlier version's cache" "1 1" "$(echo "$out" | grep -c '^t=') $(echo "$out" | grep -c '^t=wg-HN-1|')"
    check "the files stay" 4 "$(ls -A "$WGS_DATA/tunnels" | grep -c '\.conf$')"
fi

if want error_quiet; then
    echo "error_quiet: a tunnel in error is torn down once, not at every tick"
    reset_state
    printf '#!/bin/sh\necho "$*" >> "$WGS_IPCALLS"\nexec "%s" "$@"\n' "$REALIP" > "$FAKES/ipc"; chmod 755 "$FAKES/ipc"
    export WGS_IPCALLS="$RUN/ipcalls"
    conf "$WGS_DL/wg-EQ-1.conf" 203.0.113.96:51820
    ctl import wg-EQ-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-EQ-1 >/dev/null
    sed -i 's#^Endpoint = .*#Endpoint = 203.0.113.96#' "$WGS_DATA/tunnels/wg-EQ-1.conf"
    rm -f "$WGS_IPCALLS"
    WGS_IP="$FAKES/ipc" ctl status >/dev/null
    check "entering error: torn down (no wgs0, no rule 50xx)" "error no 0" "$(st state) $(ip link show wgs0 >/dev/null 2>&1 && echo yes || echo no) $(ip rule | grep -c '^50[0-9][0-9]:')"
    check "entering error: the teardown ran" yes "$(grep -q '^rule del pref 5020' "$WGS_IPCALLS" && echo yes || echo no)"
    rm -f "$WGS_IPCALLS"
    WGS_IP="$FAKES/ipc" ctl status >/dev/null
    check "next tick in error: no teardown again" "error 0" "$(st state) $(cat "$WGS_IPCALLS" 2>/dev/null | grep -c 'del')"
    ctl down >/dev/null
    unset WGS_IPCALLS
fi

if want umask_kept; then
    echo "umask_kept: writing a tunnel file leaves the process umask as it was"
    reset_state
    conf "$WGS_DL/wg-UM-1.conf" 203.0.113.97:51820
    ctl import wg-UM-1.conf >/dev/null
    out=$($TSH -c 'umask 022; b=$(umask)
        . "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"
        tun_import_one "$WGS_DL/wg-UM-1.conf" >/dev/null; a1=$(umask)
        tun_parse "$TUNDIR/wg-UM-1.conf"; tun_setconf "$TUNDIR/wg-UM-1.conf" "$STATE/setconf.test"; a2=$(umask)
        ST_STATE=paused; ST_REASON=user; module_desc   # a description line that differs: rewritten
        echo "$([ "$a1" = "$b" ] && echo same || echo "changed:$a1") $([ "$a2" = "$b" ] && echo same || echo "changed:$a2") $(stat -c %a "$TUNDIR/wg-UM-1.conf") $(stat -c %a "$STATE/setconf.test") $(stat -c %a "$WGS_MODDIR/module.prop")"
        rm -f "$STATE/setconf.test"')
    check "umask after import / setconf, tunnel 600, setconf 600, module.prop 644" "same same 600 600 644" "$out"
fi

if want pipe_name; then
    echo "pipe_name: a file name with \"|\" in Download is listed, imported and deleted"
    reset_state
    DL0=$WGS_DL; export WGS_DL="$RUN/dl-pipe"; mkdir -p "$WGS_DL"    # only these two files
    conf "$WGS_DL/my|vpn.conf" 203.0.113.98:51820
    conf "$WGS_DL/wg-PN-1.conf" 203.0.113.99:51820
    ctl files > "$RUN/files.out"
    check "files: the name is the last field" 1 "$(grep -cE '^file=[0-9]+\|[0-9]+\|1\|my\|vpn\.conf$' "$RUN/files.out")"
    if command -v node >/dev/null; then
        node "$REPO/tests/webui_rows.js" "$REPO/webroot/index.html" "$RUN/files.out" 'my|vpn.conf' wg-PN-1.conf > "$RUN/files.node" 2>&1
        check "WebUI parser: names whole, numbers in place" "0 2" "$(grep -c FAIL "$RUN/files.node") $(grep -c '^  ok   files:' "$RUN/files.node")"
    else
        echo "  skip node (node missing)"
    fi
    check "import by that name" 1 "$(ctl import 'my|vpn.conf' | kv imported)"
    out=$(ctl delfile 'my|vpn.conf')
    check "delfile by that name: deleted, gone" "1 no" "$(echo "$out" | grep -cxF 'deleted=my|vpn.conf') $([ -e "$WGS_DL/my|vpn.conf" ] && echo yes || echo no)"
    export WGS_DL="$DL0"
fi

if want remove_test; then
    echo "remove_test: remove waits for a running speed test, like removeall"
    reset_state
    conf "$WGS_DL/wg-RT-1.conf" 203.0.113.100:51820
    ctl import wg-RT-1.conf >/dev/null
    sleep 30 & tester=$!
    mkdir "$STATE/test.lock" && echo "$tester" > "$STATE/test.lock/pid"
    out=$(ctl remove wg-RT-1 2>&1)
    check "refused while a test runs, tunnel kept" "0 1 yes" "$(echo "$out" | sed -n 's/^ok=//p') $(echo "$out" | grep -c '^error=a speed test is running') $([ -f "$WGS_DATA/tunnels/wg-RT-1.conf" ] && echo yes || echo no)"
    kill "$tester" 2>/dev/null; wait "$tester" 2>/dev/null; rm -rf "$STATE/test.lock"
    check "removed once the test is over" "wg-RT-1 no" "$(ctl remove wg-RT-1 | sed -n 's/^removed=//p') $([ -f "$WGS_DATA/tunnels/wg-RT-1.conf" ] && echo yes || echo no)"
fi

if want fav_lock; then
    echo "fav_lock: a star is written under the watchdog's lock"
    reset_state
    conf "$WGS_DL/wg-FL-1.conf" 203.0.113.101:51820
    ctl import wg-FL-1.conf >/dev/null
    sleep 30 & holder=$!
    mkdir "$STATE/lock" && echo "$holder" > "$STATE/lock/pid"
    ctl fav add wg-FL-1 >/dev/null 2>&1 & c=$!
    sleep 2
    check "favorites untouched while the lock is held" no "$([ -f "$WGS_DATA/favorites" ] && echo yes || echo no)"
    rm -rf "$STATE/lock"; kill "$holder" 2>/dev/null; wait "$c"
    check "star written once the lock is free, lock released" "wg-FL-1 no" "$(cat "$WGS_DATA/favorites" 2>/dev/null) $([ -d "$STATE/lock" ] && echo yes || echo no)"
    ctl fav del wg-FL-1 >/dev/null
    check "star removed, lock released" "no no" "$([ -f "$WGS_DATA/favorites" ] && echo yes || echo no) $([ -d "$STATE/lock" ] && echo yes || echo no)"
fi

if want boot_leftovers; then
    echo "boot_leftovers: post-fs-data removes what killed processes left in state/"
    reset_state
    conf "$WGS_DL/wg-BL-1.conf" 203.0.113.102:51820
    ctl import wg-BL-1.conf >/dev/null
    ctl set notify 1 >/dev/null; ctl poll >/dev/null
    for f in status.tmp.11 nets.tmp.12 exempt_uids.tmp.13 heal.tmp.14 dns_srv.tmp.15 tunrows.tmp.16 \
             rules.batch.17.new rules.batch.17.4 fast.18 fast.18.6 setconf.19 testconf.20 testconf.err.20 wg.err; do
        : > "$STATE/$f"
    done
    for d in bk.21 bkv.22 restore.23 import.24; do mkdir -p "$STATE/$d"; : > "$STATE/$d/x.conf"; done
    $TSH "$MOD/post-fs-data.sh"
    check "every leftover removed" "" "$(cd "$STATE" && ls -d *.tmp.* rules.batch.* fast.* setconf.* testconf.* wg.err bk.* bkv.* restore.* import.* 2>/dev/null | tr '\n' ' ')"
    check "tunnel, settings and the poll cache kept" "yes yes yes" "$([ -f "$WGS_DATA/tunnels/wg-BL-1.conf" ] && echo yes || echo no) $([ -f "$WGS_DATA/settings.conf" ] && echo yes || echo no) $([ -f "$STATE/tunrows" ] && echo yes || echo no)"
    # temp files of writes outside state/ (an import's copy holds the private key)
    ctl fav add wg-BL-1 >/dev/null
    for f in "$WGS_DATA/tunnels/wg-BL-1.conf.tmp.31" "$WGS_DATA/settings.conf.tmp.32" "$WGS_DATA/favorites.tmp.33" \
             "$MOD/module.prop.tmp.34" "$WGS_DATA/speedtest.tmp.35"; do
        : > "$f"
    done
    $TSH "$MOD/post-fs-data.sh"
    check "temp files outside state/ removed" "" "$(ls -d "$WGS_DATA"/tunnels/*.tmp.* "$WGS_DATA"/*.tmp.* "$MOD"/*.tmp.* 2>/dev/null | tr '\n' ' ')"
    check "tunnel, settings, favorites, module.prop kept" "yes yes yes yes" "$([ -f "$WGS_DATA/tunnels/wg-BL-1.conf" ] && echo yes || echo no) $([ -f "$WGS_DATA/settings.conf" ] && echo yes || echo no) $([ -f "$WGS_DATA/favorites" ] && echo yes || echo no) $([ -f "$MOD/module.prop" ] && echo yes || echo no)"
    # a tunnel whose name looks like a temp file is a tunnel: kept
    : > "$WGS_DATA/tunnels/wg-BL.conf.tmp.7.conf"
    $TSH "$MOD/post-fs-data.sh"
    check "tunnel named like a temp file kept" yes "$([ -f "$WGS_DATA/tunnels/wg-BL.conf.tmp.7.conf" ] && echo yes || echo no)"
    rm -f "$WGS_DATA/tunnels/wg-BL.conf.tmp.7.conf"
fi

if want clear_keys; then
    echo "clear_keys: Delete and Clear all remove the copies of a private key that a stopped command left"
    reset_state
    conf "$WGS_DL/wg-CK-1.conf" 203.0.113.103:51820
    conf "$WGS_DL/wg-CK-2.conf" 203.0.113.104:51820
    ctl import wg-CK-1.conf >/dev/null; ctl import wg-CK-2.conf >/dev/null
    # a tunnel whose name looks like a temp file is a tunnel
    cp "$WGS_DATA/tunnels/wg-CK-2.conf" "$WGS_DATA/tunnels/wg-CK.conf.tmp.7.conf"
    # what import, backup, restore and a tunnel load leave when stopped midway
    ck_plant() {
        cp "$WGS_DATA/tunnels/wg-CK-2.conf" "$STATE/setconf.99901"
        for d in import.99902 bk.99903 bkv.99904 restore.99905; do mkdir -p "$STATE/$d"; cp "$WGS_DATA/tunnels/wg-CK-2.conf" "$STATE/$d/wg-CK-2.conf"; done
        cp "$WGS_DATA/tunnels/wg-CK-2.conf" "$WGS_DATA/tunnels/wg-CK-2.conf.tmp.99906"
    }
    ck_left() { find "$STATE" "$WGS_DATA/tunnels" -mindepth 1 -maxdepth 1 \( -name 'setconf.*' -o -name 'import.*' -o -name 'bk.*' -o -name 'bkv.*' -o -name 'restore.*' -o -name '*.conf.tmp.*' \) | sed "s#^$WGS_DATA/##" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'; }
    ck_plant
    ctl remove wg-CK-1 >/dev/null
    check "Delete: the key copies removed, the other tunnels kept" "tunnels/wg-CK.conf.tmp.7.conf yes" "$(ck_left) $([ -f "$WGS_DATA/tunnels/wg-CK-2.conf" ] && echo yes || echo no)"
    ck_plant
    ctl removeall >/dev/null
    check "Clear all: no key copy left" "" "$(ck_left)"
fi

if want migrate_fail; then
    echo "migrate_fail: the r3 -> r4 move of the settings keeps them when the rename fails"
    # mv that cannot rename the old settings file; every other mv works
    mkdir -p "$RUN/mvconf"
    cat > "$RUN/mvconf/mv" <<EOF
#!/bin/sh
case "\$*" in *wg-shield.conf*) exit 1 ;; esac
exec "$(command -v mv)" "\$@"
EOF
    chmod 755 "$RUN/mvconf/mv"
    newer() { grep -lx 'KILLSWITCH=0' "$WGS_DATA/settings.conf" "$WGS_ADB/wg-shield.conf" 2>/dev/null | grep -c .; }
    for c in none older; do
        reset_state; mkdir -p "$WGS_DATA/state" "$WGS_ADB"
        if [ "$c" = older ]; then
            printf '%s\n' ACTIVE= LAST= KILLSWITCH=1 > "$WGS_DATA/settings.conf"
            touch -d '@'"$(( $(date +%s) - 600 ))" "$WGS_DATA/settings.conf"
        fi
        printf '%s\n' ACTIVE= LAST=wg-MF-1 KILLSWITCH=0 > "$WGS_ADB/wg-shield.conf"
        PATH="$RUN/mvconf:$PATH" $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
        check "rename fails ($c settings in the new place): the newer settings are still there" 1 "$(newer)"
        check "rename fails ($c): the log says the settings were not moved, not 'nothing newer'" "1 0" "$(grep -c 'WARN.*wg-shield.conf could not be moved' "$WGS_DATA/logs/wg-shield.log" 2>/dev/null) $(grep -c 'nothing newer' "$WGS_DATA/logs/wg-shield.log" 2>/dev/null)"
    done
    # the rename works: the newer old file takes the new place, it is gone
    for c in none older; do
        reset_state; mkdir -p "$WGS_DATA/state" "$WGS_ADB"
        if [ "$c" = older ]; then
            printf '%s\n' ACTIVE= LAST= KILLSWITCH=1 > "$WGS_DATA/settings.conf"
            touch -d '@'"$(( $(date +%s) - 600 ))" "$WGS_DATA/settings.conf"
        fi
        printf '%s\n' ACTIVE= LAST=wg-MF-1 KILLSWITCH=0 > "$WGS_ADB/wg-shield.conf"
        $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
        check "rename works ($c settings in the new place): taken, 600, the old file gone" "0 600 no" "$(sed -n 's/^KILLSWITCH=//p' "$WGS_DATA/settings.conf") $(stat -c %a "$WGS_DATA/settings.conf") $([ -e "$WGS_ADB/wg-shield.conf" ] && echo yes || echo no)"
    done
    rm -rf "$RUN/mvconf" "$WGS_ADB/wg-shield.conf"
fi

if want device_umask; then
    echo "device_umask: started with umask 0000 (as the root manager does), files get sane modes"
    reset_state
    perm() { stat -c %a "$1" 2>/dev/null; }
    gow() { m=$(stat -c %a "$1" 2>/dev/null) && [ $(( 0$m & 022 )) = 0 ] && echo ok || echo "writable:$m"; }
    conf "$WGS_DL/wg-DU-1.conf" 203.0.113.103:51820
    ( umask 000
      ctl import wg-DU-1.conf >/dev/null
      date +%s > "$STATE/fake_hs"
      ctl up wg-DU-1 >/dev/null
      ctl status >/dev/null )
    check "a tick under umask 0000: module.prop 644" 644 "$(perm "$MOD/module.prop")"
    check "state files and the log not group/other writable" "ok ok ok ok" "$(gow "$STATE/rules.key") $(gow "$STATE/last_state") $(gow "$STATE/tunnel.info") $(gow "$WGS_DATA/logs/wg-shield.log")"
    check "status 644, tunnel 600, settings 600" "644 600 600" "$(perm "$STATE/status") $(perm "$WGS_DATA/tunnels/wg-DU-1.conf") $(perm "$WGS_DATA/settings.conf")"
    # files an older version left with 666: the next boot removes group/other write
    chmod 666 "$MOD/module.prop" "$WGS_DATA/logs/wg-shield.log" "$STATE/iftype"
    chmod 600 "$WGS_DATA/favorites" 2>/dev/null
    ( umask 000; $TSH "$MOD/post-fs-data.sh" )
    check "boot: module.prop, log, state file go-w" "644 644 ok" "$(perm "$MOD/module.prop") $(perm "$WGS_DATA/logs/wg-shield.log") $(gow "$STATE/iftype")"
    check "boot: 600 files stay 600" "600 600" "$(perm "$WGS_DATA/tunnels/wg-DU-1.conf") $(perm "$WGS_DATA/settings.conf")"
    ctl down >/dev/null
fi

if want import_long_dotname; then
    echo "import_long_dotname: a long file name starting with a dot gets a name the other commands accept"
    reset_state
    ln=.abcdefghijabcdefghijabcdefghijabcdefghij
    conf "$WGS_DL/$ln.conf" 203.0.113.105:51820
    nm=$(ctl import "$ln.conf" | sed -n 's/^imported=\([^ ]*\) .*/\1/p')
    check "imported as tunnel_ + the start of the name, 40 characters" tunnel_.abcdefghijabcdefghijabcdefghijab "$nm"
    ctl up "$nm" >/dev/null
    check "up accepts the name" handshaking "$(st state)"
    check "remove accepts the name" "$nm" "$(ctl remove "$nm" | sed -n 's/^removed=//p')"
    rm -f "$WGS_DL/$ln.conf"
fi

if want leading_zero; then
    echo "leading_zero: an Address prefix or MTU written with leading zeros is decimal (ip reads 08 / 010 as octal)"
    reset_state
    conf "$WGS_DL/wg-LZ-1.conf" 203.0.113.106:51820
    sed -i 's#^Address = .*#Address = 10.2.0.2/08, fd00::2/0128\nMTU = 01400#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#' "$WGS_DL/wg-LZ-1.conf"
    ctl import wg-LZ-1.conf >/dev/null
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    date +%s > "$STATE/fake_hs"
    ctl up wg-LZ-1 >/dev/null
    check "wgs0 has the address and the MTU" "10.2.0.2/8 1400" "$(ip -4 -o addr show dev wgs0 | awk '{ print $4; exit }') $(ip -o link show wgs0 | sed -n 's/.* mtu \([0-9]*\) .*/\1/p')"
    check "wgs0 has the IPv6 address, IPv6 through the tunnel" "1 tunnel" "$(ip -6 -o addr show dev wgs0 | grep -c ' fd00::2/128 ') $(st ipv6)"
    ctl down >/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
fi

if want pause_zero; then
    echo "pause_zero: pause minutes with leading zeros are decimal (bash / busybox ash: octal, 08 an error)"
    reset_state
    conf "$WGS_DL/wg-PZ-1.conf" 203.0.113.107:51820
    ctl import wg-PZ-1.conf >/dev/null
    ctl up wg-PZ-1 >/dev/null
    out=$(ctl pause 010 2>&1)
    check "pause 010: paused for 10 minutes" "1 paused 1" "$(echo "$out" | grep -c '^ok=1') $(st state) $([ "$(st pause_left)" -gt 540 ] 2>/dev/null && echo 1 || echo 0)"
    ctl resume >/dev/null
    out=$(ctl pause 08 2>&1)
    check "pause 08: paused for 8 minutes" "1 paused 1" "$(echo "$out" | grep -c '^ok=1') $(st state) $([ "$(st pause_left)" -gt 420 ] 2>/dev/null && echo 1 || echo 0)"
    ctl resume >/dev/null
    check "pause 0 and 00: refused (1-1440)" "1 1" "$(ctl pause 0 2>&1 | grep -c '^error=minutes must be 1-1440') $(ctl pause 00 2>&1 | grep -c '^error=minutes must be 1-1440')"
    ctl down >/dev/null
fi

if want pause_lock_wait; then
    echo "pause_lock_wait: pause minutes kept while ctl waits for a lock that has no pid yet"
    reset_state
    conf "$WGS_DL/wg-PW-1.conf" 203.0.113.109:51820
    ctl import wg-PW-1.conf >/dev/null
    ctl up wg-PW-1 >/dev/null
    # another process has just made the lock and not written its pid yet;
    # it lets go 1.5 s later
    mkdir "$STATE/lock"
    ( sleep 1.5; rm -rf "$STATE/lock" ) & c=$!
    out=$(ctl pause 5 2>&1)
    wait "$c"
    l=$(st pause_left)
    check "pause 5 after a wait for the lock: paused for 5 minutes" "1 paused 1" "$(echo "$out" | grep -c '^ok=1') $(st state) $([ "$l" -gt 240 ] 2>/dev/null && [ "$l" -le 300 ] && echo 1 || echo 0)"
    ctl resume >/dev/null
    ctl down >/dev/null
fi

if want poll_sibling_text; then
    echo "poll_sibling_text: other modules' values, a tunnel file name and the backup's date stay on their own line (mksh's echo reads backslashes)"
    reset_state
    conf "$WGS_DL/wg-ST-1.conf" 203.0.113.108:51820
    ctl import wg-ST-1.conf >/dev/null
    # a tunnel file copied into tunnels/ by hand, a backslash in its name
    cp "$WGS_DATA/tunnels/wg-ST-1.conf" "$WGS_DATA/tunnels/wg-ST\\nhijack=1.conf"
    mkdir -p "$WGS_MODULES/lan-cloak" "$WGS_ADB/lan-cloak/state" "$WGS_ADB/vpn-hotspot/state"
    printf '%s\n' 'state=on' 'wifi=a\nhijack=1' "updated=$(date +%s)" > "$WGS_ADB/lan-cloak/state/status"
    printf '%s\n' 'state=idle\nhijack=1' 'vpn_source=x\nhijack=1' > "$WGS_ADB/vpn-hotspot/state/status"
    out=$(ctl poll)
    check "poll: no line made of the text" 0 "$(echo "$out" | grep -c '^hijack=')"
    check "poll: the values whole, the hand-placed name not listed" "1 1 0" "$(echo "$out" | grep -cxF 'lancloak_wifi=a\nhijack=1') $(echo "$out" | grep -cxF 'vhs_state=idle\nhijack=1') $(echo "$out" | grep -c '^t=wg-ST\\')"
    check "list: the hand-placed name not listed, no line made of it" "1 0 0" "$(ctl list | grep -c '^tunnel=wg-ST-1 endpoint=') $(ctl list | grep -c '^tunnel=wg-ST\\') $(ctl list | grep -c '^hijack=')"
    # updated= with a leading zero: poll goes on, the age a number
    printf '%s\n' 'state=on' 'updated=08' > "$WGS_ADB/lan-cloak/state/status"
    out=$(ctl poll); rc=$?
    check "poll: updated=08 - rc 0, an age" "0 1" "$rc $(echo "$out" | grep -c '^lancloak_age=[0-9][0-9]*$')"
    # the backup zip lies in shared storage: an app can change backup-info.txt
    mkdir -p "$WGS_BACKUP_ROOT"
    python3 -I - "$WGS_BACKUP_ROOT/wg-shield-backup.zip" "$WGS_DATA/tunnels/wg-ST-1.conf" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.write(sys.argv[2], "wg-ST-1.conf")
    z.writestr("backup-info.txt", "created_epoch=1\\nhijack=1\n")
EOF
    out=$(ctl backupinfo)
    check "backupinfo: no line made of the text, a number as created" "0 1" "$(echo "$out" | grep -c '^hijack=') $(echo "$out" | grep -c '^created=[0-9][0-9]*$')"
    check "diag: the zip's time as created, as backupinfo shows it" "1 $(echo "$out" | sed -n 's/^created=//p')" "$(ctl diag | grep -c ': 1 tunnels, created [0-9][0-9]*$') $(ctl diag | sed -n 's/.*: 1 tunnels, created //p')"
    rm -rf "$WGS_MODULES/lan-cloak" "$WGS_ADB/lan-cloak" "$WGS_ADB/vpn-hotspot" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
fi

if want backup_names; then
    echo "backup_names: tunnel files placed by hand under a name a zip entry cannot carry do not stop the backup"
    reset_state
    mkdir -p "$WGS_DATA/tunnels"
    conf "$WGS_DATA/tunnels/wg-BN-1.conf" 203.0.113.111:51820
    conf "$WGS_DATA/tunnels/my vpn.conf" 203.0.113.112:51820
    conf "$WGS_DATA/tunnels/a*b.conf" 203.0.113.113:51820
    # over 40 characters: tunnel_name_ok refuses it, the zip carries it (as before)
    conf "$WGS_DATA/tunnels/wg-BN-0123456789012345678901234567890123456.conf" 203.0.113.114:51820
    out=$(ctl backup 2>&1)
    check "backup written, the two names a zip entry carries" "1 2" "$(echo "$out" | kv ok) $(echo "$out" | kv backed_up)"
    check "the zip holds exactly them" "wg-BN-0123456789012345678901234567890123456.conf wg-BN-1.conf" "$(unzip -l "$WGS_BACKUP_ROOT/wg-shield-backup.zip" 2>/dev/null | awk '$NF ~ /\.conf$/ { print $NF }' | sort | tr '\n' ' ' | sed 's/ $//')"
    check "log: the skipped files counted" 1 "$(grep -c 'backup: 2 tunnel files skipped' "$WGS_DATA/logs/wg-shield.log")"
    check "the files stay" 4 "$(find "$WGS_DATA/tunnels" -name '*.conf' | grep -c .)"
    rm -f "$WGS_DATA/tunnels/wg-BN-1.conf" "$WGS_DATA/tunnels/wg-BN-0123456789012345678901234567890123456.conf"
    check "only such names: nothing to back up, the old backup kept" "1 2" "$(ctl backup 2>&1 | grep -c '^error=no tunnels to back up') $(unzip -l "$WGS_BACKUP_ROOT/wg-shield-backup.zip" 2>/dev/null | grep -c '\.conf$')"
    rm -rf "$WGS_DATA/tunnels" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
fi

if want files_newline; then
    echo "files_newline: a Download file name with a line break adds no line to ctl.sh files"
    reset_state
    conf "$RUN/inner.conf" 203.0.113.115:51820
    python3 -I - "$WGS_DL" "$RUN/inner.conf" <<'EOF'
import os, sys, zipfile
for n in ("export.zip", "x\nok=0.zip"):
    with zipfile.ZipFile(os.path.join(sys.argv[1], n), "w") as z:
        z.write(sys.argv[2], "wg-FN-1.conf")
EOF
    out=$(ctl files)
    check "ok=1 only, the usual export listed, no line made of the name" "1 1 0" "$(echo "$out" | grep -c '^ok=') $(echo "$out" | grep -c '^file=.*|1|export\.zip$') $(echo "$out" | grep -c '^ok=0')"
    rm -f "$WGS_DL/export.zip" "$WGS_DL/x
ok=0.zip"
fi

if want import_case; then
    echo "import_case: a zip whose entries end in .CONF is imported, as ctl.sh files counts them"
    reset_state
    conf "$RUN/inner.conf" 203.0.113.116:51820
    python3 -I - "$WGS_DL/upper.zip" "$RUN/inner.conf" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.write(sys.argv[2], "wg-UC-1.CONF")
    z.write(sys.argv[2], "wg-UC-2.Conf")
EOF
    check "files: listed with two configs" 1 "$(ctl files | grep -c '^file=.*|2|upper\.zip$')"
    out=$(ctl import upper.zip 2>&1)
    check "import: both, the ending cut in any case" "2 1 1" "$(echo "$out" | kv imported) $(ctl list | grep -c '^tunnel=wg-UC-1 ') $(ctl list | grep -c '^tunnel=wg-UC-2 ')"
    rm -f "$WGS_DL/upper.zip"
fi

if want resolve_backslash; then
    echo "resolve_backslash: a backslash in nslookup's answer does not make an address of its own (mksh's echo reads backslashes)"
    reset_state
    # the answer: "\n" in the Name line, then the real address
    cat > "$FAKES/bbs" <<'EOF'
#!/bin/sh
case "$1" in
    timeout) shift 2; exec "$@" ;;
    nslookup) printf 'Server:\t\t%s\nAddress:\t%s:53\n\nName:\t%s\\nAddress: 198.51.100.66\nAddress: 203.0.113.81\n' "$3" "$3" "$2" ;;
    *) exit 127 ;;
esac
EOF
    chmod 755 "$FAKES/bbs"
    conf "$WGS_DL/wg-RB-1.conf" vpn.example.com:51820
    ctl import wg-RB-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    WGS_BB="$FAKES/bbs" ctl up wg-RB-1 >/dev/null
    check "the address of the answer's own line" "up 203.0.113.81:51820" "$(st state) $(st endpoint)"
    ctl down >/dev/null
fi

if want import_write_fail; then
    echo "import_write_fail: a tunnel copy that fails midway leaves no temp file with the key"
    reset_state
    conf "$WGS_DL/wg-WF-1.conf" 203.0.113.117:51820
    # cp -f SRC DST that writes part of the file, then fails (storage full)
    mkdir -p "$RUN/cpfail"
    cat > "$RUN/cpfail/cp" <<'EOF'
#!/bin/sh
head -c 40 "$2" > "$3"; exit 1
EOF
    chmod 755 "$RUN/cpfail/cp"
    out=$(PATH="$RUN/cpfail:$PATH" ctl import wg-WF-1.conf 2>&1)
    check "import refused: cannot-write, no temp file left in tunnels/" "0 1 0" "$(echo "$out" | kv imported) $(echo "$out" | grep -c '^skipped=wg-WF-1 reason=cannot-write') $(find "$WGS_DATA/tunnels" -name '*.tmp.*' | grep -c .)"
    rm -rf "$RUN/cpfail"
fi

if want zip_newline; then
    echo "zip_newline: a zip entry whose name holds a line break and a path makes root read no file outside the zip"
    reset_state
    if command -v python3 >/dev/null; then
        # a usable tunnel file outside the zip; the entry's name ends in its path
        conf "$RUN/outside.conf" 203.0.113.118:51820
        python3 -I - "$WGS_DL/nl.zip" "$RUN/outside.conf" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("a\n" + sys.argv[2], "not a tunnel\n")
EOF
        out=$(ctl import nl.zip 2>&1)
        check "import: the outside file not imported" "0 0" "$(echo "$out" | grep -c '^imported=outside') $(ctl list | grep -c '203\.0\.113\.118')"
        ctl removeall >/dev/null
        mkdir -p "$WGS_BACKUP_ROOT"; cp "$WGS_DL/nl.zip" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
        out=$(ctl restore 2>&1)
        check "restore: the outside file not imported" "0 0" "$(echo "$out" | grep -c '^imported=outside') $(ctl list | grep -c '203\.0\.113\.118')"
        rm -f "$WGS_DL/nl.zip" "$WGS_BACKUP_ROOT/wg-shield-backup.zip" "$RUN/outside.conf"
    else
        echo "  skip (python3 missing)"
    fi
fi

if want zip_links; then
    echo "zip_links: symlink entries in an export zip or the backup make root neither write nor import a file outside it"
    reset_state
    if command -v python3 >/dev/null; then
        # a usable tunnel file outside the zip, in a folder of its own
        LO="$RUN/linkout"; rm -rf "$LO"; mkdir -p "$LO"
        conf "$LO/outside.conf" 203.0.113.127:51820
        # one zip per shape: a link to the folder (absolute, relative) with a
        # file written through it, a .conf entry that is a link to the outside file
        for shape in abs rel file; do
            python3 -I - "$WGS_DL/link-$shape.zip" "$LO" "$shape" <<'EOF'
import sys, zipfile, stat
p, out, shape = sys.argv[1:]
def link(z, name, target):
    zi = zipfile.ZipInfo(name); zi.create_system = 3; zi.external_attr = (stat.S_IFLNK | 0o777) << 16
    z.writestr(zi, target)
with zipfile.ZipFile(p, "w") as z:
    if shape == "abs": link(z, "lnk", out); z.writestr("lnk/planted.conf", "x\n")
    if shape == "rel": link(z, "lnk", "../../../linkout"); z.writestr("lnk/planted.conf", "x\n")
    if shape == "file": link(z, "x.conf", out + "/outside.conf")
EOF
        done
        for shape in abs rel file; do ctl import "link-$shape.zip" >/dev/null 2>&1; done
        check "import: nothing written outside, the outside file not imported" "outside.conf 0" "$(find "$LO" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//') $(ctl list | grep -c '203\.0\.113\.127')"
        mkdir -p "$WGS_BACKUP_ROOT"
        for shape in abs rel file; do
            cp "$WGS_DL/link-$shape.zip" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
            ctl restore >/dev/null 2>&1
        done
        check "restore: nothing written outside, the outside file not imported" "outside.conf 0" "$(find "$LO" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//') $(ctl list | grep -c '203\.0\.113\.127')"
        rm -rf "$LO" "$WGS_DL"/link-*.zip "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
    else
        echo "  skip (python3 missing)"
    fi
fi

if want parse_glob; then
    echo "parse_glob: Address and DNS entries with glob characters are not matched against the current folder"
    reset_state
    mkdir -p "$RUN/globcwd/10.2.0.7"; : > "$RUN/globcwd/10.2.0.7/32"; : > "$RUN/globcwd/10.2.0.9"
    conf "$WGS_DL/wg-GL-1.conf" 203.0.113.119:51820
    sed -i 's#^Address = .*#Address = 10.2.0.?/32#' "$WGS_DL/wg-GL-1.conf"
    out=$(cd "$RUN/globcwd" && ctl import wg-GL-1.conf 2>&1)
    check "Address 10.2.0.?/32: refused as written" "0 1" "$(echo "$out" | kv imported) $(echo "$out" | grep -cF "reason=bad Address '10.2.0.?/32'")"
    conf "$WGS_DL/wg-GL-2.conf" 203.0.113.120:51820
    sed -i 's#^DNS = .*#DNS = 10.2.0.?, 10.2.0.1#' "$WGS_DL/wg-GL-2.conf"
    ( cd "$RUN/globcwd" && ctl import wg-GL-2.conf >/dev/null && ctl up wg-GL-2 >/dev/null )
    check "DNS 10.2.0.?: skipped, the next server used" "10.2.0.1 10.2.0.1" "$(sed -n 10p "$STATE/tunnel.info") $(sed -n 12p "$STATE/tunnel.info")"
    ctl down >/dev/null
    rm -rf "$RUN/globcwd"
fi

if want write_fail; then
    echo "write_fail: a file write whose temp file cannot be renamed leaves no temp file"
    reset_state
    conf "$WGS_DL/wg-WR-1.conf" 203.0.113.121:51820
    conf "$WGS_DL/wg-WR-2.conf" 203.0.113.122:51820
    ctl import wg-WR-1.conf >/dev/null; ctl import wg-WR-2.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-WR-1 >/dev/null
    ctl fav add wg-WR-1 >/dev/null; ctl fav add wg-WR-2 >/dev/null
    # an old VPN Hotspot: the compatibility copy of the status file is written too
    mkdir -p "$WGS_MODULES/vpn-hotspot"; printf '%s\n' id=vpn-hotspot versionCode=10 > "$WGS_MODULES/vpn-hotspot/module.prop"
    # mv that cannot rename a temp file (<file>.tmp.<pid>); every other mv works
    mkdir -p "$RUN/mvfail"
    cat > "$RUN/mvfail/mv" <<EOF
#!/bin/sh
case "\$*" in *.tmp.*) exit 1 ;; esac
exec "$(command -v mv)" "\$@"
EOF
    chmod 755 "$RUN/mvfail/mv"
    # the next tick rewrites these, and the description line changes (connecting)
    rm -f "$STATE/nets" "$STATE/exempt_uids" "$STATE/tunrows" "$STATE/fake_hs"
    out=$(PATH="$RUN/mvfail:$PATH" ctl set notify 0 2>&1)
    PATH="$RUN/mvfail:$PATH" ctl fav del wg-WR-1 >/dev/null 2>&1
    PATH="$RUN/mvfail:$PATH" ctl poll >/dev/null 2>&1
    check "set and star: refused, the setting and the stars as they were" "0 1 2" "$(echo "$out" | kv ok) $(setting NOTIFY) $(grep -c . "$WGS_DATA/favorites")"
    check "no temp file left (settings, favorites, status and its old copy, module.prop, state)" "" "$(find "$WGS_DATA" "$MOD" "$WGS_ADB" -name '*.tmp.*' 2>/dev/null | sed "s#^$RUN/##" | sort | tr '\n' ' ')"
    rm -rf "$RUN/mvfail" "$WGS_MODULES/vpn-hotspot" "$WGS_ADB/wg-shield-state"
    ctl down >/dev/null
fi

if want write_fail_tick; then
    echo "write_fail_tick: the recovery state, the DNS failover choice and the speed test results leave no temp file when their rename fails"
    reset_state
    conf "$WGS_DL/wg-WS-1.conf" 203.0.113.125:51820
    sed -i 's#^DNS = .*#DNS = 10.2.0.1, 10.2.0.9#' "$WGS_DL/wg-WS-1.conf"
    ctl import wg-WS-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-WS-1 >/dev/null
    mkdir -p "$RUN/mvfail" "$WGS_SYSNET/wgs0"
    cat > "$RUN/mvfail/mv" <<EOF
#!/bin/sh
case "\$*" in *.tmp.*) exit 1 ;; esac
exec "$(command -v mv)" "\$@"
EOF
    # busybox as the DNS check uses it: no server answers
    cat > "$RUN/mvfail/bbnoans" <<'EOF'
#!/bin/sh
case "$1" in --list) printf 'nslookup\ntimeout\n' ;; timeout) exit 143 ;; *) exit 127 ;; esac
EOF
    printf '#!/bin/sh\nexit 0\n' > "$RUN/mvfail/ping-ok"
    # one liveness check as the watchdog runs it between ticks
    cat > "$RUN/mvfail/lc.sh" <<'EOF'
. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"
settings_load; live_check
EOF
    chmod 755 "$RUN/mvfail/mv" "$RUN/mvfail/bbnoans" "$RUN/mvfail/ping-ok"
    for i in 1 2; do
        rm -f "$STATE/live_probe_at"
        PATH="$RUN/mvfail:$PATH" WGS_PING="$RUN/mvfail/ping-ok" WGS_BB="$RUN/mvfail/bbnoans" WGS_DNS_FO_EVERY=0 $TSH "$RUN/mvfail/lc.sh" >/dev/null 2>&1
    done
    echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"
    PATH="$RUN/mvfail:$PATH" ctl status >/dev/null 2>&1
    ctl down >/dev/null
    out=$(PATH="$RUN/mvfail:$PATH" WGS_TEST_HS_MAX=2 ctl test WS 2>&1)
    check "each writer reached: DNS switch (logged as not saved), recovery step, speed test result" "1 1 1" "$(grep -c 'could not save the switch to 10.2.0.9' "$WGS_DATA/logs/wg-shield.log") $(grep -c 'recovery: wg-WS-1 does not answer - restart 1' "$WGS_DATA/logs/wg-shield.log") $(echo "$out" | grep -c '^r=203.0.113.125|')"
    check "speed test: results not saved is logged" 1 "$(grep -c 'speed test: the results could not be saved' "$WGS_DATA/logs/wg-shield.log")"
    check "no temp file left (heal, dns_srv, speedtest)" "" "$(find "$WGS_DATA" -name '*.tmp.*' 2>/dev/null | sed "s#^$RUN/##" | sort | tr '\n' ' ')"
    rm -rf "$RUN/mvfail" "$WGS_SYSNET/wgs0"
fi

if want pingable_import; then
    echo "pingable_import: a tunnel imported again counts as never answered a ping"
    reset_state
    conf "$WGS_DL/wg-PI-1.conf" 203.0.113.151:51820
    ctl import wg-PI-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-PI-1 >/dev/null
    mkdir -p "$RUN/pi" "$WGS_SYSNET/wgs0"
    printf '#!/bin/sh\nexit 0\n' > "$RUN/pi/ping-ok"; chmod 755 "$RUN/pi/ping-ok"
    cat > "$RUN/pi/lc.sh" <<'EOF'
. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"
settings_load; live_check
EOF
    rm -f "$STATE/live_probe_at"; WGS_PING="$RUN/pi/ping-ok" $TSH "$RUN/pi/lc.sh" >/dev/null 2>&1
    check "the first server answered a ping" 1 "$(grep -cxF wg-PI-1 "$STATE/pingable")"
    # the same name on another server, which drops pings (handshakes and traffic work)
    conf "$WGS_DL/wg-PI-1.conf" 203.0.113.152:51820
    ctl import wg-PI-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl status >/dev/null
    for i in 1 2; do rm -f "$STATE/live_probe_at"; $TSH "$RUN/pi/lc.sh" >/dev/null 2>&1; done
    ctl status >/dev/null
    check "no ping answer from the new server: the handshake decides, state up" "up " "$(st state) $(st recover)"
    rm -rf "$RUN/pi" "$WGS_SYSNET/wgs0"
    ctl down >/dev/null
fi

if want pingable_reload; then
    echo "pingable_reload: a ping answer counts only for the tunnel load it went through"
    reset_state
    conf "$WGS_DL/wg-PR-1.conf" 203.0.113.161:51820
    ctl import wg-PR-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-PR-1 >/dev/null
    mkdir -p "$RUN/pr" "$WGS_SYSNET/wgs0"
    printf '#!/bin/sh\nexit 0\n' > "$RUN/pr/ping-ok"; chmod 755 "$RUN/pr/ping-ok"
    cat > "$RUN/pr/prl.sh" <<'EOF'
. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"
settings_load; live_check
EOF
    # prl [PING]: the watchdog's check once (default: the ping that never answers)
    prl() { rm -f "$STATE/live_probe_at"; WGS_PING="${1:-$FAKES/ping}" $TSH "$RUN/pr/prl.sh" >/dev/null 2>&1; }
    prl "$RUN/pr/ping-ok"
    check "the first server answered a ping" 1 "$(grep -cxF wg-PR-1 "$STATE/pingable")"
    # imported again on a server that drops pings; before a tick loads it,
    # the watchdog's check pings through the old load, whose server answers
    conf "$WGS_DL/wg-PR-1.conf" 203.0.113.162:51820
    ctl import wg-PR-1.conf >/dev/null
    prl "$RUN/pr/ping-ok"
    check "the old server's answer does not mark the new file" 0 "$(grep -cxF wg-PR-1 "$STATE/pingable")"
    date +%s > "$STATE/fake_hs"
    ctl status >/dev/null
    for i in 1 2; do prl; done
    ctl status >/dev/null
    check "no ping answer from the new server: the handshake decides, state up" "up " "$(st state) $(st recover)"
    # a ping under way while a tick (the WebUI's poll) loads the file
    # imported again: its answer is the load it left through
    prl "$RUN/pr/ping-ok"
    check "the loaded server's answer marks it" 1 "$(grep -cxF wg-PR-1 "$STATE/pingable")"
    conf "$RUN/pr/wg-PR-1.conf" 203.0.113.163:51820
    cat > "$RUN/pr/ping-reload" <<EOF
#!/bin/sh
WGS_PING="$FAKES/ping" $TSH "$MOD/ctl.sh" import "$RUN/pr/wg-PR-1.conf" >/dev/null 2>&1
date +%s > "$STATE/fake_hs"
WGS_PING="$FAKES/ping" $TSH "$MOD/ctl.sh" status >/dev/null 2>&1
exit 0
EOF
    chmod 755 "$RUN/pr/ping-reload"
    prl "$RUN/pr/ping-reload"
    check "loaded again during the ping: its answer marks nothing, no sign of life for the new load" "0 no" "$(grep -cxF wg-PR-1 "$STATE/pingable") $([ -f "$STATE/alive_at" ] && echo yes || echo no)"
    for i in 1 2; do prl; done
    ctl status >/dev/null
    check "no ping answer from that server either: state up" "up " "$(st state) $(st recover)"
    # no answer while the user switches to another tunnel: the missing
    # answer was the old one's, the new tunnel is not taken for dead
    conf "$WGS_DL/wg-PR-2.conf" 203.0.113.164:51820
    ctl import wg-PR-2.conf >/dev/null
    ctl down >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-PR-1 >/dev/null
    prl "$RUN/pr/ping-ok"
    check "up and answering before the switch" "up 1" "$(st state) $(grep -cxF wg-PR-1 "$STATE/pingable")"
    cat > "$RUN/pr/ping-switch" <<EOF
#!/bin/sh
date +%s > "$STATE/fake_hs"
WGS_PING="$FAKES/ping" $TSH "$MOD/ctl.sh" up wg-PR-2 >/dev/null 2>&1
exit 1
EOF
    chmod 755 "$RUN/pr/ping-switch"
    prl "$RUN/pr/ping-switch"
    ctl status >/dev/null
    check "switched during a ping that got no answer: no 'no answer' for the new tunnel" "no up wg-PR-2 " "$([ -f "$STATE/dead_at" ] && echo yes || echo no) $(st state) $(st tunnel) $(st recover)"
    rm -rf "$RUN/pr" "$WGS_SYSNET/wgs0"
    ctl down >/dev/null
fi

if want gpay_users; then
    echo "gpay_users: rule 5015 for Play services' uid in every user pm lists"
    reset_state
    # pm lists one uid per user (10*100000 + 10123 on a phone; the namespace
    # maps uids up to 65536 only, so a made-up 60123 stands for it); ping
    # names the payment server's address
    mkdir -p "$RUN/gu"
    printf '#!/bin/sh\necho "package:com.google.android.gms uid:10123,60123"\n' > "$RUN/gu/pm"
    cat > "$RUN/gu/ping" <<'EOF'
#!/bin/sh
for a; do :; done
[ "$a" = payments-pa.googleapis.com ] || exit 1
echo "PING $a (192.0.2.30) from 10.2.0.2 wgs0: 56(84) bytes of data."
exit 1
EOF
    chmod 755 "$RUN/gu/pm" "$RUN/gu/ping"
    conf "$WGS_DL/wg-GU-1.conf" 203.0.113.102:51820
    ctl import wg-GU-1.conf >/dev/null
    WGS_PM="$RUN/gu/pm" WGS_PING="$RUN/gu/ping" ctl set gpay 1 >/dev/null
    date +%s > "$STATE/fake_hs"
    WGS_PM="$RUN/gu/pm" WGS_PING="$RUN/gu/ping" ctl up wg-GU-1 >/dev/null
    check "Play services' uids of both users" "10123 60123" "$(cat "$STATE/gpay_uid")"
    check "a rule 5015 per user to the address" "1 1" "$(grep -c '5015 iif lo uidrange 10123-10123 to 192.0.2.30/32 ' "$STATE/rules.want") $(grep -c '5015 iif lo uidrange 60123-60123 to 192.0.2.30/32 ' "$STATE/rules.want")"
    if [ "${WGS_UIDS:-}" = 1 ]; then
        gu_dev() { ip route get 192.0.2.30 uid "$1" 2>&1 | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1; }
        check "the second user's Play services to the payment server: the Wi-Fi; another app: the tunnel" "wlan0 wgs0" "$(gu_dev 60123) $(gu_dev 60124)"
    else
        echo "  skip uid routes (no subuid range: unshare --map-auto failed)"
    fi
    WGS_PM="$RUN/gu/pm" WGS_PING="$RUN/gu/ping" ctl down >/dev/null
    rm -rf "$RUN/gu"
fi

if want gpay_pass; then
    echo "gpay_pass: a tick with the tunnel up makes a second rules pass only with Google Pay on"
    reset_state
    # rules_sync reads "ip -6 rule" once (rules_sig): this ip counts those reads
    mkdir -p "$RUN/gx"
    printf '#!/bin/sh\necho "package:com.google.android.gms uid:10123"\n' > "$RUN/gx/pm"
    printf '%s\n' '#!/bin/sh' 'for a; do :; done' '[ "$a" = payments-pa.googleapis.com ] || exit 1' \
        'echo "PING $a (192.0.2.40) from 10.2.0.2 wgs0: 56(84) bytes of data."' 'exit 1' > "$RUN/gx/ping"
    printf '%s\n' '#!/bin/sh' "[ \"\$*\" = '-6 rule' ] && echo x >> \"$RUN/gx/n\"" "exec \"$WGS_IP\" \"\$@\"" > "$RUN/gx/ip"
    chmod 755 "$RUN/gx/pm" "$RUN/gx/ping" "$RUN/gx/ip"
    gx() { WGS_PM="$RUN/gx/pm" WGS_PING="$RUN/gx/ping" $TSH "$MOD/ctl.sh" "$@"; }
    gxn() { : > "$RUN/gx/n"; WGS_IP="$RUN/gx/ip" gx status >/dev/null 2>&1; grep -c . "$RUN/gx/n"; }
    conf "$WGS_DL/wg-GX-1.conf" 203.0.113.103:51820
    ctl import wg-GX-1.conf >/dev/null
    # Google Pay around the tunnel is on by default in this fork: off first
    gx set gpay 0 >/dev/null
    date +%s > "$STATE/fake_hs"
    gx up wg-GX-1 >/dev/null; gxn >/dev/null
    gx_off=$(gxn)
    gx set gpay 1 >/dev/null; gxn >/dev/null
    gx_on=$(gxn)
    check "up, a steady tick: one more rules pass with Google Pay on than off" "up 1" "$(st state) $((gx_on - gx_off))"
    gx set gpay 0 >/dev/null; gx down >/dev/null
    rm -rf "$RUN/gx"
fi

if want gone_table; then
    echo "gone_table: a table name netd already dropped never stops the rules batch"
    reset_state
    conf "$WGS_DL/wg-GT-1.conf" 203.0.113.104:51820
    ctl import wg-GT-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-GT-1 >/dev/null
    gt_rules() { $TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"; '"$1"; }
    # a network that is going: its 16000 rule still named its table, rt_tables
    # no longer has the name (tbl_num gives the name back)
    gt_w=$(gt_rules 'DEF=""; T_EPIP=""; EXTRA="0x99:gonetable 0x98:1098"; GPAY_W=""; rules_want 1')
    check "rules_want: no 5013/5014 with a table name gone, 5022 kept; a numbered one complete" "0 2 2 2" "$(printf '%s\n' "$gt_w" | grep -c 'lookup gonetable') $(printf '%s\n' "$gt_w" | grep -c 'pref 5022 .*fwmark 0x99/') $(printf '%s\n' "$gt_w" | grep -c 'pref 5013 .*fwmark 0x98/0xffff lookup 1098') $(printf '%s\n' "$gt_w" | grep -c 'pref 5022 .*fwmark 0x98/')"
    # the same for a Wi-Fi's 5016 (Private DNS): a gone wlan* name gets none,
    # in rules_want and in fast_capture
    gt_w=$(gt_rules 'DEF=""; NID=""; T_EPIP=""; EXTRA="0x96:wlan9"; GPAY_W=""; rules_want 1')
    gt_rules 'fast_capture "16000:	from all fwmark 0x10095/0x1ffff iif lo lookup wlan8"'
    check "a Wi-Fi with its table name gone: no 5016 (rules_want, fast_capture), 5022 kept" "0 0 2 1" "$(printf '%s\n' "$gt_w" | grep -c 'pref 5016') $(grep -c 'pref 5016 .*fwmark 0x95/' "$STATE/rules.fast" 2>/dev/null) $(printf '%s\n' "$gt_w" | grep -c 'pref 5022 .*fwmark 0x96/') $(grep -c '^-4 rule add pref 5022 .*fwmark 0x95/' "$STATE/rules.fast" 2>/dev/null)"
    # ip_batch: a line with an unknown name first, a good one after it
    printf '%s\n' "-4 rule add pref 5013 iif lo fwmark 0x97/0xffff lookup gonetable suppress_prefixlength 0" "-4 rule add pref 5022 iif lo fwmark 0x97/0xffff lookup 51820" > "$RUN/gt.batch"
    gt_rules "ip_batch '$RUN/gt.batch'"
    check "ip_batch: the add with a gone name left out, the next line still added" "0 1" "$(ip rule | grep -c 'fwmark 0x97/0xffff lookup gonetable') $(ip rule | grep -c '^5022:.*fwmark 0x97/0xffff')"
    ip rule del pref 5022 fwmark 0x97/0xffff 2>/dev/null
    # what the phone showed: rules.want still lists a gone network with its
    # table NAME (rt_tables lost it) and its 5022; the next sync must delete it
    ip rule add pref 5022 iif lo fwmark 0x99/0xffff lookup 51820
    printf '%s\n' "-4 rule add pref 5013 iif lo fwmark 0x99/0xffff lookup gonetable suppress_prefixlength 0" "-4 rule add pref 5014 iif lo fwmark 0x99/0xffff uidrange 1073-1073 lookup gonetable" "-4 rule add pref 5022 iif lo fwmark 0x99/0xffff lookup 51820" >> "$STATE/rules.want"
    : > "$STATE/rules.dirty"
    gt_warn0=$(grep -c 'rules check' "$WGS_DATA/logs/wg-shield.log")
    ctl status >/dev/null
    check "a gone network's 5022 deleted at the next sync, no rules-check warning" "up 0 0" "$(st state) $(ip rule | grep -c 'fwmark 0x99/0xffff') $(( $(grep -c 'rules check' "$WGS_DATA/logs/wg-shield.log") - gt_warn0 ))"
    ctl down >/dev/null
    rm -f "$RUN/gt.batch"
fi

if want speedmerge; then
    echo "speedmerge: speed test results of an address keep its other tunnels; the test lock"
    reset_state
    conf "$WGS_DL/wg-SM-1.conf" 203.0.113.141:51820; conf "$WGS_DL/wg-SM-2.conf" 203.0.113.141:51820
    ctl import wg-SM-1.conf >/dev/null; ctl import wg-SM-2.conf >/dev/null; ctl fav add wg-SM-1 >/dev/null
    # an earlier test of the SM box: both tunnels on the one address
    echo "203.0.113.141|5|30|ok|$(date +%s)|wg-SM-1,wg-SM-2" > "$WGS_DATA/speedtest"
    out=$(WGS_TEST_HS_MAX=2 ctl test favorites 2>&1)
    check "test of a box with one of an address's tunnels: the new result names the other one too" "1 wg-SM-1,wg-SM-2" "$(echo "$out" | grep -c '^r=203.0.113.141|.*|wg-SM-1|') $(grep '^203.0.113.141|' "$WGS_DATA/speedtest" | cut -d'|' -f6)"
    # a results file edited by hand, without a final line break: merged as well
    printf '%s' "203.0.113.141|5|30|ok|$(date +%s)|wg-SM-1,wg-SM-2" > "$WGS_DATA/speedtest"
    WGS_TEST_HS_MAX=2 ctl test favorites >/dev/null 2>&1
    check "results file without a final line break: the new result saved, the other tunnel kept" "1 wg-SM-1,wg-SM-2" "$(grep -c . "$WGS_DATA/speedtest") $(grep '^203.0.113.141|' "$WGS_DATA/speedtest" | cut -d'|' -f6)"
    # the test lock: a folder without its pid yet is another test starting
    # (busy), one left like that for longer is taken over (QQ has no tunnels)
    mkdir -p "$STATE/test.lock"
    b=$(ctl test QQ 2>&1 | sed -n 's/^error=//p')
    touch -d @1 "$STATE/test.lock"
    check "speed test lock without a pid: busy while new, taken over when old" "a speed test is already running|no tunnels in QQ" "$b|$(ctl test QQ 2>&1 | sed -n 's/^error=//p')"
    rm -rf "$STATE/test.lock"
    reset_state
fi

if want speed_switch; then
    echo "speed_switch: a tunnel switched on during a speed test is measured as the one that is on"
    reset_state
    conf "$WGS_DL/wg-SW-1.conf" 203.0.113.171:51820; conf "$WGS_DL/wg-SW-2.conf" 203.0.113.172:51820
    ctl import wg-SW-1.conf >/dev/null; ctl import wg-SW-2.conf >/dev/null
    mkdir -p "$RUN/sw"; date +%s > "$STATE/fake_test_hs"
    # ping: through wgs0 it answers; the first one through wgt0 (wg-SW-1's
    # address) switches wg-SW-2 on meanwhile, as the WebUI or the
    # auto-switch can, and gets no answer
    cat > "$RUN/sw/ping" <<EOF
#!/bin/sh
case " \$* " in *" -I wgs0 "*) echo "rtt min/avg/max/mdev = 1.0/7.0/9.0/1.0 ms"; exit 0 ;; esac
if [ ! -f "$RUN/sw/switched" ]; then
    : > "$RUN/sw/switched"; date +%s > "$STATE/fake_hs"
    WGS_PING="$FAKES/ping" $TSH "$MOD/ctl.sh" up wg-SW-2 >/dev/null 2>&1
fi
exit 1
EOF
    chmod 755 "$RUN/sw/ping"
    out=$(WGS_PING="$RUN/sw/ping" WGS_TEST_HS_MAX=2 ctl test SW 2>&1)
    check "switched on during the test: its address measured through wgs0, not with its key on wgt0" "wg-SW-2 1 1" "$(st tunnel) $(echo "$out" | grep -c '^r=203.0.113.171|.*|wg-SW-1|no_answer$') $(echo "$out" | grep -c '^r=203.0.113.172||7|wg-SW-2|active$')"
    rm -rf "$RUN/sw" "$STATE/fake_test_hs"
    ctl down >/dev/null
fi

if want speedbusy; then
    echo "speedbusy: a host name not looked up because the watchdog's lock stayed busy is logged"
    reset_state
    conf "$WGS_DL/wg-SB-1.conf" vpn.example.com:51820
    ctl import wg-SB-1.conf >/dev/null
    sleep 60 & holder=$!
    mkdir "$STATE/lock" && echo "$holder" > "$STATE/lock/pid"
    # ctl test with its 1 s waits skipped (lock_get waits 20 x 1 s)
    out=$($TSH -c "sleep() { :; }; . \"\$WGS_MODDIR/ctl.sh\"" ctl test SB 2>&1)
    kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; rm -rf "$STATE/lock"
    check "shown as not found, the skipped lookup logged" "1 1" "$(echo "$out" | grep -c '^r=host:vpn.example.com|.*|wg-SB-1|no_address') $(grep -c 'WARN.*speed test: wg-SB-1 - the watchdog stayed busy for 20 s, vpn.example.com not looked up' "$WGS_DATA/logs/wg-shield.log")"
    reset_state
fi

if want last_line; then
    echo "last_line: settings, favorites and a backup's favorites without a final line break keep their last line"
    reset_state
    conf "$WGS_DL/wg-LL-1.conf" 203.0.113.123:51820
    conf "$WGS_DL/wg-LL-2.conf" 203.0.113.124:51820
    ctl import wg-LL-1.conf >/dev/null; ctl import wg-LL-2.conf >/dev/null
    printf 'wg-LL-1\nwg-LL-2' > "$WGS_DATA/favorites"
    check "favorites edited by hand: both starred" "1 1" "$(ctl list | grep -c '^tunnel=wg-LL-1 .* fav=1$') $(ctl list | grep -c '^tunnel=wg-LL-2 .* fav=1$')"
    printf '# WG Shield Arm64 settings - edit with ctl.sh\nACTIVE=wg-LL-1\nLAST=wg-LL-1\nKILLSWITCH=0' > "$WGS_DATA/settings.conf"
    rm -f "$STATE/fake_hs"; ctl status >/dev/null
    check "settings edited by hand: KILLSWITCH=0 on the last line counts" "0 wlan0" "$(st killswitch) $(route_of)"
    ctl down >/dev/null
    mkdir -p "$WGS_BACKUP_ROOT"
    python3 -I - "$WGS_BACKUP_ROOT/wg-shield-backup.zip" "$WGS_DATA/tunnels" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for n in ("wg-LL-1", "wg-LL-2"):
        z.write(sys.argv[2] + "/" + n + ".conf", n + ".conf")
    z.writestr("favorites.txt", "wg-LL-1\nwg-LL-2")
EOF
    ctl removeall >/dev/null
    check "restore: both favorites of the backup" 2 "$(ctl restore | kv favorites)"
    rm -f "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
fi

if want ci_step; then
    echo "ci_step: the run blocks of .forgejo/workflows/module-release.yml with stub git, curl and bash"
    # every step: no child gets a token the runner puts into each step (forgejo-runner: FORGEJO_TOKEN,
    # GITHUB_TOKEN, ACTIONS_RUNTIME_TOKEN, ACTIONS_ID_TOKEN_REQUEST_TOKEN); in the Release step the curl
    # gets none and module-ci.sh RELEASE_TOKEN alone. Real: each step's run block, cut from the workflow
    # and run as the runner runs it (bash --noprofile --norc -e -o pipefail); stubbed: git, curl and
    # bash, which record every *TOKEN* name in their environment (env -i: the caller's own variables stay out).
    SW="$RUN/release-step"; rm -rf "$SW"; mkdir -p "$SW/bin"
    SW_BASH=$(command -v bash)
    cat > "$SW/bin/git" <<'EOF'
#!/bin/sh
echo "${0##*/}=$(env | sed -n 's/^\([A-Za-z0-9_]*TOKEN[A-Za-z0-9_]*\)=.*/\1/p' | sort | tr '\n' ,)" >> "$SW_CALLS"
EOF
    cp "$SW/bin/git" "$SW/bin/curl"; cp "$SW/bin/git" "$SW/bin/bash"
    # module-ci.sh build locks the runner's file-command files only when it gets their names (and
    # GITHUB_ACTIONS to fail closed without them): the Build step must hand them on
    cat >> "$SW/bin/bash" <<'EOF'
echo "bash-cmd=$(env | sed -n -e 's/^GITHUB_ACTIONS=.*/GITHUB_ACTIONS/p' -e 's/^GITHUB_ENV=.*/GITHUB_ENV/p' -e 's/^GITHUB_PATH=.*/GITHUB_PATH/p' | sort | tr '\n' ,)" >> "$SW_CALLS"
EOF
    chmod 755 "$SW/bin/git" "$SW/bin/curl" "$SW/bin/bash"
    SW_GOT=""
    for st in Checkout Build Release; do
        awk -v n="- name: $st" 'index($0, n) { r = 1; next }
             r && !on && /^ *run: \|/ { match($0, /^ */); ind = RLENGTH + 2; on = 1; next }
             on && /^ *$/ { print ""; next }
             on { if (match($0, /^ */) && RLENGTH >= ind) { print substr($0, ind + 1); next } exit }' "$REPO/.forgejo/workflows/module-release.yml" > "$SW/$st.sh"
        SW_REL=""; [ "$st" = Release ] && SW_REL="$(printf 'fixture-%s' release_token)"
        : > "$SW/calls"
        (cd "$SW" && env -i PATH="$SW/bin:$PATH" SW_CALLS="$SW/calls" ${SW_REL:+RELEASE_TOKEN="$SW_REL"} \
            FORGEJO_TOKEN="$(printf 'fixture-%s' forgejo_token)" GITHUB_TOKEN="$(printf 'fixture-%s' github_token)" \
            ACTIONS_RUNTIME_TOKEN="$(printf 'fixture-%s' runtime_token)" ACTIONS_ID_TOKEN_REQUEST_TOKEN="$(printf 'fixture-%s' id_token)" \
            GITHUB_ACTIONS=true GITHUB_ENV="$SW/envs.txt" GITHUB_PATH="$SW/pathcmd.txt" \
            SERVER_URL=https://forge.invalid REPOSITORY=example/mod BASE_SHA=0 RUN_NUMBER=7 \
            "$SW_BASH" --noprofile --norc -e -o pipefail "$st.sh") > "$SW/$st.err" 2>&1
        SW_GOT="$SW_GOT$st: rc=$? $(tr '\n' ' ' < "$SW/calls")| "
    done
    check "release workflow: no child of the Checkout, Build or Release step gets a runner token (FORGEJO_TOKEN, GITHUB_TOKEN, ACTIONS_RUNTIME_TOKEN, ACTIONS_ID_TOKEN_REQUEST_TOKEN); the Release step's curl gets no token, module-ci.sh RELEASE_TOKEN alone; module-ci.sh build gets GITHUB_ACTIONS, GITHUB_ENV and GITHUB_PATH" "Checkout: rc=0 git= git= | Build: rc=0 bash= bash-cmd=GITHUB_ACTIONS,GITHUB_ENV,GITHUB_PATH, | Release: rc=0 curl= bash=RELEASE_TOKEN, bash-cmd=GITHUB_ACTIONS,GITHUB_ENV,GITHUB_PATH, | " "$SW_GOT"
fi

if want watchdog; then
    echo "watchdog: what it does without being told, each case in a sandbox of its own (tests/watchdog.sh)"
    mkdir -p "$RUN/wd"
    wd_cases="answer-after-failure call-recovery dns-owner dns-retry locked-start lost-router monitor-retry screen-pay wifi-validation empty-s4 large-import call-grace backup-limit mobile-route pay-deadline active-import pay-new-network"
    for c in $wd_cases; do
        ( cd "$REPO" && WD_TMP="$RUN/wd" TSH="$TSH" bash tests/watchdog.sh "$c" > "$RUN/wd/$c.out" 2>&1 < /dev/null; echo "$?" > "$RUN/wd/$c.rc" ) &
    done
    for c in sleep_handshake pay_boot pay_poll route_return; do
        ( cd "$REPO" && WD_TMP="$RUN/wd" TSH="$TSH" bash "tests/$c.sh" > "$RUN/wd/$c.out" 2>&1 < /dev/null; echo "$?" > "$RUN/wd/$c.rc" ) &
    done
    # these two build the network of this file for themselves, in a copy
    for c in pause_sleep error_pace; do
        mkdir -p "$RUN/wd/$c.d"
        tar -C "$REPO" --exclude=./tests/.run --exclude=./.git -cf - . | tar -C "$RUN/wd/$c.d" -xf -
        ( cd "$RUN/wd/$c.d" && env -u WGS_IN_NS -u WGS_UIDS -u RUN -u STATE bash "tests/$c.sh" > "$RUN/wd/$c.out" 2>&1 < /dev/null; echo "$?" > "$RUN/wd/$c.rc" ) &
    done
    wait
    wd_is() { check "$2" 0 "$(cat "$RUN/wd/$1.rc")$([ "$(cat "$RUN/wd/$1.rc")" = 0 ] || tail -n 2 "$RUN/wd/$1.out" | tr '\n' ' ')"; }
    wd_is answer-after-failure "a recovery that had given up: the first answer through the tunnel ends it at once"
    wd_is call-recovery "a call during a recovery: noticed that data is back, the recovery goes on"
    wd_is dns-owner "a tunnel without DNS=: DNSCrypt Proxy taking the DNS over is noticed"
    wd_is dns-retry "the DNS redirect was refused once: tried again without an event"
    wd_is locked-start "started while the lock is held: a new network is captured already"
    wd_is lost-router "an IPv6 server and the IPv6 router goes: noticed"
    wd_is monitor-retry "a file watcher that never works does not use up the network watch's restarts"
    wd_is screen-pay "no resetprop, checks off, the screen comes on: the Google Pay addresses are looked up"
    wd_is wifi-validation "LAN DNS through the tunnel: a Wi-Fi not checked yet stays out, whatever its domain says"
    wd_is empty-s4 "AmneziaWG: an empty S4 after a switch is the default, not the previous tunnel's"
    wd_is pause_sleep "a pause the phone slept through ends on time"
    wd_is error_pace "an error after a call: the slow pace, no pass every 2 s"
    wd_is call-grace "a long call during a recovery: the step under way has its whole time afterwards"
    wd_is backup-limit "a stored tunnel over 1 MB comes back with a restore"
    wd_is mobile-route "an IPv6 server and mobile data loses its IPv6 default route: noticed"
    wd_is pay-deadline "the Google Pay addresses are due 60 s after their last lookup, whatever pass came between"
    wd_is active-import "a tunnel named like a lock file: its new file is loaded at once"
    wd_is sleep_handshake "checks off: a handshake that ran out while the phone slept is noticed soon after"
    wd_is pay-new-network "another network with the screen off: the Google Pay addresses are looked up when it comes on"
    wd_is pay_boot "the same in the first minute after boot"
    wd_is pay_poll "no resetprop: the screen comes on, the Google Pay addresses are looked up within seconds"
    wd_is route_return "an IPv6 server: the IPv6 route goes and comes back during a recovery, which goes on"
    wd_is large-import "a .conf over 1 MB: refused by the import as well"
fi

if want ci_release; then
    echo "ci_release: the release pipeline (.forgejo/module-ci.sh) against a fake forge - stub curl, local git, made-up token"
    # first on PATH: a python3 that runs only under the caller's HOME, like a
    # version manager's shim - the cases that replace HOME must still work
    py=$(command -v python3); pyw="$RUN/ci-python"; rm -rf "$pyw"; mkdir -p "$pyw"
    [ -n "$py" ] && printf "#!/bin/sh\n[ \"\$HOME\" = \"%s\" ] || exit 126\nexec \"%s\" \"\$@\"\n" "${HOME-}" "$py" > "$pyw/python3" && chmod 755 "$pyw/python3"
    out=$(PATH="$pyw:$PATH" bash "$REPO/tests/ci_release.sh" "$REPO/.forgejo/module-ci.sh" "$RUN/ci" "$REPO" 2>&1)
    check "upload fails while a draft: the draft deleted, main untouched" "upload_fail: rc=1 delete=1 token_in_argv=0 main_moved=no" "$(echo "$out" | grep '^upload_fail: ')"
    check "publish applied, its reply lost: the release not deleted" "patch_lost: rc=52 delete=0 token_in_argv=0 main_moved=no" "$(echo "$out" | grep '^patch_lost: ')"
    check "publish refused by the forge (HTTP 409): the job fails, the draft deleted" "patch_refused: rc=22 delete=1 token_in_argv=0 main_moved=no" "$(echo "$out" | grep '^patch_refused: ')"
    check "whole run: published, update.json and module.prop on main" "ok: rc=0 delete=0 token_in_argv=0 draft=False main_moved=yes|ok_update_json: 1.0-ci3 5 https://forge.example.invalid/o/r/releases/download/v1.0-ci3/demo-v1.0-ci3.zip|ok_module_prop: version=1.0-ci3 versionCode=5 updateJson=https://forge.example.invalid/o/r/raw/branch/main/update.json" "$(echo "$out" | grep -E '^ok(_update_json|_module_prop)?: ' | tr '\n' '|' | sed 's/|$//')"
    check "whole run: no curl or git call has RELEASE_TOKEN in its environment" "ok_env: token_in_env=0" "$(echo "$out" | grep '^ok_env: ')"
    check "whole run: every forge API call and git clone / fetch / push with the token's header, the public download without it" "ok_auth: api_noauth=0 anon_auth=0 git=3 git_noauth=0" "$(echo "$out" | grep '^ok_auth: ')"
    check "release POST applied, reply lost: the draft found by its exact tag and deleted, the POST not sent again" "post_lost: rc=1 deleted=/releases/7 posts=1 token_in_argv=0" "$(echo "$out" | grep '^post_lost: ')"
    check "release POST reply lost, two drafts with that tag: none deleted" "post_lost_two: rc=1 deleted=posts=1 token_in_argv=0" "$(echo "$out" | grep '^post_lost_two: ')"
    check "release POST reply lost, the list unreadable: none deleted" "post_lost_nolist: rc=1 deleted=posts=1 token_in_argv=0" "$(echo "$out" | grep '^post_lost_nolist: ')"
    check "release POST never applied, reply lost: no draft with that tag, none deleted" "post_lost_none: rc=1 deleted=posts=1 token_in_argv=0" "$(echo "$out" | grep '^post_lost_none: ')"
    check "failure after the publish: the release never deleted, its draft state not even asked" "after_publish: rc=1 delete=0 draft_gets=0 token_in_argv=0" "$(echo "$out" | grep '^after_publish: ')"
    check "release: a .ci-out that is a link to another folder refused before any forge call" "out_link: rc=1 calls=0" "$(echo "$out" | grep '^out_link: ')"
    check "release: a src and merge.bundle the build user left are not read, the dispatched commit is published" "src_planted: rc=0 target=base draft=False" "$(echo "$out" | grep '^src_planted: ')"
    check "release after an upstream merge: named after upstream's version, versionCode from main's module.prop" "up_version: rc=0 update_json=1.1-ci3 5 version=1.1-ci3 versionCode=5" "$(echo "$out" | grep '^up_version: ')"
    check "build step: upstream-desc and desc linked by the build user: neither read nor written through the link" "links_desc: rc=0 secret=secret-example victim=victim-example desc=file desc_secret=0 other=" "$(echo "$out" | grep '^links_desc: ')"
    check "build step: .ci-out replaced by a link by the build user: refused, nothing written through it" "links_out: rc=1 secret=secret-example victim=victim-example desc=none desc_secret=0 other=module.zip" "$(echo "$out" | grep '^links_out: ')"
    check "build step: the build user runs as uid / gid 1000 without groups, its processes are killed after a passing build" "links_desc setpriv: builds=1 kills=1" "$(echo "$out" | grep '^links_desc setpriv: ')"
    check "build step: a failed build fails the job, the build user's processes still killed" "build_fail: rc=1 setpriv: builds=1 kills=1" "$(echo "$out" | grep '^build_fail: ' | cut -d' ' -f1-2) $(echo "$out" | grep '^build_fail setpriv: ' | cut -d' ' -f2-)"
    check "release: the forge refuses only the update.json push after the publish: the release kept, the job fails after 5 pushes" "json_reject: build_rc=0 release_rc=1 deleted=patches=1 main_at_base=yes update_json_main=1 pushes=5" "$(echo "$out" | grep '^json_reject: ')"
    check "release: a commit lands on main between the update.json fetch and its push: fetched again, update.json and the release notes file committed on top of it, the job passes" "push_race: build_rc=0 release_rc=0 released=1.1-ci3 6 pushes=2 main=update.json: 1.1-ci3 (versionCode 6)|foreign commit foreign_kept=yes module_prop=version=1.1-ci3 versionCode=6 notes=section changelog=raw/branch/main/RELEASE_NOTES.md files=RELEASE_NOTES.md,module.prop,update.json" "$(echo "$out" | grep '^push_race: ')"
    check "release: the update.json push lands, its reply is lost: the retry finds it on main, no second commit, the job passes" "push_lost: build_rc=0 release_rc=0 released=1.1-ci3 6 pushes=1 main=update.json: 1.1-ci3 (versionCode 6) foreign_kept=no module_prop=version=1.1-ci3 versionCode=6 notes=section changelog=raw/branch/main/RELEASE_NOTES.md files=RELEASE_NOTES.md,module.prop,update.json" "$(echo "$out" | grep '^push_lost: ')"
    check "build step, upstream has a commit main does not hold: stopped before build() runs, nothing merged, no zip" "up_new: build_rc=1 refused=1 builds=0 main_at_base=yes zip=no" "$(echo "$out" | grep '^up_new: ')"
    check "release: a newer release's update.json lands on main before this one's push: it stays, the job fails" "push_newer: build_rc=0 release_rc=1 builds=1 posts=1 update_json=1.2-ci4 60" "$(echo "$out" | grep '^push_newer: ')"
    check "release: upstream's version line is no plain version: stopped before any release is made" "up_oddver: build_rc=0 release_rc=1 builds=1 posts=0 update_json=1.0-ci2 5" "$(echo "$out" | grep '^up_oddver: ')"
    check "build step: a symlink in the tree: stopped before build() runs" "tree_link: build_rc=1 release_rc=- builds=0 posts=0 update_json=1.0-ci2 5" "$(echo "$out" | grep '^tree_link: ')"
    check "build and release, main merged upstream by hand: named after upstream's version, published at the dispatched commit, main gains only the update.json commit" "up_merged: build_rc=0 release_rc=0 released=1.1-ci3 6 target=base main_parent=base desc=1" "$(echo "$out" | grep '^up_merged: ')"
    check "build step: a token or other variable of the caller never reaches the build user, the listed ones do" "build_env: rc=0 token=0 other=0 server_url=1 home=1" "$(echo "$out" | grep '^build_env: ')"
    check "build step in a runner: build() sees the runner's file-command files owner-only; it wrote BASH_ENV and a PATH entry into them: the step fails after the build" "cmd_files: rc=1 mode_in_build=600 refused=1 builds=1 kills=1" "$(echo "$out" | grep '^cmd_files: ')"
    check "build step in a runner: build() leaves the runner's file-command files alone: the step passes" "cmd_files_ok: rc=0 mode_in_build=600 refused=0 builds=1 kills=1" "$(echo "$out" | grep '^cmd_files_ok: ')"
    check "build step in a runner without GITHUB_ENV / GITHUB_PATH: stopped before build() runs" "cmd_files_noenv: rc=1 mode_in_build= refused=1 builds=0 kills=0" "$(echo "$out" | grep '^cmd_files_noenv: ')"
    check "build step in a runner, the file-command files in a folder others can write: stopped before build() runs" "cmd_files_dir: rc=1 mode_in_build= refused=1 builds=0 kills=0" "$(echo "$out" | grep '^cmd_files_dir: ')"
    check "release, upstream moved during the run (two merge bases): stopped before any forge call" "up_moved_base: build_rc=0 bases=2 release_rc=1 calls=0 refused=1" "$(echo "$out" | grep '^up_moved_base: ')"
    check "release: versionCode above the last one, as always" "vc_ok: rc=0 posts=1 update_json_vc=6 zip_vc=6" "$(echo "$out" | grep '^vc_ok: ')"
    check "release: main's module.prop versionCode lowered below update.json: the last released + 1" "vc_lowered: rc=0 posts=1 update_json_vc=6 zip_vc=6" "$(echo "$out" | grep '^vc_lowered: ')"
    check "release: a published release names a higher versionCode than update.json (a later page, a body with CRLF line ends; drafts and bodies without the line ignored): that + 1" "vc_published: rc=0 posts=1 update_json_vc=7 zip_vc=7" "$(echo "$out" | grep '^vc_published: ')"
    check "release: no update.json on main, or one without versionCode: counted as 0" "vc_nojson: rc=0 posts=1 update_json_vc=6 zip_vc=6|vc_nokey: rc=0 posts=1 update_json_vc=6 zip_vc=6" "$(echo "$out" | grep -E '^vc_no(json|key): ' | tr '\n' '|' | sed 's/|$//')"
    check "release: update.json that is not JSON, or a versionCode that is no whole number: stopped before any release is made" "vc_badjson: rc=1 posts=0 update_json_vc=- zip_vc=|vc_badvc: rc=1 posts=0 update_json_vc=7 zip_vc=" "$(echo "$out" | grep -E '^vc_bad(json|vc): ' | tr '\n' '|' | sed 's/|$//')"
    check "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do" "xenv: rc=0 kept=1 dropped_in_child=0" "$(echo "$out" | grep '^xenv: ')"
    check "release: the published release list cannot be read: stopped before any release is made" "vc_listfail: rc=1 posts=0 update_json_vc=5 zip_vc=" "$(echo "$out" | grep '^vc_listfail: ')"
    check "release: a versionCode line in the changelog text of a published body (after its header, LF or CRLF) does not count" "vc_notes: rc=0 posts=1 update_json_vc=6 zip_vc=6" "$(echo "$out" | grep '^vc_notes: ')"
    check "release body: the changelog section after the last release, as written (backticks, \$, quotes), not the older ones or what follows ---" "notes_ok: rc=0 header_vc=6 section=yes first=yes older=no other=no chars=105" "$(echo "$out" | grep '^notes_ok: ')"
    check "release body: no section after the last release: the header alone" "notes_none: rc=0 header_vc=6 section=no first=no older=no other=no chars=0" "$(echo "$out" | grep '^notes_none: ')"
    check "update.json without RELEASE_NOTES_PATH: changelog is the whole CHANGELOG.md at the released commit, main gains update.json and module.prop" "notes_ok_feed: changelog=commit file=none commits=1 files=module.prop,update.json" "$(echo "$out" | grep '^notes_ok_feed: ')"
    check "RELEASE_NOTES_PATH: the update.json commit writes the body's section over the older notes file, update.json's changelog names that file on main" "notes_file: rc=0 header_vc=6 section=yes first=yes older=no other=no chars=105|notes_file_feed: changelog=notes file=section commits=1 files=RELEASE_NOTES.md,module.prop,update.json" "$(echo "$out" | grep -E '^notes_file(_feed)?: ' | tr '\n' '|' | sed 's/|$//')"
    check "RELEASE_NOTES_PATH, no notes file on main yet: the update.json commit adds it with the section" "notes_file_new_feed: changelog=notes file=section commits=1 files=RELEASE_NOTES.md,module.prop,update.json" "$(echo "$out" | grep '^notes_file_new_feed: ')"
    check "RELEASE_NOTES_PATH, no section after the last release: the whole CHANGELOG.md as before, the older notes file left alone" "notes_file_none: rc=0 header_vc=6 section=no first=no older=no other=no chars=0|notes_file_none_feed: changelog=commit file=old commits=1 files=module.prop,update.json" "$(echo "$out" | grep -E '^notes_file_none(_feed)?: ' | tr '\n' '|' | sed 's/|$//')"
    check "release body: a section over Linux's 128 KiB for one argument once JSON-escaped: published, cut at 60000 escaped characters" "notes_big: rc=0 section=yes cut=yes" "$(echo "$out" | grep '^notes_big: ')"
    check "release body with this repo's CHANGELOG.md: its newest fork section, nothing else" "notes_real: rc=0 header_vc=6 section=yes first=yes older=no other=no" "$(echo "$out" | grep '^notes_real: ' | sed 's/ chars=[0-9]*$//')"
    check "build step: the zip holds the module's files and THIRD_PARTY_NOTICES.md" "build: rc=0 top=LICENSE META-INF THIRD_PARTY_NOTICES.md action.sh ctl.sh customize.sh module.prop post-fs-data.sh service.sh sh system uninstall.sh webroot wg-shield.png" "$(echo "$out" | grep '^build: ')"
    rr() { echo "$out" | grep -E "^($1): " | tr '\n' '|' | sed 's/|$//'; }
    check "release: a failed run started again after a later commit was released (its tag there, its tag deleted, its update.json commit refused): stopped before any release is made" "rerun_old: first_rc=1 rc=1 posts=0 update_json=1.1-ci4 6|rerun_untagged: first_rc=1 rc=1 posts=0 update_json=1.1-ci4 6|rerun_nofeed: first_rc=1 rc=1 posts=0 update_json=1.0-ci2 5" "$(rr 'rerun_old|rerun_untagged|rerun_nofeed')"
    check "release: a failed run started again on the same commit, also with an unreleased commit after it: released" "rerun_same: first_rc=1 rc=0 posts=1 update_json=1.1-ci3 6|rerun_landed: first_rc=1 rc=0 posts=1 update_json=1.1-ci3 6" "$(rr 'rerun_same|rerun_landed')"
    check "release: a new commit that puts older file contents back: released" "rerun_restored: first_rc=1 rc=0 posts=1 update_json=1.1-ci5 7" "$(rr rerun_restored)"
    check "release: a run that waited while an older commit was released and another commit landed: released" "rerun_waiting: first_rc=0 rc=0 posts=1 update_json=1.1-ci4 7" "$(rr rerun_waiting)"
    check "release: wg and awg in the zip are the ones build.sh pins: released" "pin_ok: rc=0 posts=1 named=0" "$(rr pin_ok)"
    check "release: another wg or awg in the zip, also when the tree holds the same, or none: stopped before any release is made" "pin_wg: rc=1 posts=0 named=1|pin_awg: rc=1 posts=0 named=1|pin_tree: rc=1 posts=0 named=1|pin_absent: rc=1 posts=0 named=1" "$(rr 'pin_wg|pin_awg|pin_tree|pin_absent')"
    check "release: no build.sh, or not exactly one pin for awg in it: stopped, the check not skipped" "pin_unread: rc=1 posts=0 named=1|pin_two: rc=1 posts=0 named=1|pin_nobuild: rc=1 posts=0 named=1" "$(rr 'pin_unread|pin_two|pin_nobuild')"
    check "release: this repo's zip against this repo's build.sh: released, with one byte more in wg stopped" "pin_real: rc=0 posts=1 named=0|pin_real_bad: rc=1 posts=0 named=1" "$(rr 'pin_real|pin_real_bad')"
    # module-ci.sh prop_get under pipefail, cut from the script and run as it runs it: the first value of
    # a key with many lines (module.prop in the zip is build-user data), not a SIGPIPE exit (status 141,
    # no error line) from a reader that quits after line 1
    PGD="$RUN/ci-pipefail"; rm -rf "$PGD"; mkdir -p "$PGD"
    { printf 'id=x\nversion=v1-first\n'; awk 'BEGIN { for (i = 0; i < 40000; i++) print "version=v0-dup" }'; } > "$PGD/module.prop"
    pg_out=$(bash -c 'set -euo pipefail; eval "$(sed -n "/^prop_get() /p" "$1")"; v="$(prop_get version "$2")"; echo "v=$v"' _ "$REPO/.forgejo/module-ci.sh" "$PGD/module.prop" 2>&1); pg_rc=$?
    check "release: prop_get of a key on 40000 lines under pipefail: the first value, no SIGPIPE exit" "0:v=v1-first" "$pg_rc:$pg_out"

    check "build step: the copy of the tree holds no test run" no "$([ -e "$RUN/ci/build/tests/.run" ] && echo yes || echo no)"
fi

if want no_remote_assets; then
    echo "no_remote_assets: the WebUI files load nothing from another host"
    # remote_loads DIR - "<file>:<line>" of every file under DIR that would
    # load something from another host: an attribute (src, href, srcset,
    # action, poster, data, background, formaction) or CSS url() / @import
    # to http(s): or //host, a script load (fetch, XMLHttpRequest open,
    # WebSocket, EventSource, import, Worker, sendBeacon, .src =), and any
    # other absolute URL. Allowed: the two outside sites the page hands to
    # the phone's browser (openExt: data-ext="..." only) and the SVG
    # namespace of an inline data: image
    remote_loads() {
        find "$1" -type f | LC_ALL=C sort | while IFS= read -r f; do
            sed -e 's#data-ext="https://www\.dnsleaktest\.com/"##g; s#data-ext="https://ipleak\.net/"##g' \
                -e "s#xmlns='http://www\\.w3\\.org/2000/svg'##g" "$f" |
                grep -n -i -I -E \
                    -e '(^|[^a-z-])(src|href|srcset|action|poster|data|background|formaction)[[:space:]]*=[[:space:]]*["'"'"']?[[:space:]]*([a-z]+:)?//' \
                    -e 'url[[:space:]]*\([[:space:]]*["'"'"']?[[:space:]]*([a-z]+:)?//' \
                    -e '@import[[:space:]]+["'"'"']?[[:space:]]*([a-z]+:)?//' \
                    -e '(fetch|sendbeacon|websocket|eventsource|import|importscripts|worker)[[:space:]]*\([[:space:]]*["'"'"'`][[:space:]]*([a-z]+:)?//' \
                    -e '\.open[[:space:]]*\([[:space:]]*["'"'"'`][a-z]+["'"'"'`][[:space:]]*,[[:space:]]*["'"'"'`][[:space:]]*([a-z]+:)?//' \
                    -e '\.src[[:space:]]*=[[:space:]]*["'"'"'`][[:space:]]*([a-z]+:)?//' \
                    -e '[a-z]+://' | cut -d: -f1 | sed "s#^#${f#"$1"/}:#"
        done
    }
    # the scanner itself: one file per shape is flagged, the allowed ones are not
    RA="$RUN/remote"; rm -rf "$RA"; mkdir -p "$RA/bad" "$RA/good"
    printf '%s\n' \
        '<script src="https://cdn.example.org/x.js"></script>' \
        "<link rel=stylesheet href='//cdn.example.org/x.css'>" \
        '<img src=//cdn.example.org/x.png>' \
        '<img srcset="https://cdn.example.org/x.png 2x">' \
        '<iframe src="https://www.dnsleaktest.com/"></iframe>' \
        '<a href="https://ipleak.net/">x</a>' \
        'body { background: url(https://cdn.example.org/x.png); }' \
        "div { background: url('//cdn.example.org/x.png'); }" \
        '@import url("https://cdn.example.org/x.css");' \
        "@import '//cdn.example.org/x.css';" \
        "fetch('https://ipleak.net/');" \
        "fetch(\`//cdn.example.org/x\`);" \
        "x.open('GET', 'https://cdn.example.org/x');" \
        "new WebSocket('wss://cdn.example.org/x');" \
        "img.src = '//cdn.example.org/x.png';" \
        "const u = 'https://cdn.example.org/x'; fetch(u);" > "$RA/shapes"
    n=0; while IFS= read -r l; do n=$((n + 1)); printf '%s\n' "$l" > "$RA/bad/$n.html"; done < "$RA/shapes"
    printf '%s\n' \
        '<a class="button clip" href="#" data-ext="https://www.dnsleaktest.com/">DNS Test</a>' \
        '<a class="button clip" href="#" data-ext="https://ipleak.net/">Leak Test</a>' \
        '<a href="help.html">Help</a> <a href="#what">1</a>' \
        ".sel { background: url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg'%3E%3C/svg%3E\"); }" \
        "function goBack() { location.href = 'index.html'; }" \
        'if (!/^https:\/\/[a-z0-9.-]+\/$/i.test(url)) return;' > "$RA/good/page.html"
    check "scanner: each of the $n shapes is flagged" "$n" "$(remote_loads "$RA/bad" | cut -d: -f1 | sort -u | grep -c .)"
    check "scanner: the allowed outside sites (data-ext), the SVG namespace and local links are not" "" "$(remote_loads "$RA/good")"
    check "nothing under webroot/ loads from another host" "" "$(remote_loads "$REPO/webroot" | tr '\n' ' ')"
    rm -rf "$RA"
fi

if want rules_batch_fail; then
    echo "rules_batch_fail: a rule batch whose rename fails leaves no batch file in state/"
    reset_state
    conf "$WGS_DL/wg-RB-1.conf" 203.0.113.126:51820
    ctl import wg-RB-1.conf >/dev/null
    mkdir -p "$RUN/rbfail"
    cat > "$RUN/rbfail/mv" <<EOF
#!/bin/sh
case "\$*" in *rules.batch.*.new*) exit 1 ;; esac
exec "$(command -v mv)" "\$@"
EOF
    chmod 755 "$RUN/rbfail/mv"
    date +%s > "$STATE/fake_hs"
    PATH="$RUN/rbfail:$PATH" ctl up wg-RB-1 >/dev/null 2>&1
    check "no rules.batch file left" "" "$(find "$STATE" -name 'rules.batch.*' 2>/dev/null | sed "s#^$STATE/##" | tr '\n' ' ')"
    rm -rf "$RUN/rbfail"
    ctl down >/dev/null
fi

if want workflow_dispatch; then
    echo "workflow_dispatch: module-release.yml builds the dispatched commit when main has moved - local repos, a marker script for module-ci.sh"
    # the steps whose run text clones or calls `module-ci.sh build` run against a local bare repo
    # whose main has a commit after BASE_SHA; the fixture's .forgejo/module-ci.sh records which
    # commit's copy ran; the real pipeline is never reachable from here (run blocks read without PyYAML)
wf_dispatched() {
  _wf=$RUN/workflow
  mkdir -p "$_wf/job" "$_wf/forge/owner" "$_wf/seed/.forgejo" || return 1
  git init -q --bare "$_wf/forge/owner/repo.git" && git init -q "$_wf/seed" || return 1
  for _c in dispatched later-on-main; do
    printf '#!/bin/sh\necho "%s $*" >> "$MARKER_LOG"\n' "$_c" > "$_wf/seed/.forgejo/module-ci.sh"
    (cd "$_wf/seed" && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm "$_c") || return 1
    [ "$_c" = dispatched ] && _base=$(git -C "$_wf/seed" rev-parse HEAD)
  done
  git -C "$_wf/seed" push -q "$_wf/forge/owner/repo.git" HEAD:refs/heads/main || return 1
  python3 -I - "$REPO/.forgejo/workflows/module-release.yml" > "$_wf/steps.sh" <<'PY'
import re, sys
steps, cur = [], None
for l in open(sys.argv[1]).read().split("\n"):
    if re.match(r"^      - name:", l):
        cur = {"run": [], "in": False}; steps.append(cur); continue
    if cur is None:
        continue
    if re.match(r"^        run: \|\s*$", l):
        cur["in"] = True; continue
    m = re.match(r"^        run: (.+)$", l)
    if m:
        cur["run"].append(m.group(1)); continue
    if cur["in"]:
        if l.startswith("          ") or not l.strip():
            cur["run"].append(l[10:])
        else:
            cur["in"] = False
for st in steps:
    text = "\n".join(st["run"])
    if "git clone" in text or "module-ci.sh build" in text:
        print("(\n" + text + "\n)")
PY
  : > "$_wf/marker.log"
  (cd "$_wf/job" && env SERVER_URL="file://$_wf/forge" REPOSITORY=owner/repo BASE_SHA="$_base" \
    MARKER_LOG="$_wf/marker.log" sh "$_wf/steps.sh") > "$_wf/out.log" 2>&1 || { tail -n 2 "$_wf/out.log"; return 1; }
  [ "$(git -C "$_wf/job/src" rev-parse HEAD)" = "$_base" ] && [ "$(cat "$_wf/marker.log")" = "dispatched build src" ] \
    || { echo "     ran: $(tr '\n' ';' < "$_wf/marker.log")"; return 1; }
}
    check "workflow: checkout and build use the dispatched commit after main moved" ok "$(wf_dispatched > "$RUN/workflow.out" 2>&1 && echo ok || echo "failed: $(tr '\n' ' ' < "$RUN/workflow.out")")"
fi

if want workflow_concurrency; then
    echo "workflow_concurrency: module-release.yml queues a second release run of the repository behind the running one (one concurrency group, nothing cancelled)"
    # the forge enforces the queue; this reads the workflow as the forge does (YAML)
    out=$(python3 -I - "$REPO/.forgejo/workflows/module-release.yml" <<'PY' 2>&1
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
c = w.get("concurrency") if isinstance(w, dict) else None
g = c.get("group", "") if isinstance(c, dict) else ""
print("group=%s repo=%s cancel=%s" % ("yes" if isinstance(g, str) and g else "no",
    "yes" if isinstance(g, str) and "${{ github.repository }}" in g else "no",
    repr(c.get("cancel-in-progress")) if isinstance(c, dict) else "none"))
PY
)
    check "workflow: a concurrency group per repository, cancel-in-progress false" "group=yes repo=yes cancel=False" "$out"
fi

if want stale5001; then
    echo "stale5001: a host-name lookup killed midway (the speed test's process group) leaves no rule 5001 while a tunnel is up"
    reset_state
    conf "$WGS_DL/wg-SR-1.conf" 203.0.113.131:51820
    conf "$WGS_DL/wg-SR-2.conf" vpn.example.com:51820
    ctl import wg-SR-1.conf >/dev/null; ctl import wg-SR-2.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-SR-1 >/dev/null
    # busybox whose nslookup kills its whole process group: the test, started
    # in a session of its own, dies with rule 5001 in place
    # shellcheck disable=SC2016 # the fake's own variables
    printf '#!/bin/sh\ncase "$1" in timeout) shift 2; exec "$@" ;; nslookup) kill -9 0 ;; *) exit 127 ;; esac\n' > "$FAKES/bbk"
    chmod 755 "$FAKES/bbk"
    # shellcheck disable=SC2086 # TSH may be "busybox sh"
    WGS_BB="$FAKES/bbk" WGS_TEST_HS_MAX=2 setsid -w $TSH "$MOD/ctl.sh" test SR >/dev/null 2>&1
    b=$(ip rule | grep -c '^5001:')
    ctl status >/dev/null; ctl status >/dev/null
    check "killed lookup: its rule 5001 there, gone after the next tick, traffic still in the tunnel" "1 0 wgs0" "$b $(ip rule | grep -c '^5001:') $(route_of)"
    ctl down >/dev/null
fi

if want wd_term; then
    echo "wd_term: the watchdog stopped (TERM, as ctl.sh restart does) during a Google Pay lookup leaves no ping and no temp file"
    reset_state
    printf '#!/bin/sh\necho "package:com.google.android.gms uid:10123"\n' > "$FAKES/pm-wt"
    # a lookup that hangs: the ping notes its pid, then waits
    printf '#!/bin/sh\necho $$ > "%s"\nexec sleep 30\n' "$RUN/wt.pid" > "$FAKES/ping-wt"
    chmod 755 "$FAKES/pm-wt" "$FAKES/ping-wt"
    conf "$WGS_DL/wg-WT-1.conf" 203.0.113.171:51820
    ctl import wg-WT-1.conf >/dev/null
    ctl set gpay 1 >/dev/null
    date +%s > "$STATE/fake_hs"
    WGS_PM="$FAKES/pm-wt" WGS_PING="$FAKES/ping-wt" WGS_GPAY_WAIT=1 ctl up wg-WT-1 >/dev/null
    rm -f "$STATE/gpay_at" "$RUN/wt.pid"
    WGS_PM="$FAKES/pm-wt" WGS_PING="$FAKES/ping-wt" WGS_GPAY_WAIT=20 WGS_FAST=1000 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 &
    _n=0; while [ ! -s "$RUN/wt.pid" ] && [ "$_n" -lt 100 ]; do sleep 0.1; _n=$((_n + 1)); done
    wd=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    b="$(find "$STATE" -maxdepth 1 -name "gpay.out.tmp.$wd" | grep -c .)"
    kill "$wd" 2>/dev/null
    _n=0; while kill -0 "$wd" 2>/dev/null && [ "$_n" -lt 50 ]; do sleep 0.1; _n=$((_n + 1)); done
    sleep 0.3
    pp=$(cat "$RUN/wt.pid" 2>/dev/null)
    check "watchdog gone, its lookup's ping stopped, no temp file of it, lock and network watch released" "1 no no 0 no no" \
        "$b $(kill -0 "$wd" 2>/dev/null && echo yes || echo no) $([ -n "$pp" ] && kill -0 "$pp" 2>/dev/null && echo yes || echo no) $(find "$STATE" -maxdepth 1 -name "*.$wd" | grep -c .) $([ -d "$STATE/lock" ] && echo yes || echo no) $([ -f "$STATE/monitor.pid" ] && echo yes || echo no)"
    [ -n "$pp" ] && kill "$pp" 2>/dev/null
    p=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    ctl down >/dev/null
fi

if want resolve_budget; then
    echo "resolve_budget: a host-name lookup round stays within 18 s under the lock (6 s per resolver, shared out among five)"
    reset_state
    RB="$RUN/rbudget.log"; rm -f "$RB"
    # busybox that notes the timeout of every lookup; no resolver answers
    # shellcheck disable=SC2016 # the fake's own variables
    printf '#!/bin/sh\ncase "$1" in timeout) echo "$2" >> "%s"; shift 2; exec "$@" ;; nslookup) exit 1 ;; *) exit 127 ;; esac\n' "$RB" > "$FAKES/bbt"
    chmod 755 "$FAKES/bbt"
    conf "$WGS_DL/wg-RG-1.conf" vpn.example.com:51820
    ctl import wg-RG-1.conf >/dev/null
    # DNSCrypt Proxy before 2.1.20-r4: Quad9 first, then the three others
    mkdir -p "$WGS_MODULES/dnscrypt-proxy-android"; printf '%s\n' id=dnscrypt-proxy-android versionCode=50 > "$WGS_MODULES/dnscrypt-proxy-android/module.prop"
    WGS_BB="$FAKES/bbt" ctl up wg-RG-1 >/dev/null
    b=$(tr '\n' ' ' < "$RB"); rm -rf "$WGS_MODULES/dnscrypt-proxy-android"; : > "$RB"
    WGS_BB="$FAKES/bbt" ctl status >/dev/null
    check "five resolvers: 3 s each; three: 6 s each" "3 3 3 3 3 |6 6 6 |resolving" "$b|$(tr '\n' ' ' < "$RB")|$(st reason)"
    ctl down >/dev/null
fi

if want resolve_once; then
    echo "resolve_once: a host-name tunnel found down whose lookups fail: one round of lookups per tick (looked up again, then the first restart)"
    reset_state
    RO="$RUN/ronce.log"; rm -f "$RO"
    # shellcheck disable=SC2016 # the fakes' own variables
    printf '#!/bin/sh\ncase "$1" in timeout) shift 2; exec "$@" ;; nslookup) [ "$3" = 1.0.0.1 ] || exit 1; printf "Name:\\t%%s\\nAddress: 203.0.113.80\\n" "$2" ;; *) exit 127 ;; esac\n' > "$FAKES/bbok"
    # shellcheck disable=SC2016
    printf '#!/bin/sh\ncase "$1" in timeout) shift 2; exec "$@" ;; nslookup) echo "$3" >> "%s"; exit 1 ;; *) exit 127 ;; esac\n' "$RO" > "$FAKES/bbno"
    chmod 755 "$FAKES/bbok" "$FAKES/bbno"
    conf "$WGS_DL/wg-RO-1.conf" vpn.example.com:51820
    ctl import wg-RO-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    WGS_BB="$FAKES/bbok" ctl up wg-RO-1 >/dev/null
    b="$(st state) $(st endpoint)"
    echo 0 > "$STATE/resolved_at"; echo $(( $(date +%s) - 600 )) > "$STATE/fake_hs"
    WGS_BB="$FAKES/bbno" ctl status >/dev/null
    # the step right after that tick (the next tick may already make the second restart)
    c="$(grep -c . "$RO") $(st recover)"; : > "$RO"
    WGS_BB="$FAKES/bbno" ctl status >/dev/null
    check "one tick: 3 lookups (not 6), the restart still made; the next tick asks again" "up 203.0.113.80:51820 3 restart 1/2 3" "$b $c $(grep -c . "$RO")"
    ctl down >/dev/null
fi

if want upwait_slow; then
    echo "upwait_slow: up waits for the first handshake by time, not by ticks: a host-name tunnel whose lookups get no answer"
    reset_state
    UW="$RUN/upwait.log"; rm -f "$UW"
    # every lookup takes 1 s and gets no answer: one tick of three lookups is longer than the wait (2 s here)
    # shellcheck disable=SC2016 # the fake's own variables
    printf '#!/bin/sh\ncase "$1" in timeout) shift 2; exec "$@" ;; nslookup) echo "$3" >> "%s"; sleep 1; exit 1 ;; *) exit 127 ;; esac\n' "$UW" > "$FAKES/bbslow"
    chmod 755 "$FAKES/bbslow"
    conf "$WGS_DL/wg-UW-1.conf" vpn.example.com:51820
    ctl import wg-UW-1.conf >/dev/null
    out=$(WGS_BB="$FAKES/bbslow" WGS_UP_WAIT=2 ctl up wg-UW-1 2>&1)
    check "one tick of lookups (3), then the answer: ok, connecting, looking the name up" "3 1 handshaking resolving" "$(grep -c . "$UW") $(echo "$out" | kv ok) $(echo "$out" | sed -n 's/^state=//p') $(echo "$out" | sed -n 's/^reason=//p')"
    ctl down >/dev/null
fi

if want busy_effect; then
    echo "busy_effect: a command that does not get the lock changes nothing, or says its change is saved"
    reset_state
    conf "$WGS_DL/wg-BE-1.conf" 203.0.113.181:51820
    conf "$WGS_DL/wg-BE-2.conf" 203.0.113.182:51820
    ctl import wg-BE-1.conf >/dev/null; ctl import wg-BE-2.conf >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-BE-1 >/dev/null
    # ctl with its 1 s waits skipped (lock_get waits 20 x 1 s); the lock held by a live process
    nos() { $TSH -c "sleep() { :; }; . \"\$WGS_MODDIR/ctl.sh\"" ctl "$@" 2>&1; }
    sleep 120 & holder=$!
    mkdir "$STATE/lock" && echo "$holder" > "$STATE/lock/pid"
    out=$(nos pause 5); b="$(echo "$out" | kv ok) $([ -f "$STATE/pause_until" ] && echo yes || echo no)"
    echo $(( $(cut -d. -f1 /proc/uptime) + 300 )) > "$STATE/pause_until"
    out=$(nos resume); b="$b $(echo "$out" | kv ok) $([ -f "$STATE/pause_until" ] && echo yes || echo no)"
    rm -rf "$STATE/lock"; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
    rm -f "$STATE/pause_until"; ctl status >/dev/null
    check "lock busy: pause and resume refused, nothing changed" "0 no 0 yes" "$b"
    # up: another process takes the lock while up waits for the first handshake
    rm -f "$STATE/fake_hs"
    sleep 120 & holder=$!
    out=$(WGS_UP_WAIT=3 $TSH -c "sleep() { mkdir \"\$STATE/lock\" 2>/dev/null && echo $holder > \"\$STATE/lock/pid\"; :; }; . \"\$WGS_MODDIR/ctl.sh\"" ctl up wg-BE-2 2>&1)
    rm -rf "$STATE/lock"; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
    check "up, the lock taken while it waits: refused with the note that the switch is saved" "0 1 wg-BE-2" "$(echo "$out" | kv ok) $(echo "$out" | grep -c '^error=busy - the change is saved') $(setting ACTIVE)"
    ctl down >/dev/null
fi

if want resolve_nobb; then
    echo "resolve_nobb: no busybox, or one without timeout / nslookup: host names cannot be looked up - said once in the log"
    reset_state
    # shellcheck disable=SC2016 # the fake's own variables
    printf '#!/bin/sh\necho "$1: applet not found" >&2\nexit 127\n' > "$FAKES/bbnone"
    chmod 755 "$FAKES/bbnone"
    conf "$WGS_DL/wg-RN-1.conf" vpn.example.com:51820
    ctl import wg-RN-1.conf >/dev/null
    WGS_BB="$FAKES/bbnone" ctl up wg-RN-1 >/dev/null; WGS_BB="$FAKES/bbnone" ctl status >/dev/null; WGS_BB="$FAKES/bbnone" ctl status >/dev/null
    b="$(st reason) $(grep -c "WARN.*host names cannot be looked up: the root manager's busybox (.*) has no timeout or nslookup" "$WGS_DATA/logs/wg-shield.log") $(ip rule | grep -c '^5001:')"
    WGS_BB="$RUN/no-busybox" ctl status >/dev/null; WGS_BB="$RUN/no-busybox" ctl status >/dev/null
    b="$b $(grep -c 'WARN.*host names cannot be looked up: no busybox of the root manager' "$WGS_DATA/logs/wg-shield.log")"
    ctl down >/dev/null
    check "state resolving, each reason logged once, no rule 5001 left, nothing kept after off" "resolving 1 0 1 no" "$b $([ -f "$STATE/resolve.bad" ] && echo yes || echo no)"
    # the manager's card and the Action button name the lookup in words
    WGS_BB="$FAKES/bbnone" ctl up wg-RN-1 >/dev/null; WGS_BB="$FAKES/bbnone" ctl status >/dev/null
    check "resolving: the card names the server's host" "resolving 1" "$(st reason) $(sed -n 's/^description=.*Status: //p' "$MOD/module.prop" | grep -cxF '🟡 Looking up vpn.example.com · wg-RN-1')"
    ctl down >/dev/null
    out=$(WGS_BB="$FAKES/bbnone" $TSH "$MOD/action.sh" 2>&1)
    check "resolving: the Action button names the lookup" "resolving 1" "$(st reason) $(echo "$out" | grep -cxF 'Connecting: looking up vpn.example.com for wg-RN-1 - check again in a few seconds')"
    ctl down >/dev/null
fi

if want restart_busy; then
    echo "restart_busy: a restart whose lock stays busy starts the watchdog again all the same"
    reset_state
    conf "$WGS_DL/wg-RS-1.conf" 203.0.113.196:51820
    ctl import wg-RS-1.conf >/dev/null; date +%s > "$STATE/fake_hs"; ctl up wg-RS-1 >/dev/null
    WGS_FAST=1000 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 &
    _n=0; while [ ! -s "$STATE/monitor.pid" ] && [ "$_n" -lt 50 ]; do sleep 0.1; _n=$((_n + 1)); done
    wd=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    sleep 120 & holder=$!
    _n=0; while ! { mkdir "$STATE/lock" 2>/dev/null && echo "$holder" > "$STATE/lock/pid"; } && [ "$_n" -lt 50 ]; do sleep 0.1; _n=$((_n + 1)); done
    # its 1 s waits shortened (lock_get waits 20 x 1 s)
    out=$($TSH -c "sleep() { command sleep 0.1; }; . \"\$WGS_MODDIR/ctl.sh\"" ctl restart 2>&1)
    wd2=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    check "lock busy: the old watchdog stopped, a new one running, the answer says so" "0 1 no yes" "$(echo "$out" | kv ok) $(echo "$out" | grep -c '^error=busy - the watchdog runs again') $(kill -0 "$wd" 2>/dev/null && echo yes || echo no) $([ -n "$wd2" ] && [ "$wd2" != "$wd" ] && kill -0 "$wd2" 2>/dev/null && echo yes || echo no)"
    rm -rf "$STATE/lock"; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
    for w in "$wd" "$wd2"; do [ -n "$w" ] && kill "$w" 2>/dev/null; done
    _n=0; while { kill -0 "$wd2" 2>/dev/null || kill -0 "$wd" 2>/dev/null; } && [ "$_n" -lt 50 ]; do sleep 0.1; _n=$((_n + 1)); done
    p=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    ctl down >/dev/null
fi

if want speed_moved; then
    echo "speed_moved: a tested tunnel imported again on another server loses the old server's result"
    reset_state
    conf "$WGS_DL/wg-SV-1.conf" 203.0.113.197:51820; conf "$WGS_DL/wg-SV-2.conf" 203.0.113.197:51820
    ctl import wg-SV-1.conf >/dev/null; ctl import wg-SV-2.conf >/dev/null
    WGS_TEST_HS_MAX=2 ctl test SV >/dev/null 2>&1
    b=$(grep -c '^203.0.113.197|.*|wg-SV-1,wg-SV-2$' "$WGS_DATA/speedtest")
    # shellcheck disable=SC2016 # expanded by the inner shell
    rank() { $TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"; test_rank "$1"' sh "$1"; }
    conf "$WGS_DL/wg-SV-1.conf" 203.0.113.198:51820
    ctl import wg-SV-1.conf >/dev/null
    b="$b $(ctl poll | grep -c '^s=203.0.113.197|.*|wg-SV-2$') $(rank wg-SV-1) $(rank wg-SV-2)"
    # imported again on the same server (as a restore does): the result stays
    ctl import wg-SV-2.conf >/dev/null
    b="$b $(grep -c '^203.0.113.197|.*|wg-SV-2$' "$WGS_DATA/speedtest")"
    conf "$WGS_DL/wg-SV-2.conf" 203.0.113.198:51820
    ctl import wg-SV-2.conf >/dev/null
    check "the moved tunnel untested, the other keeps the result, also imported again on its server; both moved: no line left" "1 1 50000 90000 1 0" "$b $(grep -c . "$WGS_DATA/speedtest")"
    # names that look like numbers are other tunnels: 100 is not 1e2, 1 is not 01
    printf '%s\n' "203.0.113.199|5|80|ok|$(date +%s)|1e2" "203.0.113.200|5|30|ok|$(date +%s)|01,wg-SV-3" > "$WGS_DATA/speedtest"
    b="$(rank 100) $(rank 1) $(rank 1e2) $(rank 01)"
    conf "$WGS_DL/1.conf" 203.0.113.201:51820
    ctl import 1.conf >/dev/null
    check "number-like names: 100 and 1 untested, 1e2 and 01 their own; tunnel 1 moved: 01 keeps its result" "50000 50000 80 30 01,wg-SV-3" "$b $(sed -n 's/^203\.0\.113\.200|.*|//p' "$WGS_DATA/speedtest")"
    # a line that names 1 and 01 both: tunnel 1 moved takes only 1 off it
    printf '%s\n' "203.0.113.202|5|40|ok|$(date +%s)|01,1,wg-SV-3" >> "$WGS_DATA/speedtest"
    conf "$WGS_DL/1.conf" 203.0.113.203:51820
    ctl import 1.conf >/dev/null
    check "tunnel 1 moved again: a line naming 01 and 1 keeps 01, the other line keeps 01 too" "01,wg-SV-3 01,wg-SV-3" "$(sed -n 's/^203\.0\.113\.202|.*|//p' "$WGS_DATA/speedtest") $(sed -n 's/^203\.0\.113\.200|.*|//p' "$WGS_DATA/speedtest")"
fi

if want speed_reimport; then
    echo "speed_reimport: a tunnel imported again on another server while a speed test runs loses the old server's result"
    reset_state
    conf "$WGS_DL/wg-RI-1.conf" 203.0.113.181:51820
    conf "$WGS_DL/wg-RI-2.conf" 203.0.113.182:51820; conf "$WGS_DL/wg-RI-3.conf" 203.0.113.182:51820
    conf "$WGS_DL/wg-RI-4.conf" 203.0.113.183:51820; conf "$WGS_DL/wg-XO-1.conf" 203.0.113.189:51820
    for n in RI-1 RI-2 RI-3 RI-4 XO-1; do ctl import "wg-$n.conf" >/dev/null; done
    # an earlier test of another box
    echo "203.0.113.189|5|30|ok|$(date +%s)|wg-XO-1" > "$WGS_DATA/speedtest"
    mkdir -p "$RUN/ri"; date +%s > "$STATE/fake_test_hs"
    conf "$RUN/ri/wg-RI-2.conf" 203.0.113.187:51820; conf "$RUN/ri/wg-RI-4.conf" 203.0.113.188:51820
    conf "$RUN/ri/wg-XO-1.conf" 203.0.113.190:51820
    # ping through wgt0: the first one (the first server address of the box)
    # imports three tunnels again on other servers meanwhile - one of the
    # box sharing an address with another, the only one of an address, and
    # one of another box; every ping answers
    cat > "$RUN/ri/ping" <<EOF
#!/bin/sh
if [ ! -f "$RUN/ri/moved" ]; then
    : > "$RUN/ri/moved"
    for f in wg-RI-2 wg-RI-4 wg-XO-1; do $TSH "$MOD/ctl.sh" import "$RUN/ri/\$f.conf" >/dev/null 2>&1; done
fi
echo "rtt min/avg/max/mdev = 1.0/9.0/9.0/1.0 ms"
exit 0
EOF
    chmod 755 "$RUN/ri/ping"
    out=$(WGS_PING="$RUN/ri/ping" WGS_TEST_HS_MAX=2 ctl test RI 2>&1)
    check "the three imported again during the test" "1 1 1" "$(grep -c '203.0.113.187' "$WGS_DATA/tunnels/wg-RI-2.conf") $(grep -c '203.0.113.188' "$WGS_DATA/tunnels/wg-RI-4.conf") $(grep -c '203.0.113.190' "$WGS_DATA/tunnels/wg-XO-1.conf")"
    check "results: the old servers name none of them, the shared address only the tunnel still on it" "203.0.113.181|ok|wg-RI-1 203.0.113.182|ok|wg-RI-3 " "$(cut -d'|' -f1,4,6 "$WGS_DATA/speedtest" | sort | tr '\n' ' ')"
    check "the test's own lines: no measurement of an address left without tunnels" "2 1" "$(echo "$out" | grep -c '^r=') $(echo "$out" | grep -c '^r=203.0.113.182|.*|wg-RI-3|ok$')"
    rm -rf "$RUN/ri" "$STATE/fake_test_hs"
    reset_state
fi

if want notify_test; then
    echo "notify_test: the test notification is judged by its post, not by the log's last line"
    mkdir -p "$RUN/nt"
    # tail that finds another line after the notification's own (the watchdog
    # logs at any moment), then reads the log as usual
    printf '#!/bin/sh\nprintf "%%s\\n" "2026-01-01 00:00:00 [INFO] another line" >> "%s"\nexec "%s" "$@"\n' "$WGS_DATA/logs/wg-shield.log" "$(command -v tail)" > "$RUN/nt/tail"
    printf '#!/bin/sh\nexit 1\n' > "$RUN/nt/su-fail"
    chmod 755 "$RUN/nt/tail" "$RUN/nt/su-fail"
    out=$(PATH="$RUN/nt:$PATH" ctl notifytest 2>&1)
    check "posted, another log line after it: ok" "1|" "$(echo "$out" | kv ok)|$(echo "$out" | sed -n 's/^error=//p')"
    out=$(WGS_SU="$RUN/nt/su-fail" ctl notifytest 2>&1)
    check "the post refused: the error" "0|the notification could not be posted (see Log)" "$(echo "$out" | kv ok)|$(echo "$out" | sed -n 's/^error=//p')"
    rm -rf "$RUN/nt"
fi

if want semicolon_line; then
    echo "semicolon_line: a ';' line, a comment to the parser, does not reach setconf (wg refuses it)"
    mkdir -p "$RUN/sc"
    conf "$RUN/sc/wg-SC-1.conf" 203.0.113.61:51820
    printf '%s\n' '; a note' '  ; an indented note' '# a note wg skips itself' >> "$RUN/sc/wg-SC-1.conf"
    # shellcheck disable=SC2016 # expanded by the inner shell
    out=$($TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"
        tun_parse "$1" && tun_setconf "$1" "$2" && echo parsed' sh "$RUN/sc/wg-SC-1.conf" "$RUN/sc/out")
    check "parsed; no ';' line in what setconf gets, the keys and the '#' line there" "parsed 0 1 1 1" "$out $(grep -c '^;' "$RUN/sc/out") $(grep -c '^PublicKey' "$RUN/sc/out") $(grep -c '^PrivateKey' "$RUN/sc/out") $(grep -c '^#' "$RUN/sc/out")"
    rm -rf "$RUN/sc"
fi

if want inline_comment; then
    echo "inline_comment: a comment after a value (Key = value # note) is read the way wg reads it"
    printf '%s\n' '[Interface]' 'PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= # my key' 'Address = 192.0.2.2/32 # inside' 'DNS = 192.0.2.1 # resolver' '' \
        '[Peer] # the server' 'PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB= # its key' 'AllowedIPs = 0.0.0.0/0 # all' 'Endpoint = 203.0.113.62:51820 # home' > "$WGS_DL/wg-IC-1.conf"
    out=$(ctl import wg-IC-1.conf 2>&1)
    check "imported; its row: endpoint, address, valid" "1 1|203.0.113.62:51820|192.0.2.2/32|1" "$(echo "$out" | kv ok) $(echo "$out" | kv imported)|$(ctl poll | sed -n 's/^t=wg-IC-1|//p' | cut -d'|' -f1-3)"
    # shellcheck disable=SC2016 # expanded by the inner shell
    out=$($TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"
        tun_parse "$1"; tun_setconf "$1" "$2"; tun_privkey "$1"' sh "$WGS_DATA/tunnels/wg-IC-1.conf" "$RUN/ic.out")
    check "the private key without the comment; keepalive added under [Peer] # ..." "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= 1" "$out $(grep -c '^PersistentKeepalive = 25$' "$RUN/ic.out")"
    rm -f "$RUN/ic.out" "$WGS_DL/wg-IC-1.conf"
    ctl remove wg-IC-1 >/dev/null
fi

if want uninstall; then
    echo "uninstall: uninstall.sh leaves no rule, table, link, chain or file of the module (the backup stays)"
    # no watchdog runs here: whether uninstall.sh stops one is a device ordering fact, not checked
    export WGS_IP="$FAKES/ipn"
    reset_state; rm -rf "$WGS_IPT_DIR"
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    ip -6 addr add fd11::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add fd11::/64 dev wlan0 table 1028 2>/dev/null
    ip -6 route add default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip -6 rule add pref 32000 unreachable
    conf "$WGS_DL/wg-UN-1.conf" 203.0.113.70:51820
    sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#; s#^DNS = .*#DNS = 10.2.0.1, fd00::53#' "$WGS_DL/wg-UN-1.conf"
    ctl import wg-UN-1.conf >/dev/null
    ctl trust add 'Example Wi-Fi' >/dev/null
    ctl backup >/dev/null
    date +%s > "$STATE/fake_hs"
    ctl up wg-UN-1 >/dev/null
    ctl set landns 1 >/dev/null
    ctl status >/dev/null
    # what a speed test killed midway leaves (test_cleanup removes it)
    ip link add wgt0 type veth 2>/dev/null
    ip rule add pref 4990 iif lo to 203.0.113.71/32 lookup 1028
    ip -6 rule add pref 4990 iif lo to 2001:db8::71/128 lookup 1028
    ip rule add pref 4991 iif lo oif wgt0 lookup 51821
    ip link set wgt0 up; ip route add default dev wgt0 table 51821
    # routes that deleting wgs0 and wgt0 does not take away: only the flushes do
    ip route add 198.51.100.0/24 dev wlan0 table 51821
    ip route add 198.51.100.0/24 dev wlan0 table 51820
    ip -6 route add 2001:db8:1::/64 dev wlan0 table 51820
    # the compatibility copy of the status file (up to 1.0-r3) and the old settings file
    mkdir -p "$WGS_ADB/wg-shield-state"; echo state=up > "$WGS_ADB/wg-shield-state/status"
    echo ACTIVE= > "$WGS_ADB/wg-shield.conf"
    ours() { { ip rule; ip -6 rule; } | grep -cE '^(499[0-9]|50[0-9][0-9]):'; }
    chains() { cat "$WGS_IPT_DIR/nat" "$WGS_IPT_DIR/filter" "$WGS_IPT_DIR/v6/nat" "$WGS_IPT_DIR/v6/filter" 2>/dev/null | grep -c 'wgs_'; }
    check "before: up, IPv6 through the tunnel, LAN DNS, the IPv6 DNS refusal" "up tunnel wlan0 yes" "$(st state) $(st ipv6) $(st dns_lan) $(grep -q -- '-N wgs_dnsb' "$WGS_IPT_DIR/v6/filter" 2>/dev/null && echo yes || echo no)"
    check "before: rules and chains of the module exist" "yes yes" "$([ "$(ours)" -gt 10 ] && echo yes || echo no) $([ "$(chains)" -gt 10 ] && echo yes || echo no)"
    tw_before=$([ -s "$WGS_DATA/trusted_wifi" ] && echo yes || echo no)
    $TSH "$MOD/uninstall.sh"
    check "no rule 4990-5099 left (IPv4, IPv6)" 0 "$(ours)"
    check "tables 51820 and 51821 empty (IPv4, IPv6)" "" "$(ip route show table 51820 2>/dev/null; ip -6 route show table 51820 2>/dev/null; ip route show table 51821 2>/dev/null; ip -6 route show table 51821 2>/dev/null)"
    check "no wgs0, no wgt0" "no no" "$(ip link show wgs0 >/dev/null 2>&1 && echo yes || echo no) $(ip link show wgt0 >/dev/null 2>&1 && echo yes || echo no)"
    check "no wgs_ chain or jump (nat, filter, IPv6 nat, IPv6 filter)" 0 "$(chains)"
    check "the trusted Wi-Fi list was there, it is gone" "yes no" "$tw_before $([ -e "$WGS_DATA/trusted_wifi" ] && echo yes || echo no)"
    check "the module's folder, the old status copy and the old settings file gone" "no no no" "$([ -e "$WGS_DATA" ] && echo yes || echo no) $([ -e "$WGS_ADB/wg-shield-state" ] && echo yes || echo no) $([ -e "$WGS_ADB/wg-shield.conf" ] && echo yes || echo no)"
    check "the backup in shared storage stays" yes "$([ -s "$WGS_BACKUP_ROOT/wg-shield-backup.zip" ] && echo yes || echo no)"
    rm -rf "$WGS_BACKUP_ROOT" "$WGS_DL/wg-UN-1.conf"
    ip -6 rule del pref 32000 unreachable; ip -6 rule del pref 31000; ip -6 rule del pref 16000
    ip -6 route del default via fd11::1 dev wlan0 table 1028 2>/dev/null
    ip -6 route del fd11::/64 dev wlan0 table 1028 2>/dev/null
    ip -6 addr del fd11::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    export WGS_IP="$REALIP"
fi

if want key_leak; then
    echo "key_leak: no private, preshared or header protection key in the commands' output, the log or a state file"
    reset_state
    KPRIV=KqKqKqKqKqKqKqKqKqKqKqKqKqKqKqKqKqKqKqKqKqA=
    KPSK=PsPsPsPsPsPsPsPsPsPsPsPsPsPsPsPsPsPsPsPsPsA=
    KHPK=HpHpHpHpHpHpHpHpHpHpHpHpHpHpHpHpHpHpHpHpHpA=
    keys="${KPRIV#K}|$KPSK|$KHPK"           # the private key one character short too
    # wg / awg show printing every key, with the labels the filter of ctl.sh
    # diag names (the header protection key: awg only)
    for t in wg awg; do
        hpk=""; [ "$t" = awg ] && hpk="  header protection key: $KHPK"
        cat > "$RUN/fake-$t" <<EOF
#!/bin/sh
case "\$1" in
    --version) echo "$t-tools v1.0.0" ;;
    show) printf '%s\n' "interface: \$2" "  public key: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=" "  private key: $KPRIV" "$hpk" "" "peer: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=" "  preshared key: $KPSK" "  endpoint: 203.0.113.90:51820" ;;
    setconf) printf 'Line unrecognized: \140PrivateKey=%s\047\nConfiguration parsing error\n' "$KPRIV" >&2; exit 1 ;;
esac
EOF
        chmod 755 "$RUN/fake-$t"
    done
    export WGS_WG="$RUN/fake-wg" WGS_AWG="$RUN/fake-awg"
    conf "$WGS_DL/wg-KL-1.conf" 203.0.113.90:51820
    sed -i "s#^PrivateKey = .*#PrivateKey = $KPRIV#; s#^Endpoint#PresharedKey = $KPSK\nEndpoint#" "$WGS_DL/wg-KL-1.conf"
    conf "$WGS_DL/awg-KL-2.conf" 203.0.113.91:51820
    sed -i "s#^PrivateKey = .*#PrivateKey = $KPRIV\nJc = 4\nHeaderProtectionKey = $KHPK#; s#^Endpoint#PresharedKey = $KPSK\nEndpoint#" "$WGS_DL/awg-KL-2.conf"
    # a key one character short: refused, the message must not quote it
    conf "$WGS_DL/bad-KL-3.conf" 203.0.113.92:51820
    sed -i "s#^PrivateKey = .*#PrivateKey = ${KPRIV#K}#" "$WGS_DL/bad-KL-3.conf"
    out=""
    for c in "import wg-KL-1.conf" "import awg-KL-2.conf" "import bad-KL-3.conf" "list" "files" "up wg-KL-1" "status" "poll" "backup" "backupinfo" "restore"; do
        [ -d "$STATE" ] && date +%s > "$STATE/fake_hs"
        # shellcheck disable=SC2086 # the command and its argument
        out="$out
$(ctl $c 2>&1)"
    done
    check "both tunnels imported, the short key refused" "1 1 0" "$(printf '%s\n' "$out" | kv imported | head -n 3 | tr '\n' ' ' | sed 's/ $//')"
    mkdir -p "$WGS_SYSNET/wgs0"
    echo DEVTYPE=wireguard > "$WGS_SYSNET/wgs0/uevent"
    d1=$(ctl diag 2>&1)
    ctl up awg-KL-2 >/dev/null 2>&1; date +%s > "$STATE/fake_hs"; ctl status >/dev/null 2>&1
    echo DEVTYPE=amneziawg > "$WGS_SYSNET/wgs0/uevent"
    d2=$(ctl diag 2>&1)
    check "diag shows the tool's output (wg, awg)" "1 1" "$(printf '%s\n' "$d1" | grep -c '^== wg (keys hidden)') $(printf '%s\n' "$d2" | grep -c '^== awg (keys hidden)')"
    check "diag keeps the lines without a key" "1 1" "$(printf '%s\n' "$d1" | grep -c 'public key: BBBB') $(printf '%s\n' "$d2" | grep -c 'public key: BBBB')"
    check "no key in the output of import, list, files, up, status, poll, backup, backupinfo, restore" 0 "$(printf '%s\n' "$out" | grep -cE "$keys")"
    check "no key in diag (wg, awg)" "0 0" "$(printf '%s\n' "$d1" | grep -cE "$keys") $(printf '%s\n' "$d2" | grep -cE "$keys")"
    check "no key in ctl log" 0 "$(ctl log 400 2>&1 | grep -cE "$keys")"
    check "no key in any file of the module except the tunnel files" "" "$(grep -rlE "$keys" "$WGS_DATA" 2>/dev/null | grep -v "^$WGS_DATA/tunnels/[^/]*\.conf\$")"
    check "tunnel files 600 in a 700 folder, the data folder 700" "600 600 700 700" "$(stat -c %a "$WGS_DATA/tunnels/wg-KL-1.conf" "$WGS_DATA/tunnels/awg-KL-2.conf" "$WGS_DATA/tunnels" "$WGS_DATA" | tr '\n' ' ' | sed 's/ $//')"
    # the setconf error path, which the fake link never takes: the real link
    # type (WGS_LINKTYPE unset, an ip that makes "type wireguard" a veth) and a
    # wg whose setconf refuses the file quoting the private key's line between
    # ` and ' - the log keeps the message, not the key
    ctl down >/dev/null 2>&1
    cat > "$RUN/ip-wgveth" <<EOF
#!/bin/sh
for x do shift; case "\$x" in wireguard|amneziawg) x=veth ;; esac; set -- "\$@" "\$x"; done
exec "$REALIP" "\$@"
EOF
    chmod 755 "$RUN/ip-wgveth"
    out=$(unset WGS_LINKTYPE; WGS_IP="$RUN/ip-wgveth" WGS_UP_WAIT=1 ctl up wg-KL-1 2>&1)
    check "setconf refused: the state says so" "error fake-wg_setconf_failed" "$(st state) $(st reason)"
    check "setconf refused: the module's card shows this reason without words as it is" 1 "$(grep -c '^description=.* Status: ⚠️ Error: fake-wg_setconf_failed · ' "$MOD/module.prop")"
    check "setconf refused: the log has the message with the quoted line cut" 1 "$(grep -cF 'fake-wg setconf (wg-KL-1): Line unrecognized: `…'"'"' Configuration parsing error' "$WGS_DATA/logs/wg-shield.log")"
    check "setconf refused: no key in the output, the log or a state file" "0 0 " "$(printf '%s\n' "$out" | grep -cE "$keys") $(grep -cE "$keys" "$WGS_DATA/logs/wg-shield.log") $(grep -rlE "$keys" "$WGS_DATA" 2>/dev/null | grep -v "^$WGS_DATA/tunnels/[^/]*\.conf\$")"
    rm -f "$RUN/ip-wgveth"
    ctl down >/dev/null 2>&1
    rm -rf "$WGS_SYSNET/wgs0" "$WGS_BACKUP_ROOT" "$RUN/fake-wg" "$RUN/fake-awg" "$WGS_DL"/*KL-*.conf
    unset WGS_WG WGS_AWG
fi

if want delbackup_log; then
    echo "delbackup_log: delbackup removes what the backup left and only that, log clear empties both log files"
    reset_state
    conf "$WGS_DL/wg-DB-1.conf" 203.0.113.95:51820
    ctl import wg-DB-1.conf >/dev/null
    out=$(ctl delbackup 2>&1)
    check "no backup: delbackup fails" "0 no backup" "$(printf '%s\n' "$out" | sed -n 's/^ok=//p') $(printf '%s\n' "$out" | sed -n 's/^error=//p')"
    ctl backup >/dev/null
    # what an interrupted backup and 2.6-test1 left next to the zip
    : > "$WGS_BACKUP_ROOT/.wg-shield-backup.zip.tmp"; : > "$WGS_BACKUP_ROOT/.wg-shield-backup.zip.tmp.list"
    mkdir -p "$WGS_BACKUP_ROOT/backup"; : > "$WGS_BACKUP_ROOT/backup/wg-DB-1.conf"
    check "before: the zip and the leftovers there" "yes yes yes" "$([ -f "$WGS_BACKUP_ROOT/wg-shield-backup.zip" ] && echo yes || echo no) $([ -f "$WGS_BACKUP_ROOT/.wg-shield-backup.zip.tmp" ] && echo yes || echo no) $([ -d "$WGS_BACKUP_ROOT/backup" ] && echo yes || echo no)"
    check "delbackup" 1 "$(ctl delbackup | kv deleted)"
    check "the backup folder is gone with all it held" no "$([ -e "$WGS_BACKUP_ROOT" ] && echo yes || echo no)"
    check "backupinfo: no backup" 0 "$(ctl backupinfo | kv exists)"
    # a file of the user's own in the folder: it stays, and the folder with it
    ctl backup >/dev/null
    echo mine > "$WGS_BACKUP_ROOT/notes.txt"
    ctl delbackup >/dev/null
    check "a file of the user's own stays, the zip goes" "mine no" "$(cat "$WGS_BACKUP_ROOT/notes.txt" 2>/dev/null) $([ -e "$WGS_BACKUP_ROOT/wg-shield-backup.zip" ] && echo yes || echo no)"
    # a backup running (the lock held, its temp zip half written; its gzip
    # waits for bk-go): backupinfo (the WebUI's Tunnels tab) leaves the temp
    # zip alone, delbackup waits for the lock and answers busy
    ctl backup >/dev/null; rm -f "$RUN/bk-go"
    cat > "$FAKES/bbhold" <<EOF
#!/bin/sh
a=\$1; shift
if [ "\$a" = gzip ] && [ -s "$WGS_BACKUP_ROOT/.wg-shield-backup.zip.tmp" ]; then
    while [ ! -f "$RUN/bk-go" ]; do sleep 0.05; done
fi
exec "\$a" "\$@"
EOF
    chmod 755 "$FAKES/bbhold"
    WGS_BB="$FAKES/bbhold" ctl backup > "$RUN/bk-out" 2>&1 & bp=$!
    _n=0; while [ ! -s "$WGS_BACKUP_ROOT/.wg-shield-backup.zip.tmp" ] && [ "$_n" -lt 100 ]; do sleep 0.1; _n=$((_n + 1)); done
    ctl backupinfo >/dev/null
    b=$([ -s "$WGS_BACKUP_ROOT/.wg-shield-backup.zip.tmp" ] && echo yes || echo no)
    # its 1 s waits shortened (ctl_lock waits 20 x 1 s)
    out=$($TSH -c "sleep() { command sleep 0.1; }; . \"\$WGS_MODDIR/ctl.sh\"" ctl delbackup 2>&1)
    : > "$RUN/bk-go"; wait "$bp"
    check "a backup running: backupinfo keeps its temp zip, delbackup busy, the backup ends ok, the zip there" "yes 0 busy - try again 1 yes" "$b $(echo "$out" | kv ok) $(echo "$out" | sed -n 's/^error=//p') $(kv ok < "$RUN/bk-out") $([ -f "$WGS_BACKUP_ROOT/wg-shield-backup.zip" ] && echo yes || echo no)"
    check "after it: backupinfo sees the backup, delbackup deletes it" "1 1" "$(ctl backupinfo | kv exists) $(ctl delbackup | kv deleted)"
    rm -rf "$WGS_BACKUP_ROOT"
    # log: a line count, a bad count (40 lines), clear
    lg="$WGS_DATA/logs/wg-shield.log"
    i=0; while [ "$i" -lt 45 ]; do i=$((i + 1)); echo "2026-01-01 00:00:00 [INFO] filler $i" >> "$lg"; done
    echo "2026-01-01 00:00:00 [INFO] older log" > "$lg.1"
    check "log 3: the last 3 lines" 3 "$(ctl log 3 | grep -c .)"
    check "log x: 40 lines" 40 "$(ctl log x | grep -c .)"
    check "before clear: an older log file there" yes "$([ -f "$lg.1" ] && echo yes || echo no)"
    check "log clear" 1 "$(ctl log clear | kv ok)"
    check "after clear: the older log gone, one line left" "no 1" "$([ -e "$lg.1" ] && echo yes || echo no) $(grep -c . "$lg")"
    check "the line left says the log was cleared" 1 "$(ctl log | grep -c '\[INFO\] log cleared$')"
    rm -f "$WGS_DL/wg-DB-1.conf"
fi


# one liveness check as the watchdog runs it, with a ping that notes each call in $RUN/pcalls
cat > "$FAKES/ping-log" <<EOF2
#!/bin/sh
echo ping >> "$RUN/pcalls"; exit 0
EOF2
chmod 755 "$FAKES/ping-log"
lcp() {
    rm -f "$STATE/live_probe_at"
    # shellcheck disable=SC2016 # expanded by the inner shell
    WGS_PING="$FAKES/ping-log" $TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"; settings_load; live_check; echo "rc=$?"'
}
pcalls() { grep -c . "$RUN/pcalls" || :; }   # the cases empty the file first

if want checks_off; then
    echo "checks_off: Check every Off forgets a no-answer, sends no liveness ping, a recovery ends on the handshake"
    reset_state
    conf "$WGS_DL/wg-CO-1.conf" 203.0.113.201:51820
    ctl import wg-CO-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"; ctl up wg-CO-1 >/dev/null
    check "precondition: up" up "$(st state)"
    echo wg-CO-1 > "$STATE/pingable"; echo 100 > "$STATE/alive_at"; echo 200 > "$STATE/dead_at"
    out=$(ctl set checks off)
    check "set checks off: the old no-answer is forgotten, no recovery" "up  off off" "$(echo "$out" | sed -n 's/^state=//p') $(echo "$out" | sed -n 's/^recover=//p') $(echo "$out" | sed -n 's/^checks=//p') $(setting CHECKS)"
    mkdir -p "$WGS_SYSNET/wgs0"; : > "$RUN/pcalls"; echo 300 > "$STATE/dead_at"
    check "live check with checks off: no ping, a no-answer dropped, the tick runs now" "rc=1 0 no" "$(lcp) $(pcalls) $([ -f "$STATE/dead_at" ] && echo yes || echo no)"
    printf '%s\n' orig=wg-CO-1 cur=wg-CO-1 step=1 "at=$(cut -d. -f1 /proc/uptime)" tried= done=0 notified=0 "def=$(st default_net)" > "$STATE/heal"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "checks off: a recovery ends on the handshake alone" "up  1" "$(st state) $(st recover) $(grep -c 'recovery: wg-CO-1 answers again after restart 1' "$WGS_DATA/logs/wg-shield.log")"
    out=$(ctl set checks 5)
    check "set checks 5" "5 5" "$(echo "$out" | kv checks) $(setting CHECKS)"
    check "set checks 7 refused, 30 taken" "1 30" "$(ctl set checks 7 | grep -c '^error=usage: set checks 5|30|off') $(ctl set checks 30 | kv checks)"
    ctl down >/dev/null; rm -rf "$WGS_SYSNET/wgs0" "$RUN/pcalls"
fi


if want screen_pause; then
    echo "screen_pause: the Battery profile pings nothing while the screen is off, and at once when it comes on"
    reset_state
    cat > "$FAKES/getprop-scr" <<EOF2
#!/bin/sh
case "\$1" in sys.boot_completed) echo 1 ;; debug.tracing.screen_state) cat "$RUN/screen" ;; esac
EOF2
    chmod 755 "$FAKES/getprop-scr"
    export WGS_GETPROP="$FAKES/getprop-scr"; echo 2 > "$RUN/screen"
    conf "$WGS_DL/wg-SP-1.conf" 203.0.113.202:51820
    ctl import wg-SP-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"; ctl up wg-SP-1 >/dev/null
    mkdir -p "$WGS_SYSNET/wgs0"; : > "$RUN/pcalls"
    check "precondition: up, screen on, one ping" "up rc=0 1" "$(st state) $(lcp) $(pcalls)"
    echo 1 > "$RUN/screen"; : > "$RUN/pcalls"
    check "Battery, screen off: no ping, noted once in the log" "rc=0 0 yes 1" "$(lcp) $(pcalls) $([ -f "$STATE/live_paused" ] && echo yes || echo no) $(grep -c 'screen off - checks paused (Battery profile)' "$WGS_DATA/logs/wg-shield.log")"
    lcp >/dev/null
    check "still off: still no ping, no second log line" "0 1" "$(pcalls) $(grep -c 'screen off - checks paused' "$WGS_DATA/logs/wg-shield.log")"
    printf '%s\n' orig=wg-SP-1 cur=wg-SP-1 step=1 "at=$(cut -d. -f1 /proc/uptime)" tried= done=0 notified=0 "def=$(st default_net)" > "$STATE/heal"
    lcp >/dev/null
    check "screen off, a recovery under way: pinged" 1 "$(pcalls)"
    rm -f "$STATE/heal"; : > "$RUN/pcalls"
    echo 2 > "$RUN/screen"
    check "screen on: pinged at once, the pause note gone, logged" "rc=0 1 no 1" "$(lcp) $(pcalls) $([ -f "$STATE/live_paused" ] && echo yes || echo no) $(grep -c 'screen on - checking the tunnel again' "$WGS_DATA/logs/wg-shield.log")"
    ctl set profile always >/dev/null; echo 1 > "$RUN/screen"; : > "$RUN/pcalls"
    check "Always, screen off: pinged" "rc=0 1" "$(lcp) $(pcalls)"
    ctl set profile battery >/dev/null; ctl down >/dev/null
    export WGS_GETPROP="$FAKES/getprop"; rm -rf "$WGS_SYSNET/wgs0" "$RUN/pcalls" "$RUN/screen" "$FAKES/getprop-scr"
fi


if want test_stale; then
    echo "test_stale: what a killed speed test left is removed by the next tick, a running test is left alone"
    reset_state
    mkdir -p "$STATE"
    # what a test leaves while it runs: its link, rules 4990/4991, table 51821, files, lock
    ip link add wgt0 type veth 2>/dev/null; ip link set wgt0 up
    ip rule add pref 4990 iif lo to 198.51.100.9/32 lookup 1028
    ip -6 rule add pref 4990 iif lo to 2001:db8::9/128 lookup 1028
    ip rule add pref 4991 iif lo oif wgt0 lookup 51821
    ip route add default dev wgt0 table 51821
    : > "$STATE/testconf.4242"; echo "QQ|1|2|198.51.100.9" > "$STATE/test.progress"
    mkdir -p "$STATE/test.lock"; : > "$STATE/test.lock/pid"
    left() { echo "$(ip link show wgt0 >/dev/null 2>&1 && echo link || echo -) $(ip rule | grep -c '^499[01]:') $(ip -6 rule | grep -c '^4990:') $(ip route show table 51821 | grep -c .) $(find "$STATE" -maxdepth 1 -name 'testconf.*' | grep -c .) $([ -e "$STATE/test.lock" ] && echo lock || echo -) $([ -e "$STATE/test.progress" ] && echo prog || echo -)"; }
    ctl status >/dev/null
    check "a test that has not written its pid yet: nothing touched" "link 2 1 1 1 lock prog" "$(left)"
    sleep 30 & tester=$!
    echo "$tester" > "$STATE/test.lock/pid"; ctl status >/dev/null
    check "a test still running: nothing touched" "link 2 1 1 1 lock prog" "$(left)"
    # diag names them under our rules, IPv4 and IPv6
    ts_d=$(ctl diag 2>&1 | awk '/^== our rules/ { f = 1; next } /^$/ { f = 0 } f')
    check "diag: a running test's rules 4990 / 4991 under our rules" "1 1 1" "$(printf '%s\n' "$ts_d" | grep -c '^4990:.* to 198\.51\.100\.9 .*lookup 1028') $(printf '%s\n' "$ts_d" | grep -c '^4991:.* oif wgt0 lookup 51821') $(printf '%s\n' "$ts_d" | grep -c '^v6 4990:.* to 2001:db8::9 .*lookup 1028')"
    kill "$tester" 2>/dev/null; wait "$tester" 2>/dev/null
    ctl status >/dev/null
    check "the test killed: the next tick removes its link, rules, table, files and lock" "- 0 0 0 0 - -" "$(left)"
    check "logged" 1 "$(grep -c 'speed test: a stopped test left its interface - removed' "$WGS_DATA/logs/wg-shield.log")"
    ip link del wgt0 2>/dev/null; while ip rule del pref 4991 2>/dev/null; do :; done; while ip rule del pref 4990 2>/dev/null; do :; done
    while ip -6 rule del pref 4990 2>/dev/null; do :; done; ip route flush table 51821 2>/dev/null; rm -rf "$STATE/test.lock" "$STATE/test.progress" "$STATE"/testconf.*
fi


if want heal_rank; then
    echo "heal_rank: the auto-switch tries the same country by the last speed test, fastest first, then the others"
    reset_state
    i=0; for n in wg-HR-1 wg-HR-2 wg-HR-3 wg-HR-4 wg-HR-5 wg-NL-9; do i=$((i + 1)); conf "$WGS_DL/$n.conf" "203.0.113.21$i:51820"; ctl import "$n.conf" >/dev/null; done
    # last test: HR-3 80 ms, HR-4 20 ms, HR-5 failed, NL-9 5 ms; HR-1 and HR-2 untested
    now=$(date +%s)
    printf '%s\n' "203.0.113.213|5|80|ok|$now|wg-HR-3" "203.0.113.214|5|20|ok|$now|wg-HR-4" "203.0.113.215|||no_handshake|$now|wg-HR-5" "203.0.113.216|5|5|ok|$now|wg-NL-9" > "$WGS_DATA/speedtest"
    ctl set autoswitch 1 >/dev/null
    date +%s > "$STATE/fake_hs"; ctl up wg-HR-1 >/dev/null
    check "precondition: up" up "$(st state)"
    echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"
    tick_until recover failed 20
    check "every tunnel tried, then the recovery gives up" failed "$(st recover)"
    check "order: fastest, slower, untested, failed, then the other country" "wg-HR-4 wg-HR-3 wg-HR-2 wg-HR-5 wg-NL-9" "$(sed -n 's/.*recovery: switching to \([^ ]*\) .*/\1/p' "$WGS_DATA/logs/wg-shield.log" | tr '\n' ' ' | sed 's/ $//')"
    ctl down >/dev/null; ctl set autoswitch 0 >/dev/null
fi

if want privdot; then
    echo "privdot: Private DNS (uid 1051) to a private address goes out on the Wi-Fi it is bound to (5016), never on mobile data, nothing else does"
  if [ "${WGS_UIDS:-}" = 1 ]; then
    logn() { grep -c -- "$1" "$WGS_DATA/logs/wg-shield.log"; }
    # dev the route takes, or "blocked"
    via() { r=$(ip route get "$@" 2>&1 | head -n 1); case "$r" in *" dev "*) echo "$r" | sed -n 's/.* dev \([^ ]*\).*/\1/p' ;; *) echo blocked ;; esac; }
    # pd DEST MARK [UID] [PORT] - a tcp connection
    pd() { via "$1" mark "$2" uid "${3:-1051}" ipproto tcp dport "${4:-853}"; }
    PRIV="10.99.0.1 172.20.5.1 192.168.77.1"
    # Private DNS (DoT 853, DoH 443) to every private range, for both marks of a network (bound: bit 16 set; netd's bare netId)
    privnet() { o=""; for d in $PRIV; do for p in 853 443; do o="$o $(pd "$d" "$1" 1051 "$p") $(pd "$d" "$2" 1051 "$p")"; done; done; echo $o; }
    # what stays in the tunnel: public Private DNS, carrier-grade NAT space,
    # other private-looking ranges, root's and an app's connections to a private address
    others() { echo "$(pd 1.1.1.1 "$1") $(pd 100.64.9.1 "$1") $(pd 172.32.0.1 "$1") $(pd 10.99.0.1 "$1" 0) $(pd 10.99.0.1 "$1" 10123) $(via 10.99.0.1 mark "$1")"; }
    w6() { echo "$1 $1 $1 $1 $1 $1"; }
    w12() { echo "$(w6 "$1") $(w6 "$1")"; }
    # 5016 rules (kernel, wanted, fast) without the AID_DNS-only selector
    nouid() { { ip rule; ip -6 rule; cat "$STATE/rules.want" "$STATE/rules.fast" 2>/dev/null; } | grep -e '^5016:' -e ' pref 5016 ' | grep -vc 'uidrange 1051-1051'; }
    r16() { ip rule | grep "^5016:.*fwmark $1/0xffff " | grep -c "uidrange 1051-1051 "; }
    reset_state; rm -rf "$WGS_IPT_DIR"
    # a second Wi-Fi (netId 106, wlan1, table 1036) and mobile data (netId 108, rmnet8, table 1038)
    ip link add wlan1 type veth peer name wlan1p && ip link set wlan1p up && ip link set wlan1 up
    ip addr add 10.67.0.2/24 dev wlan1; ip route add 10.67.0.0/24 dev wlan1 table 1036; ip route add default via 10.67.0.1 dev wlan1 table 1036
    ip link add rmnet8 type veth peer name rmnet8p && ip link set rmnet8p up && ip link set rmnet8 up
    ip addr add 10.69.0.2/24 dev rmnet8; ip route add 10.69.0.0/24 dev rmnet8 table 1038; ip route add default via 10.69.0.1 dev rmnet8 table 1038
    printf '%s\n' "1036 wlan1" "1038 rmnet8" >> "$WGS_RT_TABLES"
    printf '%s\n' "106 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" "108 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x1006a/0x1ffff iif lo lookup 1036
    ip rule add pref 16000 fwmark 0x1006c/0x1ffff iif lo lookup 1038
    conf "$WGS_DL/wg-PD-1.conf" 203.0.113.94:51820
    ctl import wg-PD-1.conf >/dev/null
    check "before the tunnel: Private DNS on its network (netd's rules)" "$(w6 wlan0) $(w6 wlan1) $(w6 rmnet8)" "$(echo $(for d in $PRIV; do for p in 853 443; do pd "$d" 0x10064 1051 "$p"; done; done) $(for d in $PRIV; do for p in 853 443; do pd "$d" 0x1006a 1051 "$p"; done; done) $(for d in $PRIV; do for p in 853 443; do pd "$d" 0x1006c 1051 "$p"; done; done))"
    ctl up wg-PD-1 >/dev/null
    check "connecting: captured" "handshaking wgs0" "$(st state) $(route_of)"
    check "connecting: Private DNS to a private address stays on both Wi-Fis, mobile data's goes into the tunnel" "$(w12 wlan0) $(w12 wlan1) $(w12 wgs0)" "$(privnet 0x10064 0x64) $(privnet 0x1006a 0x6a) $(privnet 0x1006c 0x6c)"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "up: the tunnel" "up wgs0" "$(st state) $(route_of)"
    check "up: Private DNS to a private address on both Wi-Fis, mobile data's in the tunnel" "$(w12 wlan0) $(w12 wlan1) $(w12 wgs0)" "$(privnet 0x10064 0x64) $(privnet 0x1006a 0x6a) $(privnet 0x1006c 0x6c)"
    check "up: public Private DNS, 100.64/10, other ranges, root, apps stay in the tunnel" "$(w6 wgs0) $(w6 wgs0) $(w6 wgs0)" "$(others 0x10064) $(others 0x1006a) $(others 0x1006c)"
    check "up: three IPv4 5016 rules per Wi-Fi, uid 1051 only, none for mobile data, none for IPv6" "6 3 3 0 6 0" "$(ip rule | grep -c '^5016:') $(r16 0x64) $(r16 0x6a) $(ip rule | grep -c '^5016:.*fwmark 0x6c/') $(ip rule | grep '^5016:' | grep -c 'uidrange 1051-1051') $(ip -6 rule | grep -c '^5016:')"
    check "up: the ranges, by table" "2 2 2 0 3 3" "$(ip rule | grep -c '^5016:.* to 10.0.0.0/8 ') $(ip rule | grep -c '^5016:.* to 172.16.0.0/12 ') $(ip rule | grep -c '^5016:.* to 192.168.0.0/16 ') $(ip rule | grep -c '^5016:.* to 100.64.0.0/10 ') $(ip rule | grep -c '^5016:.*fwmark 0x64/0xffff .*lookup 1028') $(ip rule | grep -c '^5016:.*fwmark 0x6a/0xffff .*lookup 1036')"
    check "up: no 5016 without uidrange 1051-1051" 0 "$(nouid)"
    # netd adds a table's name a moment after the network's first rules: a
    # Wi-Fi whose name is not known yet gets no 5016, and gets it once it is
    sed -i '/^1036 /d' "$WGS_RT_TABLES"; ctl status >/dev/null
    check "Wi-Fi without its table name: no 5016, its Private DNS in the tunnel" "3 0 $(w12 wgs0)" "$(ip rule | grep -c '^5016:') $(r16 0x6a) $(privnet 0x1006a 0x6a)"
    echo "1036 wlan1" >> "$WGS_RT_TABLES"; ctl status >/dev/null
    check "its name known: 5016 at the next tick, not taken for a repair" "6 3 $(w12 wlan1) 0" "$(ip rule | grep -c '^5016:') $(r16 0x6a) $(privnet 0x1006a 0x6a) $(logn 'changed by someone else')"
    w0=$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")
    ctl status >/dev/null; ctl status >/dev/null
    check "up: two more ticks repair nothing" "$w0 0 0" "$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log") $(logn 'changed by someone else') $(logn 'rules check')"
    # networks netd adds while the tunnel captures: fast capture gives a Wi-Fi 5016 at once, mobile data none
    ip link add wlan2 type veth peer name wlan2p && ip link set wlan2p up && ip link set wlan2 up
    ip addr add 10.68.0.2/24 dev wlan2; ip route add 10.68.0.0/24 dev wlan2 table 1037; ip route add default via 10.68.0.1 dev wlan2 table 1037
    ip link add rmnet9 type veth peer name rmnet9p && ip link set rmnet9p up && ip link set rmnet9 up
    ip addr add 10.70.0.2/24 dev rmnet9; ip route add 10.70.0.0/24 dev rmnet9 table 1039; ip route add default via 10.70.0.1 dev rmnet9 table 1039
    printf '%s\n' "1037 wlan2" "1039 rmnet9" >> "$WGS_RT_TABLES"
    printf '%s\n' "107 INTERNET&NOT_RESTRICTED&TRUSTED" "109 INTERNET&NOT_RESTRICTED&TRUSTED" >> "$RUN/networks"
    ip rule add pref 16000 fwmark 0x1006b/0x1ffff iif lo lookup 1037
    ip rule add pref 16000 fwmark 0x1006d/0x1ffff iif lo lookup 1039
    for l in "16000:	from all fwmark 0x1006b/0x1ffff iif lo lookup wlan2" "16000:	from all fwmark 0x1006d/0x1ffff iif lo lookup rmnet9"; do
        $TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"; fast_capture "$1"' fc "$l"
    done
    check "fast capture: the new Wi-Fi's Private DNS stays on it, mobile data's goes into the tunnel" "$(w12 wlan2) $(w12 wgs0) wgs0" "$(privnet 0x1006b 0x6b) $(privnet 0x1006d 0x6d) $(pd 1.1.1.1 0x1006b)"
    check "fast capture: three rules for the Wi-Fi, none for mobile data, uid 1051 only" "3 0 0" "$(grep -c "^-4 rule add pref 5016 iif lo fwmark 0x6b/0xffff uidrange 1051-1051 to .* lookup 1037\$" "$STATE/rules.fast" 2>/dev/null) $(grep -c 'pref 5016 .*fwmark 0x6d/' "$STATE/rules.fast" 2>/dev/null) $(nouid)"
    ctl status >/dev/null
    check "fast capture: the tick keeps them (Android checks them)" "9 $(w12 wlan2) $(w12 wgs0)" "$(ip rule | grep -c '^5016:') $(privnet 0x1006b 0x6b) $(privnet 0x1006d 0x6d)"
    ip rule del pref 16000 fwmark 0x1006b/0x1ffff iif lo lookup 1037
    ip rule del pref 16000 fwmark 0x1006d/0x1ffff iif lo lookup 1039
    ctl status >/dev/null
    check "their rules go with them" "0 6" "$(ip rule | grep -c 'fwmark 0x6[bd]/0xffff') $(ip rule | grep -c '^5016:')"
    ip link del wlan2; ip link del rmnet9; sed -i '/^10[79] /d' "$RUN/networks"; sed -i '/^1037 /d; /^1039 /d' "$WGS_RT_TABLES"
    # no handshake for 5 minutes, kill switch on: the recovery restarts the tunnel, then gives up
    echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"; ctl status >/dev/null
    check "no handshake, kill switch: recovering, still captured" "restart 1/2 handshaking wgs0" "$(st recover) $(st state) $(route_of)"
    check "recovering, kill switch: Private DNS to a private address on the Wi-Fis only" "$(w12 wlan0) $(w12 wlan1) $(w12 wgs0)" "$(privnet 0x10064 0x64) $(privnet 0x1006a 0x6a) $(privnet 0x1006c 0x6c)"
    check "recovering, kill switch: the rules, uid 1051 only" "6 0" "$(ip rule | grep -c '^5016:') $(nouid)"
    tick_until recover failed 14
    check "the recovery gives up: down, kill switch holds" "failed down wgs0" "$(st recover) $(st state) $(route_of)"
    check "down, kill switch: Private DNS to a private address on the Wi-Fis only" "$(w12 wlan0) $(w12 wlan1) $(w12 wgs0)" "$(privnet 0x10064 0x64) $(privnet 0x1006a 0x6a) $(privnet 0x1006c 0x6c)"
    check "down, kill switch: the rest stays in the tunnel" "$(w6 wgs0) $(w6 wgs0)" "$(others 0x10064) $(others 0x1006a)"
    check "down, kill switch: the rules, uid 1051 only" "6 0" "$(ip rule | grep -c '^5016:') $(nouid)"
    # error with the kill switch holding (error_block): no wgs0, blocked
    ctl set ks_error 1 >/dev/null
    mv "$WGS_DATA/tunnels/wg-PD-1.conf" "$RUN/pd1.conf"
    ctl status >/dev/null
    check "error, kill switch: blocked" "error blocked" "$(st state) $(route_of)"
    check "error, kill switch: Private DNS to a private address on the Wi-Fis, mobile data's blocked" "$(w12 wlan0) $(w12 wlan1) $(w12 blocked)" "$(privnet 0x10064 0x64) $(privnet 0x1006a 0x6a) $(privnet 0x1006c 0x6c)"
    check "error, kill switch: the rest blocked" "$(w6 blocked) $(w6 blocked)" "$(others 0x10064) $(others 0x1006a)"
    check "error, kill switch: the rules, uid 1051 only" "6 0" "$(ip rule | grep -c '^5016:') $(nouid)"
    w0=$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log")
    ctl status >/dev/null; ctl status >/dev/null
    check "error, kill switch: two more ticks repair nothing" "$w0 0 0" "$(grep -c 'WARN' "$WGS_DATA/logs/wg-shield.log") $(logn 'changed by someone else') $(logn 'rules check')"
    # someone else removes one: repaired
    ip rule del pref 5016 fwmark 0x64/0xffff uidrange 1051-1051 to 192.168.0.0/16 iif lo lookup 1028
    ctl status >/dev/null
    check "a 5016 rule removed by someone else: repaired" "6 1" "$(ip rule | grep -c '^5016:') $(logn 'changed by someone else')"
    ctl set ks_error 0 >/dev/null; cp "$RUN/pd1.conf" "$WGS_DATA/tunnels/wg-PD-1.conf"
    # kill switch off and not up: not captured, nothing of ours
    ctl status >/dev/null; ctl set killswitch 0 >/dev/null
    check "kill switch off, tunnel down: no 5016" "0 wlan0" "$(ip rule | grep -c '^5016:') $(route_of)"
    ctl set killswitch 1 >/dev/null
    check "kill switch on again: 5016 back" 6 "$(ip rule | grep -c '^5016:')"
    ctl down >/dev/null
    check "down: no 5016 left" "off 0 0" "$(st state) $(ip rule | grep -c '^5016:') $(ip -6 rule | grep -c '^5016:')"
    ip rule del pref 16000 fwmark 0x1006a/0x1ffff iif lo lookup 1036
    ip rule del pref 16000 fwmark 0x1006c/0x1ffff iif lo lookup 1038
    ip link del wlan1; ip link del rmnet8; sed -i '/^106 /d; /^108 /d' "$RUN/networks"; sed -i '/^1036 /d; /^1038 /d' "$WGS_RT_TABLES"
  else
    echo "  skip (uidrange rules need --map-auto)"
  fi
fi

if want rule_selectors; then
    echo "rule_selectors: every rule rules_want and fast_capture make uses only selectors the phone's ip (iproute2 ss171113) knows"
    reset_state; mkdir -p "$STATE"
    printf '%s\n' "1036 wlan1" "1037 wlan2" "1038 rmnet8" "1039 rmnet9" >> "$WGS_RT_TABLES"
    cat > "$RUN/rules_all.sh" <<'EOF'
. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"
mkdir -p "$STATE"
echo "1073 10050" > "$STATE/exempt_uids"
echo 10123 > "$STATE/gpay_uid"
n=$(mono_now); printf '4 192.0.2.10 %s\n6 2001:db8::10 %s\n' "$n" "$n" > "$STATE/gpay"
S_GPAY=1; DEF=1028; DEFN=1028; NID=0x64; LOCALT=1099; LOCALTN=1099
# every state rules_want knows: the default network a Wi-Fi or mobile data,
# other networks of both kinds, IPv4 / IPv6 / no endpoint, IPv6 in the
# tunnel or not, capture or not, Google Pay's IPv6 around or unreachable
for d in "0x64:1028" "0x6c:1038"; do NID=${d%%:*}; DEF=${d#*:}; DEFN=$DEF
for EXTRA in "" "0x6a:1036 0x6c:1038"; do
for g in 0 1; do gpay_net6() { [ "$g" = 1 ]; }
for T_EPIP in 203.0.113.5 2001:db8::5 ""; do
for V6ON in 0 1; do for c in 0 1; do gpay_rules "$c"; rules_want "$c"; done; done
done; done; done; done
# fast_capture, tunnel captures, IPv6 in the tunnel or not; ip_batch prints instead
ip_batch() { cat "$1"; }
for v in 0 1; do
    echo "1028|0x64|1099|203.0.113.5|1|97|$v|||" > "$STATE/rules.key"
    for l in "16000:	from all fwmark 0x1006b/0x1ffff iif lo lookup wlan2" "16000:	from all fwmark 0x1006d/0x1ffff iif lo lookup rmnet9" "16000:	from all fwmark 0x1006b/0x1ffff iif lo lookup 1037"; do fast_capture "$l"; done
done
EOF
    out=$($TSH "$RUN/rules_all.sh" 2>&1)
    # bad LINES - lines whose words after "rule add" are not "<selector or
    # action> <value>" / a flag from `ip rule help` of iproute2 ss171113
    bad() {
        printf '%s\n' "$1" | awk '
            BEGIN { split("from to tos fwmark iif oif pref uidrange lookup suppress_prefixlength", v, " "); for (i in v) val[v[i]] = 1
                    split("not l3mdev unreachable", f, " "); for (i in f) flag[f[i]] = 1 }
            NF == 0 { next }
            ($1 != "-4" && $1 != "-6") || $2 != "rule" || $3 != "add" { print; next }
            { for (i = 4; i <= NF; i++) { if ($i in flag) continue; if (($i in val) && i < NF) { i++; continue }; print; next } }'
    }
    check "lines made: every family and rule kind" "yes yes yes yes yes yes yes yes" "$(for p in 5000 5010 5011 5012 5013 5014 5015 5016; do printf '%s\n' "$out" | grep -q " pref $p " && echo yes || echo no; done | tr '\n' ' ' | sed 's/ $//')"
    check "every line uses only selectors the phone's ip knows" "" "$(bad "$out" | head -n 3)"
    check "5016: uid 1051 only, Wi-Fi tables only" "0 0" "$(printf '%s\n' "$out" | grep ' pref 5016 ' | grep -vc 'uidrange 1051-1051') $(printf '%s\n' "$out" | grep ' pref 5016 ' | grep -c -e 'fwmark 0x6c/' -e 'fwmark 0x6d/' -e 'lookup 1038' -e 'lookup 1039')"
    check "the check itself refuses ipproto and dport" "2" "$(bad "-4 rule add pref 5016 iif lo ipproto tcp lookup 1028
-4 rule add pref 5016 iif lo dport 853 lookup 1028
-4 rule add pref 5016 iif lo uidrange 1051-1051 to 10.0.0.0/8 lookup 1028" | grep -c .)"
    sed -i '/^1036 /d; /^1037 /d; /^1038 /d; /^1039 /d' "$WGS_RT_TABLES"
    rm -f "$RUN/rules_all.sh"
fi


if want action_toggle; then
    echo "action_toggle: the manager's Action button turns the tunnel off, then the last one on again; switch NAME is up NAME"
    reset_state
    conf "$WGS_DL/wg-AC-1.conf" 203.0.113.221:51820; conf "$WGS_DL/wg-AC-2.conf" 203.0.113.222:51820
    ctl import wg-AC-1.conf >/dev/null; ctl import wg-AC-2.conf >/dev/null
    date +%s > "$STATE/fake_hs"; ctl up wg-AC-1 >/dev/null
    check "precondition: up" up "$(st state)"
    out=$(ctl switch wg-AC-2)
    check "switch NAME = up NAME" "wg-AC-2 wg-AC-2 up" "$(echo "$out" | sed -n 's/^tunnel=//p') $(setting ACTIVE) $(st state)"
    out=$($TSH "$MOD/action.sh" 2>&1)
    check "Action, on: off, direct connection" "1 1 off wlan0" "$(echo "$out" | grep -c '^Turning the tunnel off') $(echo "$out" | grep -c '^Off - direct connection$') $(st state) $(route_of)"
    out=$($TSH "$MOD/action.sh" 2>&1)
    check "Action, off: the last tunnel (not the first) on again" "1 1 up wgs0 wg-AC-2" "$(echo "$out" | grep -c '^Turning the tunnel on') $(echo "$out" | grep -c '^Protected: wg-AC-2 (handshake ') $(st state) $(route_of) $(setting ACTIVE)"
    ctl down >/dev/null
    # not up: the Action button says why in words, not as a status token
    # (an IPv6 server, and this fake phone has no IPv6)
    conf "$WGS_DL/wg-AC-6.conf" '[2001:db8::1]:51820'; ctl import wg-AC-6.conf >/dev/null
    ctl up wg-AC-6 >/dev/null; ctl down >/dev/null
    out=$($TSH "$MOD/action.sh" 2>&1)
    check "Action, an error: the reason in words" "error endpoint_needs_ipv6 1 0" "$(st state) $(st reason) $(echo "$out" | grep -cxF 'Error: the server address is IPv6 - this network has no IPv6, or IPv6 is off on this phone') $(echo "$out" | grep -c 'endpoint_needs_ipv6')"
    ctl up wg-AC-2 >/dev/null; ctl down >/dev/null
    # no handshake yet and no network: connecting, it waits for a network
    rm -f "$STATE/fake_hs"
    ip rule del pref 31000; ip rule del pref 16000
    out=$($TSH "$MOD/action.sh" 2>&1)
    check "Action, connecting with no network: the reason in words, on the card too" "handshaking no_network 1 1" "$(st state) $(st reason) $(echo "$out" | grep -cxF 'Connecting: no network yet - wg-AC-2 starts when one is up') $(sed -n 's/^description=.*Status: //p' "$MOD/module.prop" | grep -cxF '🟡 No network yet · wg-AC-2 starts when one is up')"
    ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ctl down >/dev/null
    # the last handshake long ago and no network: down (recovery waits for a network)
    echo $(( $(date +%s) - 1000 )) > "$STATE/fake_hs"
    ip rule del pref 31000; ip rule del pref 16000
    out=$($TSH "$MOD/action.sh" 2>&1)
    check "Action, down: the reason in words" "down no_network 1" "$(st state) $(st reason) $(echo "$out" | grep -cxF 'Tunnel down: no network')"
    check "card, down: the reason in words" 1 "$(sed -n 's/^description=.*Status: //p' "$MOD/module.prop" | grep -cxF '🔴 Tunnel down: no network · internet blocked (kill switch)')"
    ctl set killswitch 0 >/dev/null; ctl status >/dev/null
    check "card, down with the kill switch off: the reason in words" "down 1" "$(st state) $(sed -n 's/^description=.*Status: //p' "$MOD/module.prop" | grep -cxF '🔴 Tunnel down: no network · direct connection')"
    ctl set killswitch 1 >/dev/null
    ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ctl down >/dev/null
    if [ "${WGS_UIDS:-}" = 1 ]; then
        date +%s > "$STATE/fake_hs"
        ip rule add pref 13000 fwmark 0x0/0x20000 iif lo uidrange 10000-19999 lookup 1028
        out=$($TSH "$MOD/action.sh" 2>&1)
        check "Action, an Android VPN: paused, in words" "paused android_vpn 1" "$(st state) $(st reason) $(echo "$out" | grep -cxF 'Paused: another VPN is active')"
        ip rule del pref 13000
        ctl down >/dev/null
    fi
fi

if want trust_wifi; then
    echo "trust_wifi: on a Wi-Fi named in ctl trust the tunnel is off (no kill switch, nothing of ours left); anywhere else it stays on"
    reset_state; rm -f "$RUN/cmd.log" "$RUN/wifi_status"
    # cmd wifi status as root on Android 12+ (AOSP WifiShellCommand printStatus /
    # printWifiInfo): a block per Wi-Fi client, headed with
    # ConcreteClientModeManager.toString(), then WifiInfo.getSSID() - the name
    # in quotes, hex without quotes, or <unknown ssid>. wifi_st IFACE SSID ("-": not connected)
    wifi_st() {
        {
            echo "Wifi is enabled"; echo "Wifi scanning is always available"
            echo "==== ClientModeManager instance: ConcreteClientModeManager{id=7 iface=$1 role=ROLE_CLIENT_PRIMARY} ===="
            if [ "$2" = - ]; then echo "Wifi is not connected"
            else
                printf 'Wifi is connected to %s\n' "$2"
                printf 'WifiInfo: SSID: %s, BSSID: 02:00:00:00:00:00, MAC: 02:00:00:00:00:00, IP: /192.168.1.50, Security type: 2, Supplicant state: COMPLETED, Wi-Fi standard: 11ax, RSSI: -50, Link speed: 866Mbps, Frequency: 5180MHz\n' "$2"
                echo "successfulTxPackets: 120"; echo "successfulRxPackets: 340"
                echo "NetworkCapabilities: [ Transports: WIFI Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED ]"
            fi
        } > "$RUN/wifi_status"
    }
    ours() { { ip rule; ip -6 rule; } | grep -cE '^(499[0-9]|50[0-9][0-9]):'; }
    wcalls() { cat "$RUN/cmd.log" 2>/dev/null | grep -c '^wifi status$'; }
    chains() { cat "$WGS_IPT_DIR/nat" "$WGS_IPT_DIR/filter" "$WGS_IPT_DIR/v6/nat" "$WGS_IPT_DIR/v6/filter" 2>/dev/null | grep -c 'wgs_'; }
    desc() { sed -n 's/^description=.*Status: //p' "$MOD/module.prop"; }
    conf "$WGS_DL/wg-TW-1.conf" 203.0.113.231:51820; ctl import wg-TW-1.conf >/dev/null
    date +%s > "$STATE/fake_hs"; ctl up wg-TW-1 >/dev/null
    wifi_st wlan0 '"Home Net"'
    ctl status >/dev/null; ctl poll >/dev/null
    check "no trusted name: up, Android not asked for the Wi-Fi name, no status key, our chains there" "up 0 0 yes" "$(st state) $(wcalls) $(grep -c '^trusted_wifi=' "$STATE/status") $([ "$(chains)" -gt 0 ] && echo yes || echo no)"
    # on the trusted Wi-Fi: off, every rule, route and link of ours gone
    out=$(ctl trust add 'Home Net')
    check "trust add: on that Wi-Fi the tunnel is off, the reason and the name in the status" "1 paused trusted_wifi Home Net" "$(echo "$out" | kv ok) $(st state) $(st reason) $(st trusted_wifi)"
    check "trusted: direct, no rule 4990-5099, tables 51820/51821 empty, no wgs0" "wlan0 0  no" "$(route_of) $(ours) $(ip route show table 51820 2>/dev/null; ip -6 route show table 51820 2>/dev/null; ip route show table 51821 2>/dev/null) $(ip link show wgs0 >/dev/null 2>&1 && echo yes || echo no)"
    check "trusted: no wgs_ chain or jump left (nat, filter, IPv6)" 0 "$(chains)"
    check "trusted: the card names the Wi-Fi" "⏸️ Off on trusted Wi-Fi Home Net · direct connection" "$(desc)"
    check "trusted list: stored 0600, one line, the name as hex and as typed" "600 1 486f6d65204e6574 Home Net" "$(stat -c %a "$WGS_DATA/trusted_wifi") $(grep -c . "$WGS_DATA/trusted_wifi") $(cat "$WGS_DATA/trusted_wifi")"
    check "trust list and poll" "1 trusted=Home Net tw=486f6d65204e6574" "$(ctl trust list | kv count) $(ctl trust list | grep '^trusted=') $(ctl poll | grep '^tw=')"
    n0=$(wcalls); ctl status >/dev/null
    check "trusted: the name is asked again at every tick" "$((n0 + 1)) paused" "$(wcalls) $(st state)"
    # the Action button: off, then on again - on the trusted Wi-Fi it stays off and says why
    $TSH "$MOD/action.sh" >/dev/null 2>&1
    out=$($TSH "$MOD/action.sh" 2>&1)
    check "Action on a trusted Wi-Fi: saved as on, off here, in words" "wg-TW-1 paused 1" "$(setting ACTIVE) $(st state) $(echo "$out" | grep -cxF 'Off on trusted Wi-Fi Home Net - direct connection; the tunnel starts on other networks')"
    out=$(ctl up wg-TW-1)
    check "ctl up on a trusted Wi-Fi: the tunnel stays off there" "1 paused trusted_wifi wlan0" "$(echo "$out" | kv ok) $(st state) $(st reason) $(route_of)"
    # a pause by you and off win
    ctl pause 5 >/dev/null
    check "pause wins over trusted Wi-Fi" "paused user" "$(st state) $(st reason)"
    ctl resume >/dev/null
    check "resume: trusted again" "paused trusted_wifi" "$(st state) $(st reason)"
    ctl down >/dev/null
    check "down wins: off, no status key" "off 0" "$(st state) $(grep -c '^trusted_wifi=' "$STATE/status")"
    ctl up wg-TW-1 >/dev/null
    # another Wi-Fi name on the same network (the same netd rules): back up at the next tick, kill switch back
    wifi_st wlan0 '"Other Net"'; date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "another Wi-Fi: up at the next tick, through the tunnel" "up wgs0" "$(st state) $(route_of)"
    check "another Wi-Fi: rules back (capture 5020-5022), chains back, no status key" "yes yes 0" "$([ "$(ip rule | grep -cE '^502[0-2]:')" -gt 0 ] && echo yes || echo no) $([ "$(chains)" -gt 0 ] && echo yes || echo no) $(grep -c '^trusted_wifi=' "$STATE/status")"
    echo $(( $(date +%s) - 1000 )) > "$STATE/fake_hs"; ctl status >/dev/null; ctl status >/dev/null
    check "another Wi-Fi, tunnel without a handshake: the kill switch holds (into the tunnel, not direct)" "not-up wgs0" "$(case "$(st state)" in down|handshaking) echo not-up ;; *) st state ;; esac) $(route_of)"
    date +%s > "$STATE/fake_hs"
    # not a match: each asks Android (the cache of a miss dropped first) and stays on
    tw_miss() {
        rm -f "$STATE/wifi_no"; _n=$(wcalls); ctl status >/dev/null
        check "not trusted: $1" "up wgs0 $((_n + 1))" "$(st state) $(route_of) $(wcalls)"
    }
    wifi_st wlan0 '"Home Net 5G"'; tw_miss "a longer name (no substring match)"
    wifi_st wlan0 '"Home"'; tw_miss "a shorter name"
    wifi_st wlan0 '"home net"'; tw_miss "other case"
    wifi_st wlan0 '<unknown ssid>'; tw_miss "<unknown ssid> (Android keeps the name back)"
    wifi_st wlan0 '486f6d65204e6574'; tw_miss "the name as hex (no UTF-8 name)"
    wifi_st wlan0 '""'; tw_miss "an empty name"
    wifi_st wlan0 -; tw_miss "Wi-Fi not connected"
    wifi_st wlan1 '"Home Net"'; tw_miss "the trusted name on another Wi-Fi interface than the default network"
    printf '%s\n' "Wifi is enabled" "Wifi scanning is always available" 'Wifi is connected to "Home Net"' 'WifiInfo: SSID: "Home Net", Supplicant state: COMPLETED' > "$RUN/wifi_status"
    tw_miss "Android 11's output (no ClientModeManager header, no interface)"
    printf '%s\n' "Wifi is enabled" "Wifi scanning is always available" "==== Primary ClientModeManager instance ====" 'Wifi is connected to "Home Net"' 'WifiInfo: SSID: "Home Net", Supplicant state: COMPLETED' > "$RUN/wifi_status"
    tw_miss "the non-root output (no interface)"
    rm -f "$RUN/wifi_status"; tw_miss "no output"
    # a name that is no UTF-8 is printed as its bytes in hex, without quotes: a typed name that looks the same never matches
    ctl trust add 'fffe' >/dev/null; wifi_st wlan0 'fffe'; tw_miss "a no-UTF-8 name (fffe) against the typed name fffe"
    ctl trust del 'fffe' >/dev/null
    # the bytes ff fe themselves (a name that is no UTF-8): poll's tw= is the hex
    # alone, also where sed reads text as UTF-8 (GNU sed, a UTF-8 locale)
    ctl trust add "$(printf '\377\376')" >/dev/null
    check "a no-UTF-8 name: poll gives tw=fffe, nothing after it" "1 1" "$(LC_ALL=C.UTF-8 ctl poll | grep -ac '^tw=fffe') $(LC_ALL=C.UTF-8 ctl poll | grep -acx 'tw=fffe')"
    ctl trust del "$(printf '\377\376')" >/dev/null
    rm -f "$STATE/wifi_no"; WGS_CMD="$RUN/no-cmd" ctl status >/dev/null
    check "not trusted: cmd missing" "up wgs0" "$(st state) $(route_of)"
    # a cmd that hangs: stopped after WGS_WIFI_WAIT s, the tunnel stays on
    printf '#!/bin/sh\nsleep 20\n' > "$FAKES/cmd-hang"; chmod 755 "$FAKES/cmd-hang"
    rm -f "$STATE/wifi_no"; t0=$(date +%s)
    WGS_CMD="$FAKES/cmd-hang" WGS_WIFI_WAIT=1 ctl status >/dev/null
    check "not trusted: cmd hangs - stopped within the wait, up" "yes up" "$([ $(( $(date +%s) - t0 )) -le 5 ] && echo yes || echo no) $(st state)"
    pkill -f "$FAKES/cmd-hang" 2>/dev/null
    # a miss is not asked again at once (the next tick within 10 s), a change of the list is
    wifi_st wlan0 '"Home Net"'; _n=$(wcalls); ctl status >/dev/null
    check "a miss is kept for a while: not asked, still up" "$_n up" "$(wcalls) $(st state)"
    ctl trust add 'Spare' >/dev/null
    check "a list change asks at once: trusted" "paused trusted_wifi Home Net" "$(st state) $(st reason) $(st trusted_wifi)"
    ctl trust del 'Spare' >/dev/null
    # a miss kept from before a reboot: its time is the old uptime, later than
    # the new one - the boot drops it, the trusted Wi-Fi counts at once
    wifi_st wlan0 '"Other Net"'; rm -f "$STATE/wifi_no"; ctl status >/dev/null
    sed -i '2s/.*/99999999/' "$STATE/wifi_no"; wifi_st wlan0 '"Home Net"'
    $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1; ctl status >/dev/null
    check "a miss cached before a reboot: dropped at boot, trusted at once" "paused trusted_wifi" "$(st state) $(st reason)"
    # a miss is asked again after NETS_RECHECK (10 s), and at once on another
    # network of the same interface (a new netId)
    wifi_st wlan0 '"Other Net"'; rm -f "$STATE/wifi_no"; ctl status >/dev/null; wifi_st wlan0 '"Home Net"'; ctl status >/dev/null
    b=$(st state)
    sed -i "2s/.*/$(( $(cut -d. -f1 /proc/uptime) - 11 ))/" "$STATE/wifi_no"; ctl status >/dev/null
    check "a miss 11 s old: asked again, trusted" "up paused trusted_wifi" "$b $(st state) $(st reason)"
    wifi_st wlan0 '"Other Net"'; rm -f "$STATE/wifi_no"; ctl status >/dev/null; wifi_st wlan0 '"Home Net"'
    ip rule del pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028; ip rule add pref 16000 fwmark 0x10065/0x1ffff iif lo lookup 1028
    ctl status >/dev/null
    check "a miss on another netId of wlan0: asked at once, trusted" "paused trusted_wifi" "$(st state) $(st reason)"
    ip rule del pref 16000 fwmark 0x10065/0x1ffff iif lo lookup 1028; ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ctl status >/dev/null
    # names whose hex is digits only (Guest WiFi 1 / 2): compared as text, not as numbers
    ctl trust del 'Home Net' >/dev/null
    wifi_st wlan0 '"Guest WiFi 2"'; ctl trust add 'Guest WiFi 1' >/dev/null
    check "digits-only hex: Guest WiFi 2 is not Guest WiFi 1" "up wgs0" "$(st state) $(route_of)"
    ctl trust add 'Guest WiFi 2' >/dev/null
    check "digits-only hex: both listed, Guest WiFi 2 trusted" "2 paused Guest WiFi 2" "$(ctl trust list | kv count) $(st state) $(st trusted_wifi)"
    ctl trust del 'Guest WiFi 2' >/dev/null
    check "digits-only hex: deleting one keeps the other" "1 trusted=Guest WiFi 1 up" "$(ctl trust list | kv count) $(ctl trust list | grep '^trusted=') $(st state)"
    ctl trust del 'Guest WiFi 1' >/dev/null; wifi_st wlan0 '"Home Net"'; ctl trust add 'Home Net' >/dev/null
    # mobile data the default network, the Wi-Fi still connected: stays on
    ip link add rmnet7 type veth peer name rmnet7p && ip link set rmnet7p up && ip link set rmnet7 up
    ip addr add 10.67.0.2/24 dev rmnet7
    ip route add 10.67.0.0/24 dev rmnet7 table 1037; ip route add default via 10.67.0.1 dev rmnet7 table 1037
    echo "1037 rmnet7" >> "$WGS_RT_TABLES"
    ip rule add pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1037
    ip rule del pref 31000; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1037
    ctl status >/dev/null
    check "mobile data the default (Wi-Fi connected to the trusted name): stays on" "up wgs0" "$(st state) $(route_of)"
    ip rule del pref 31000; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip rule del pref 16000 fwmark 0x10067/0x1ffff iif lo lookup 1037
    ip link del rmnet7; sed -i '/^1037 /d' "$WGS_RT_TABLES"
    ctl status >/dev/null
    check "Wi-Fi the default again: off" "paused trusted_wifi" "$(st state) $(st reason)"
    # no network: nothing asked, the kill switch as always
    ip rule del pref 31000; ip rule del pref 16000; _n=$(wcalls)
    echo $(( $(date +%s) - 1000 )) > "$STATE/fake_hs"; ctl status >/dev/null
    check "no network: not trusted, not asked, the kill switch holds" "down $_n wgs0" "$(st state) $(wcalls) $(route_of)"
    ip rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    # names: quotes, $, backquote, ;, spaces, =, unicode and a newline - stored and matched byte for byte
    for nm in "a'b\"c\$d\`e;f g" 'k=v' 'Café ☕ Wi-Fi' "$(printf 'two\nlines')"; do
        ctl trust del 'Home Net' >/dev/null 2>&1; wifi_st wlan0 "\"$nm\""; ctl trust add "$nm" >/dev/null
        check "name $(printf '%s' "$nm" | tr '\n' ' '): trusted, listed once" "paused 1" "$(st state) $(ctl trust list | kv count)"
        ctl trust del "$nm" >/dev/null
        check "name $(printf '%s' "$nm" | tr '\n' ' '): removed, up again" "up 0" "$(st state) $(ctl trust list | kv count)"
    done
    check "the last name removed: no list file" no "$([ -e "$WGS_DATA/trusted_wifi" ] && echo yes || echo no)"
    check "refused: 33 bytes, <unknown ssid>, empty, del of a name not listed" "0 0 0 0" "$(ctl trust add 123456789012345678901234567890123 | kv ok) $(ctl trust add '<unknown ssid>' | kv ok) $(ctl trust add '' | kv ok) $(ctl trust del 'Nope' | kv ok)"
    check "32 bytes taken" 1 "$(ctl trust add 12345678901234567890123456789012 | kv ok)"
    ctl trust del 12345678901234567890123456789012 >/dev/null
    # the lock busy: nothing changes
    sleep 120 & holder=$!
    mkdir "$STATE/lock" && echo "$holder" > "$STATE/lock/pid"
    out=$($TSH -c "sleep() { :; }; . \"\$WGS_MODDIR/ctl.sh\"" ctl trust add 'Home Net' 2>&1)
    rm -rf "$STATE/lock"; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
    check "lock busy: trust add refused, nothing saved" "0 no" "$(echo "$out" | kv ok) $([ -e "$WGS_DATA/trusted_wifi" ] && echo yes || echo no)"
    # the report leaves the names out
    wifi_st wlan0 '"Home Net"'; ctl trust add 'Home Net' >/dev/null
    check "report and log: the count, no name (the status says it is hidden)" "paused 1 0 1" "$(st state) $(ctl diag | grep -c '^== trusted Wi-Fi: 1 name(s), not shown$') $(ctl diag | grep -c 'Home Net') $(ctl diag | grep -cxF 'trusted_wifi=(name hidden)')"
    # the watchdog: leaving the trusted Wi-Fi (netd's rules change) brings the tunnel back without a command;
    # its ticks 60 s apart (no fast ticks), so only ip monitor's wake can do it within 5 s
    WGS_FAST=0 WGS_TICK=60 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 &
    _w=0; while [ ! -s "$STATE/monitor.pid" ] && [ "$_w" -lt 50 ]; do sleep 0.1; _w=$((_w + 1)); done
    wd=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    check "watchdog on the trusted Wi-Fi: off" "paused trusted_wifi" "$(st state) $(st reason)"
    wifi_st wlan0 -
    ip rule del pref 31000; ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    _w=0; while [ "$(st state)" != up ] && [ "$_w" -lt 50 ]; do sleep 0.1; _w=$((_w + 1)); done
    check "watchdog: the Wi-Fi left, netd's rule changed - up within 5 s through the tunnel (woken by ip monitor)" "up wgs0" "$(st state) $(route_of)"
    [ -n "$wd" ] && kill "$wd" 2>/dev/null
    _w=0; while kill -0 "$wd" 2>/dev/null && [ "$_w" -lt 50 ]; do sleep 0.1; _w=$((_w + 1)); done
    m=$(cat "$STATE/monitor.pid" 2>/dev/null); [ -n "$m" ] && kill "$m" 2>/dev/null
    ctl down >/dev/null; rm -f "$RUN/wifi_status"
fi

if want tunfile; then
    echo "tunfile: what wg / awg is given from a tunnel file, and what a switch leaves on wgs0 (app list, empty I2-I5, keepalive 0, MTU, AmneziaWG values)"
    reset_state
    # the real path of tunnel_ensure (setconf is called) on a veth. wg / awg
    # read the file by the rules of config.c (wireguard-tools, amneziawg-tools):
    # '#' starts a comment, a line is a section or "Key=value" with a known key
    # and a value that is not empty and fits; anything else is refused, exit 1.
    # What awg set stays on the link (its ifindex) until it is set again or the
    # link goes, as in the kernel. A keepalive renews the handshake, without
    # one it stays as old as it is
    TF="$RUN/tf"; rm -rf "$TF"; mkdir -p "$TF/awgsys"; echo 3.1 > "$TF/awgsys/version"
    cat > "$TF/wg" <<'EOF'
#!/bin/sh
D=${0%/*}; me=${0##*/}
case "$1" in
    setconf)
        cp "$3" "$D/given.$2"
        echo "$me $2 $(@IP@ rule | sed -n 's/^5000:.* to \([0-9.]*\) .*/\1/p' | tr '\n' ' ')" >> "$D/calls"
        dev="$D/dev.$(@IP@ -o link show dev "$2" | cut -d: -f1)"; touch "$dev"
        awk -v awg="$me" -v dev="$dev" -v kaf="$D/ka.$2" '
            function num(v, max) { return v ~ /^[0-9]+$/ && v + 0 <= max }
            function rng(v, max, a, n) { n = split(v, a, "-"); return n == 1 ? num(v, max) : (n == 2 && num(a[1], max) && num(a[2], max)) }
            function key(v) { return length(v) == 44 && v ~ /^[A-Za-z0-9+\/]+=$/ }
            BEGIN { while ((getline x < dev) > 0) { i = index(x, "="); have[substr(x, 1, i - 1)] = substr(x, i + 1) } close(dev) }
            { sub(/#.*/, ""); raw = $0; gsub(/[ \t\r]/, ""); if ($0 == "") next; l = tolower($0) }
            l == "[interface]" || l == "[peer]" { s = l; next }
            {
                i = index($0, "="); k = tolower(substr($0, 1, i - 1)); v = substr($0, i + 1); ok = 0
                if (i > 1 && v != "") {
                    if (s == "[interface]") {
                        if (k == "privatekey") ok = key(v)
                        else if (k == "listenport") ok = num(v, 65535)
                        else if (k == "fwmark") ok = (tolower(v) == "off" || v ~ /^(0x[0-9a-fA-F]+|[0-9]+)$/)
                        else if (awg == "awg") {
                            if (k ~ /^(jc|jmin|jmax|s[1-4])$/) ok = num(v, 65535)
                            else if (k ~ /^h[1-4]$/) ok = rng(v, 4294967295)
                            else if (k == "headerprotectionkey") ok = key(v)
                            # the spaces inside I1-I5 stay only when the line begins with the key
                            else if (k ~ /^i[1-5]$/) { ok = 1; if (tolower(substr(raw, 1, 2)) == k) { v = raw; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t\r]+$/, "", v) } }
                            if (ok) have[k] = v
                        }
                    } else if (s == "[peer]") {
                        if (k == "publickey" || k == "presharedkey") ok = key(v)
                        else if (k == "allowedips" || k == "endpoint") ok = 1
                        else if (k == "persistentkeepalive") { ok = (tolower(v) == "off" || num(v, 65535) || (awg == "awg" && rng(v, 65535))); ka = v }
                        else if (awg == "awg" && k == "advancedsecurity") ok = (tolower(v) ~ /^(on|off|0|1)$/)
                    }
                }
                if (!ok) { printf "Line unrecognized: `%s\047\nConfiguration parsing error\n", $0 > "/dev/stderr"; bad = 1; exit 1 }
            }
            END {
                if (bad) exit 1
                print ka + 0 > kaf
                printf "" > dev; for (k in have) print k "=" have[k] > dev
            }' "$3" || exit 1
        if [ "$(cat "$D/ka.$2")" -gt 0 ]; then date +%s > "$D/hs.$2"; else echo 0 > "$D/hs.$2"; fi ;;
    show)
        case "$3" in
            latest-handshakes)
                [ "$(cat "$D/ka.$2" 2>/dev/null || echo 0)" -gt 0 ] && echo $(( $(date +%s) - 30 )) > "$D/hs.$2"
                printf 'BBBB=\t%s\n' "$(cat "$D/hs.$2" 2>/dev/null || echo 0)" ;;
            transfer) printf 'BBBB=\t1000\t1000\n' ;;
            peers) echo "BBBB=" ;;
        esac ;;
esac
exit 0
EOF
    # ip: "type wireguard" is a veth; the changes to links are noted; while
    # $TF/probe is there every change is followed by a look at where IPv4 and
    # IPv6 (unbound or bound to the Wi-Fi) leave
    cat > "$TF/ip" <<'EOF'
#!/bin/sh
D=${0%/*}
case "$1 $2" in "link add"|"link del"|"link set") echo "$* | $(@IP@ rule | sed -n 's/^5000:.* to \([0-9.]*\) .*/\1/p' | tr '\n' ' ')" >> "$D/iplog" ;; esac
all="$*"
for x do shift; case "$x" in wireguard|amneziawg) x=veth ;; esac; set -- "$@" "$x"; done
@IP@ "$@"; rc=$?
[ -f "$D/probe" ] || exit $rc
case " $all " in
    *" add "*|*" del "*|*" set "*|*" replace "*|*" flush "*|*" -batch "*)
        for a in "-6 route get 2001:db8::99" "-6 route get 2001:db8::99 mark 0x10064" "route get 192.0.2.99" "route get 192.0.2.99 mark 0x10064"; do
            @IP@ $a 2>&1 | head -n 1 | grep -q 'dev wlan0' && echo "$a after: $all" >> "$D/leaks"
        done
        echo x >> "$D/probed" ;;
esac
exit $rc
EOF
    sed -i "s#@IP@#$REALIP#g" "$TF/wg" "$TF/ip"
    cp "$TF/wg" "$TF/awg"; chmod 755 "$TF/wg" "$TF/awg" "$TF/ip"
    # a busybox whose nslookup finds every name at 203.0.113.80
    cat > "$TF/bb" <<'EOF'
#!/bin/sh
case "$1" in
    timeout) shift 2; exec "$@" ;;
    nslookup) printf 'Server:\t\t%s\nAddress:\t%s:53\n\nName:\t%s\nAddress: 203.0.113.80\n' "$3" "$3" "$2" ;;
    *) exit 127 ;;
esac
EOF
    chmod 755 "$TF/bb"
    tf_ip0=$WGS_IP
    unset WGS_LINKTYPE
    export WGS_IP="$TF/ip" WGS_WG="$TF/wg" WGS_AWG="$TF/awg" WGS_AWG_SYS="$TF/awgsys"

    K0=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
    AWGB='Jc = 4\nJmin = 40\nJmax = 70\nS1 = 50\nS2 = 60\nH1 = 11\nH2 = 12\nH3 = 13\nH4 = 14'
    tf_conf() {  # tf_conf NAME LAST-OCTET [INTERFACE-LINES [PEER-LINES]] (\n between lines): the export, not imported
        conf "$WGS_DL/$1.conf" "203.0.113.$2:51820"
        [ -z "${3:-}" ] || sed -i "s/^DNS = .*/&\n$3/" "$WGS_DL/$1.conf"
        [ -z "${4:-}" ] || printf "$4\n" >> "$WGS_DL/$1.conf"
    }
    tf_new() { tf_conf "$@"; ctl import "$1.conf" | head -n 1; }
    tf_state() { echo "$(st state)$( [ -z "$(st reason)" ] || echo " ($(st reason))")"; }
    tf_mtu() { "$REALIP" -o link show wgs0 2>/dev/null | sed -n 's/.* mtu \([0-9]*\) .*/\1/p'; }
    tf_idx() { "$REALIP" -o link show dev wgs0 2>/dev/null | cut -d: -f1; }
    tf_ka() { grep -i '^[[:space:]]*persistentkeepalive' "$TF/given.wgs0" | sed 's/[[:space:]]//g; s/#.*//; s/.*=//' | tr '\n' ' ' | sed 's/ $//'; }   # every keepalive wg was given
    # what is set on wgs0, without what is the same as not set (0, H1-H4 = 1-4, no key)
    tf_vals() { grep -vE "^((jc|jmin|jmax|s[1-4])=0|h1=1|h2=2|h3=3|h4=4|headerprotectionkey=$K0)\$" "$TF/dev.$(tf_idx)" | sort | tr '\n' ' '; }
    tf_val() { tf_vals | tr ' ' '\n' | grep -E "^($1)=" | tr '\n' ' '; }
    tf_v6of() { r=$("$REALIP" -6 route get 2001:db8::99 2>&1 | head -n 1); case "$r" in *"dev wgs0"*) echo wgs0 ;; *"dev wlan0"*) echo wlan0 ;; *) echo blocked ;; esac; }

    # ---- B5: a line wg does not know, or one with nothing behind the "=" ----
    out=$(tf_new wg-TF-1 11 'ExcludedApplications = com.example.bank, com.example.tv')
    ctl up wg-TF-1 >/dev/null
    check "app list (ExcludedApplications): the tunnel is up, apps go through it" "up wgs0" "$(tf_state) $(route_of)"
    check "app list (ExcludedApplications): the import says it is not used" 1 "$(echo "$out" | grep -ciE 'notes=.*ignored:[a-z,]*excludedapplications')"
    out=$(tf_new wg-TF-2 12 'includedapplications=com.example.mail\nTable = off')
    ctl up wg-TF-2 >/dev/null
    check "app list (IncludedApplications, small letters, no spaces): up, through the tunnel" "up wgs0" "$(tf_state) $(route_of)"
    check "app list (IncludedApplications) beside Table: the import names both" "1 1" "$(echo "$out" | grep -ciE 'notes=.*ignored:[a-z,]*includedapplications') $(echo "$out" | grep -ciE 'notes=.*ignored:[a-z,]*table')"
    # a file that lies in tunnels/ already, from an import by an earlier version
    ctl down >/dev/null
    tf_conf wg-TF-3 13 'ExcludedApplications = com.example.bank' 'PersistentKeepalive = 25'
    ( umask 077; cp "$WGS_DL/wg-TF-3.conf" "$WGS_DATA/tunnels/" )
    ctl up wg-TF-3 >/dev/null
    check "app list in a file imported earlier: up, through the tunnel" "up wgs0" "$(tf_state) $(route_of)"
    ctl down >/dev/null
    ctl remove wg-TF-1 >/dev/null; ctl remove wg-TF-2 >/dev/null
    : > "$TF/calls"
    WGS_TEST_HS_MAX=2 ctl test TF >/dev/null 2>&1
    check "app list: the speed test's file is taken by wg too" "1 0" "$(grep -c '^wg wgt0' "$TF/calls") $(grep -c 'speed test: wg setconf (wg-TF-3)' "$WGS_DATA/logs/wg-shield.log")"

    I1='I1 = <b 0x01> <r 8>'
    out=$(tf_new wg-TF-4 14 "$AWGB\n$I1\nI2 = \nI3 =\nI4=\nI5 =   # none")
    check "empty I2-I5: imported as AmneziaWG" 1 "$(echo "$out" | grep -c '^imported=wg-TF-4 .*type=amneziawg')"
    ctl up wg-TF-4 >/dev/null
    check "empty I2-I5: the tunnel is up, apps go through it" "up amneziawg wgs0" "$(tf_state) $(st type) $(route_of)"
    check "empty I2-I5: I1 is on wgs0 with its spaces, no I2-I5" "i1=<b 0x01> <r 8>" "$(grep '^i[1-5]=' "$TF/dev.$(tf_idx)" 2>/dev/null)"
    tf_conf wg-TF-5 15 "$AWGB\n$I1\nI2 = \nExcludedApplications = com.example.bank"
    sed -i 's/$/\r/' "$WGS_DL/wg-TF-5.conf"
    ctl import wg-TF-5.conf >/dev/null; ctl up wg-TF-5 >/dev/null
    check "AmneziaWG, line ends CR LF, an empty I2 and an app list: up, through the tunnel" "up wgs0" "$(tf_state) $(route_of)"
    check "a file whose only AmneziaWG line is an empty I1 stays an AmneziaWG tunnel" 1 "$(tf_new wg-TF-6 16 'I1 = ' | grep -c '^imported=wg-TF-6 .*type=amneziawg')"

    # the AmneziaWG 3.1 keys the stand-in awg does not know: what it is given counts
    tf_new wg-TF-10 20 "$AWGB\nContentPaddingAddition = 0-16\nRandomTrailers = on\nDisableCookies = on\nKeepaliveTimeout = 10-12\nMaxHandshakeAttempts = 18\nRejectAfterTime = 180\nRekeyAfterTime = 110-120\nRekeyTimeout = 5" >/dev/null
    rm -f "$TF/given.wgs0"; ctl up wg-TF-10 >/dev/null
    check "the newer AmneziaWG keys (paddings, trailers, cookies, timers) reach awg as written" "ContentPaddingAddition = 0-16,RandomTrailers = on,DisableCookies = on,KeepaliveTimeout = 10-12,MaxHandshakeAttempts = 18,RejectAfterTime = 180,RekeyAfterTime = 110-120,RekeyTimeout = 5," "$(grep -E '^(Content|Random|Disable|Keepalive|MaxHand|Reject|Rekey)' "$TF/given.wgs0" 2>/dev/null | tr '\n' ',')"
    tf_new wg-TF-11 21 "$AWGB\nI1 = \nI2 = \nI3 = \nI4 = \nI5 = " >/dev/null; ctl up wg-TF-11 >/dev/null
    check "all of I1-I5 empty: the tunnel is up, apps go through it" "up amneziawg wgs0" "$(tf_state) $(st type) $(route_of)"
    # amnezia-client's template has a line for every key, also for one without a value
    ctl down >/dev/null; tf_new wg-TF-12 22 "$AWGB\nS3 = \nS4 = \n$I1\nContentPaddingAddition = \nRekeyAfterTime = \nRandomTrailers = \nDisableCookies = " >/dev/null; ctl up wg-TF-12 >/dev/null
    check "other AmneziaWG keys empty (S3, S4, paddings, timers): the tunnel is up, apps go through it" "up amneziawg wgs0" "$(tf_state) $(st type) $(route_of)"
    # every other line: as it is in the file
    cat > "$TF/all.want" <<EOF
# home, all keys
[Interface]
PrivateKey = $K0
ListenPort = 51821 # fixed
FwMark = 0x20
Jc = 4
Jmin=40
Jmax = 70
S1 = 50
S2 = 60
S3 = 20
S4 = 16
H1 = 100-200
H2 = 12
H3 = 13
H4 = 14
I1 = <b 0x0102> <r 8>  <t>
I2 = <r 16> <c>
I3 = <b 0x03>
I4 = <b 0x04> <rc 4>
I5 = <rd 5> <b 0x05>
HeaderProtectionKey = CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=
[Peer]
# the server
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
PresharedKey = DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD=
AllowedIPs = 0.0.0.0/0
Endpoint = 203.0.113.17:51820
PersistentKeepalive = 20-30
AdvancedSecurity = on
EOF
    # the export: Address, DNS, MTU, Table and PostUp in between, I1 and Jc indented, a ; line, CR LF
    sed 's/^FwMark.*/&\nAddress = 10.2.0.2\/32\nDNS = 10.2.0.1\nMTU = 1400\nTable = off\nPostUp = true\n; an old line/; s/^I1 /  &/; s/^Jc /\t&/; s/^\[Peer\]/\n&/; s/$/\r/' "$TF/all.want" > "$WGS_DL/wg-TF-7.conf"
    out=$(ctl import wg-TF-7.conf | head -n 1); ctl up wg-TF-7 >/dev/null
    check "every key wg / awg knows reaches it as written (I1-I5 at column 0 with their spaces, the comments, no CR)" "" "$(grep . "$TF/given.wgs0" | diff "$TF/all.want" - 2>&1)"
    check "that tunnel is up; the import names Table and PostUp as ignored" "up 1" "$(tf_state) $(echo "$out" | grep -cE 'notes=.*ignored:table,postup(;|$)')"

    # a wrong value or key is not hidden
    for t in "ListenPort = 65535|up" "ListenPort = 65536|error (wg_setconf_failed)" "ListenPrt = 51821|error (wg_setconf_failed)"; do
        tf_new wg-TF-8 18 "${t%|*}" >/dev/null; ctl up wg-TF-8 >/dev/null
        check "'${t%|*}': ${t#*|}" "${t#*|}" "$(tf_state)"
    done
    check "refused by wg: the log says so, each time" 2 "$(grep -c 'wg setconf (wg-TF-8): Line unrecognized' "$WGS_DATA/logs/wg-shield.log")"
    for t in "PrivateKey|no PrivateKey" "PublicKey|no peer PublicKey" "PresharedKey|PresharedKey is not a valid WireGuard key"; do
        tf_conf wg-TF-9 19 "" "PresharedKey = $K0"
        sed -i "s/^${t%|*} = .*/${t%|*} = /" "$WGS_DL/wg-TF-9.conf"
        check "an empty ${t%|*} is refused at import" "skipped=wg-TF-9 reason=${t#*|}" "$(ctl import wg-TF-9.conf | head -n 1)"
    done

    # ---- B6: the health check needs handshakes, so there is always a keepalive ----
    n=20
    for t in 0 off "Off # none"; do
        n=$((n + 1)); out=$(tf_new wg-TK-1 "$n" "" "PersistentKeepalive = $t")
        ctl up wg-TK-1 >/dev/null
        check "PersistentKeepalive = $t: wg gets one keepalive, 25" 25 "$(tf_ka)"
        [ "$t" = 0 ] || [ "$t" = off ] || continue
        check "PersistentKeepalive = $t: the import says that 25 is used" 1 "$(echo "$out" | sed 's/.* notes=//' | grep -c 'eepalive.*25')"
        # the tunnel was used, then nothing is sent for 181 s
        date +%s > "$TF/hs.wgs0"; ctl status >/dev/null; s1=$(tf_state)
        echo $(( $(date +%s) - 181 )) > "$TF/hs.wgs0"; ctl status >/dev/null
        check "PersistentKeepalive = $t: used, then idle for 181 s: still up" "up up" "$s1 $(tf_state)"
    done
    ctl down >/dev/null; ctl set killswitch 0 >/dev/null
    tf_conf wg-TK-2 31 "" 'PersistentKeepalive = 0'
    ( umask 077; cp "$WGS_DL/wg-TK-2.conf" "$WGS_DATA/tunnels/" )       # imported by an earlier version
    ctl up wg-TK-2 >/dev/null
    check "PersistentKeepalive = 0, kill switch off: comes up, apps go through it" "up wgs0" "$(tf_state) $(route_of)"
    ctl down >/dev/null; ctl set killswitch 1 >/dev/null
    for t in 1 65535; do
        out=$(tf_new wg-TK-3 32 "" "PersistentKeepalive = $t"); ctl up wg-TK-3 >/dev/null
        check "PersistentKeepalive = $t: kept as written, no note, up" "$t 0 up" "$(tf_ka) $(echo "$out" | grep -c '25-is-used') $(tf_state)"
    done
    tf_new wg-TK-3 32 "" "PersistentKeepalive = 65536" >/dev/null; ctl up wg-TK-3 >/dev/null
    check "PersistentKeepalive = 65536: refused by wg" "error (wg_setconf_failed)" "$(tf_state)"
    out=$(tf_new wg-TK-4 33); ctl up wg-TK-4 >/dev/null
    check "no PersistentKeepalive: one line with 25, the import says so, up" "25 1 up" "$(tf_ka) $(echo "$out" | grep -c 'no-PersistentKeepalive(25-is-used)') $(tf_state)"
    "$REALIP" link del wgs0; ctl status >/dev/null
    check "wgs0 lost and made again: one keepalive, 25" "25 up" "$(tf_ka) $(tf_state)"

    ctl down >/dev/null
    tf_new wg-TK-5 34 "" 'PersistentKeepalive = 0' >/dev/null; rm -f "$TF/given.wgt0"
    WGS_TEST_HS_MAX=2 ctl test TK >/dev/null 2>&1
    check "PersistentKeepalive = 0: the speed test's wg gets one keepalive, 25, too" 25 "$(sed -n 's/^PersistentKeepalive = //p' "$TF/given.wgt0" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
    for t in never -5; do
        tf_new wg-TK-6 35 "" "PersistentKeepalive = $t" >/dev/null; ctl up wg-TK-6 >/dev/null
        check "PersistentKeepalive = $t: refused by wg, not taken for 0" "error (wg_setconf_failed)" "$(tf_state)"
    done
    tf_new wg-TK-7 36 "" 'PersistentKeepalive = ' >/dev/null; ctl up wg-TK-7 >/dev/null
    check "PersistentKeepalive with nothing behind it: one keepalive, 25, up" "25 up wgs0" "$(tf_ka) $(tf_state) $(route_of)"
    # ---- B7: the MTU of the tunnel that is on ----
    ctl down >/dev/null
    for t in "1279 1420 1" "1280 1280 0" "1500 1500 0" "1501 1420 1"; do
        set -- $t
        out=$(tf_new "wg-TM-$1" 41 "MTU = $1"); ctl up "wg-TM-$1" >/dev/null
        check "MTU = $1 on a new wgs0: $2" "$2 $3" "$(tf_mtu) $(echo "$out" | grep -c 'MTU-out-of-range-ignored')"
        ctl down >/dev/null
    done
    tf_new wg-TM-0 42 >/dev/null
    ctl up wg-TM-0 >/dev/null; i0=$(tf_idx); r0=$("$REALIP" rule | grep -v '^5000:'); : > "$TF/iplog"
    ctl switch wg-TM-1280 >/dev/null
    check "switch from no MTU to MTU = 1280" "up 1280" "$(tf_state) $(tf_mtu)"
    ctl switch wg-TM-1500 >/dev/null
    check "switch from 1280 to MTU = 1500" "up 1500" "$(tf_state) $(tf_mtu)"
    check "WireGuard to WireGuard: the same wgs0, never down or deleted, the rules as before" "$i0 0 same" "$(tf_idx) $(grep -cE '^link (del|add)|^link set .* down' "$TF/iplog") $([ "$("$REALIP" rule | grep -v '^5000:')" = "$r0" ] && echo same || echo changed)"
    check "WireGuard to WireGuard: wg has the new tunnel's peer, one endpoint rule" "203.0.113.41:51820 1" "$(sed -n 's/^Endpoint = //p' "$TF/given.wgs0") $("$REALIP" rule | grep -c '^5000:')"
    tf_new wg-TM-1500 41 "MTU = 1300" >/dev/null; ctl status >/dev/null
    check "the tunnel that is on, imported again with MTU = 1300" "up 1300" "$(tf_state) $(tf_mtu)"
    : > "$TF/iplog"; : > "$TF/calls"; i0=$(tf_idx)
    ctl status >/dev/null; ctl status >/dev/null
    check "ticks without a change: no ip link command, no setconf, the same wgs0" "0 0 $i0" "$(grep -c . "$TF/iplog") $(grep -c . "$TF/calls") $(tf_idx)"
    ctl down >/dev/null; ctl up wg-TM-1280 >/dev/null
    "$REALIP" link del wgs0; ctl status >/dev/null
    check "wgs0 lost and made again: MTU = 1280 as before" "up 1280" "$(tf_state) $(tf_mtu)"
    ctl switch wg-TM-0 >/dev/null
    check "then a switch to a file without MTU: 1420 again" "up 1420" "$(tf_state) $(tf_mtu)"

    # ---- B8: AmneziaWG values of the tunnel before ----
    # a Wi-Fi with IPv6 and tunnels that carry it, netd's IPv6 rules as for IPv4
    ctl down >/dev/null
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    ip -6 addr add 2001:db8:1::50/64 dev wlan0 nodad 2>/dev/null
    ip -6 route add default via 2001:db8:1::1 dev wlan0 table 1028 2>/dev/null
    ip -6 rule add pref 16000 fwmark 0x10064/0x1ffff iif lo lookup 1028
    ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip -6 rule add pref 32000 unreachable
    tf_new6() {  # as tf_new, with an IPv6 address and ::/0
        tf_conf "$@"
        sed -i 's#^Address = .*#Address = 10.2.0.2/32, 2001:db8:2::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#' "$WGS_DL/$1.conf"
        ctl import "$1.conf" >/dev/null
    }
    FULL="$AWGB\nS3 = 20\nS4 = 16\n$I1\nHeaderProtectionKey = CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC="
    tf_new6 wg-TA-full 51 "$FULL"; tf_new6 wg-TA-base 52 "$AWGB"; tf_new6 wg-TA-wg 53; tf_new6 wg-TA-bad 54 "Jc = many"
    ctl up wg-TA-base >/dev/null; base=$(tf_vals)
    check "AmneziaWG from off: up, IPv4 and IPv6 through the tunnel" "up amneziawg wgs0 wgs0" "$(tf_state) $(st type) $(route_of) $(tf_v6of)"
    rm -f "$TF/leaks" "$TF/probed"; : > "$TF/probe"
    ctl switch wg-TA-full >/dev/null
    rm -f "$TF/probe"
    check "AmneziaWG to one that names more values: they are on wgs0" "up s3=20 s4=16  1" "$(tf_state) $(tf_val 's[34]') $(grep -c '^headerprotectionkey=C' "$TF/dev.$(tf_idx)")"
    r0=$("$REALIP" rule | grep -v '^5000:'; "$REALIP" -6 rule); : > "$TF/calls"; : > "$TF/iplog"; : > "$TF/probe"
    ctl switch wg-TA-base >/dev/null
    rm -f "$TF/probe"
    check "AmneziaWG to another: nothing left on the Wi-Fi at any step, IPv4 or IPv6" "yes " "$([ -s "$TF/probed" ] && echo yes || echo no) $(cat "$TF/leaks" 2>/dev/null)"
    check "AmneziaWG to another: the rules as before, both families through the tunnel" "same wgs0 wgs0" "$([ "$("$REALIP" rule | grep -v '^5000:'; "$REALIP" -6 rule)" = "$r0" ] && echo same || echo changed) $(route_of) $(tf_v6of)"
    check "AmneziaWG to another: only the new endpoint's rule there at setconf and when a link comes up" "" "$( { sed 's/^awg wgs0 //' "$TF/calls"; sed -n 's/^link set wgs0 .* up | //p' "$TF/iplog"; } | grep -vx '203.0.113.52 ')"
    : > "$TF/calls"; i0=$(tf_idx); ctl status >/dev/null; ctl status >/dev/null
    check "the same AmneziaWG tunnel at the next ticks: nothing loaded again, the same wgs0" "0 $i0" "$(grep -c . "$TF/calls") $(tf_idx)"
    # the tunnel that is on, imported again with fewer values
    ctl down >/dev/null; ctl up wg-TA-full >/dev/null
    tf_new6 wg-TA-full 51 "$AWGB"; ctl status >/dev/null
    # the server's name is found only later: closed meanwhile, then this file's values and MTU
    tf_new6 wg-TA-full 51 "$FULL"; ctl down >/dev/null; ctl up wg-TA-full >/dev/null
    tf_conf wg-TA-name 55 "$AWGB\nMTU = 1280"; sed -i 's/^Endpoint = .*/Endpoint = vpn.example.com:51820/' "$WGS_DL/wg-TA-name.conf"
    ctl import wg-TA-name.conf >/dev/null; ctl switch wg-TA-name >/dev/null
    check "AmneziaWG to a server name not found yet: waiting, nothing around the tunnel" "handshaking (resolving) closed closed" "$(tf_state) $([ "$(route_of)" = wlan0 ] && echo open || echo closed) $([ "$(tf_v6of)" = wlan0 ] && echo open || echo closed)"
    WGS_BB="$TF/bb" ctl status >/dev/null
    check "the name found later: this file's MTU" "up 1280" "$(tf_state) $(tf_mtu)"
    # WireGuard <-> AmneziaWG: a new wgs0 of the other type
    : > "$TF/iplog"; rm -f "$TF/leaks" "$TF/probed"; : > "$TF/probe"
    ctl switch wg-TA-wg >/dev/null; s1="$(tf_state) $(st type)"; ctl switch wg-TA-base >/dev/null
    rm -f "$TF/probe"
    check "AmneziaWG to WireGuard and back: up, a new wgs0 of the type each time" "up wireguard, up amneziawg: wireguard amneziawg " "$s1, $(tf_state) $(st type): $(sed -n 's/^link add wgs0 type \([a-z]*\).*/\1/p' "$TF/iplog" | tr '\n' ' ')"
    check "AmneziaWG to WireGuard and back: nothing left on the Wi-Fi at any step" "yes " "$([ -s "$TF/probed" ] && echo yes || echo no) $(cat "$TF/leaks" 2>/dev/null)"
    # a new file awg refuses: today's error path, and the way back
    ctl switch wg-TA-bad >/dev/null
    check "AmneziaWG to a file awg refuses: error, direct, no wgs0" "error (awg_setconf_failed) wlan0 wlan0 none" "$(tf_state) $(route_of) $(tf_v6of) $(tf_idx | grep . || echo none)"
    ctl switch wg-TA-base >/dev/null; ctl set ks_error 1 >/dev/null; ctl switch wg-TA-bad >/dev/null
    check "the same with the kill switch on error: blocked" "error (awg_setconf_failed) blocked blocked" "$(tf_state) $(route_of) $(tf_v6of)"
    ctl switch wg-TA-base >/dev/null
    check "back to a good one: up with its values" "up wgs0 wgs0 $base" "$(tf_state) $(route_of) $(tf_v6of) $(tf_vals)"

    ctl down >/dev/null
    ip -6 rule del pref 32000 unreachable; ip -6 rule del pref 31000; ip -6 rule del pref 16000
    ip -6 route del default via 2001:db8:1::1 dev wlan0 table 1028 2>/dev/null
    ip -6 addr del 2001:db8:1::50/64 dev wlan0 2>/dev/null
    echo 1 > "$WGS_PROC6/all/disable_ipv6"
    rm -rf "$TF" "$WGS_PROC6/wgs0" "$WGS_DL"/wg-T[FKMA]-*.conf
    unset WGS_WG WGS_AWG WGS_AWG_SYS
    export WGS_LINKTYPE=veth WGS_IP="$tf_ip0"
fi

if want key_line; then
    echo "key_line: a key that slid onto the Endpoint or Address line is not quoted by the error about that line, an ordinary wrong value is"
    reset_state
    KL=Zq7xZq7xZq7xZq7xZq7xZq7xZq7xZq7xZq7xZq7xZq7=      # every part of it holds one of the marks below
    KL32=Zq7xZq7xZq7xZq7xZq7xZq7xZq7xZq7x; KL31=${KL32%x}; KLP=Zq+/Zq+/Zq+/Zq+/Zq+/Zq+/Zq+/Zq+/Zq+/Zq+/Zq+=
    KLN=424242424242424242424242424242424
    KLM='Zq7|Zq\+|42424242'
    kl_conf() {  # kl_conf FILE LINE VALUE: a usable file with this value on its Endpoint or Address line
        conf "$1" 203.0.113.130:51820; sed -i "s#^$2 = .*#$2 = $3#" "$1"
    }
    kl_reason() { sed -n 's/^skipped=[^ ]* reason=//p'; }
    # every message that quotes the value: refused with the words of today, the
    # value named as not shown, nothing of it in the answer
    while IFS='|' read -r d line val msg; do
        kl_conf "$WGS_DL/kl-1.conf" "$line" "$val"
        out=$(ctl import kl-1.conf 2>&1); rc=$?
        r=$(printf '%s\n' "$out" | kl_reason)
        case "$r" in "$msg"*) w=yes ;; *) w="$r" ;; esac
        check "$d: refused, '$msg', not shown as it may hold a key" "rc=1 imported=0 words=yes note=1 key=0" "rc=$rc imported=$(printf '%s\n' "$out" | kv imported) words=$w note=$(printf '%s\n' "$r" | grep -ciE 'not shown.*key') key=$(printf '%s\n' "$out" | grep -cE "$KLM")"
    done <<EOF
PresharedKey behind the port|Endpoint|203.0.113.130:51820PresharedKey = $KL|Endpoint has no valid port
the same with a blank between|Endpoint|203.0.113.130:51820 PresharedKey = $KL|Endpoint has no valid port
PresharedKey behind an address without a port|Endpoint|203.0.113.130PresharedKey = $KL|Endpoint needs host:port
a key before a port that is too high|Endpoint|$KL.example:70000|Endpoint port must be 1-65535
PresharedKey in the brackets of an IPv6 address|Endpoint|[2001:db8::10PresharedKey = $KL]:51820|Endpoint is not a usable IPv6 address
PresharedKey before the host|Endpoint|PresharedKey = $KL@vpn.example.com:51820|Endpoint must be an IPv4 address, an IPv6 address in brackets or a host name
a key without its = as the host|Endpoint|${KL%=}:51820|Endpoint host name has no domain
33 digits as the host|Endpoint|$KLN:51820|Endpoint is not a valid IPv4 address
HeaderProtectionKey behind the Address|Address|10.2.0.2/32HeaderProtectionKey = $KL|bad Address
PresharedKey behind the Address|Address|10.2.0.2/32PresharedKey = $KL|bad Address
33 digits as the Address|Address|$KLN|bad Address
a part of a key behind its name, small letters|Endpoint|203.0.113.130:51820presharedkey = Zq7x|Endpoint has no valid port
a part of a key behind its name, capitals|Address|10.2.0.2/32HEADERPROTECTIONKEY = Zq7x|bad Address
a key without a name|Endpoint|203.0.113.130:51820$KL|Endpoint has no valid port
a key with + and / in it, without a name|Endpoint|203.0.113.130:$KLP|Endpoint has no valid port
32 characters of a key, without a name|Endpoint|203.0.113.130:$KL32|Endpoint has no valid port
EOF
    check "log: a line for each refused file, no key in it" "16 0" "$(grep -c 'import: kl-1 skipped - ' "$WGS_DATA/logs/wg-shield.log") $(grep -cE "$KLM" "$WGS_DATA/logs/wg-shield.log")"
    # an ordinary wrong value: the whole answer as it always was
    while IFS='|' read -r d line val want_r; do
        kl_conf "$WGS_DL/kl-2.conf" "$line" "$val"
        check "$d: quoted as before" "$want_r" "$(ctl import kl-2.conf 2>&1 | kl_reason)"
    done <<EOF
a host with blanks in it|Endpoint|vpn_a . example.com : 51820|Endpoint must be an IPv4 address, an IPv6 address in brackets or a host name (got 'vpn_a.example.com:51820')
no port|Endpoint|203.0.113.130|Endpoint needs host:port (got '203.0.113.130')
nothing|Endpoint||Endpoint needs host:port (got '')
a port that is too high|Endpoint|203.0.113.130:70000|Endpoint port must be 1-65535 (got '203.0.113.130:70000')
no IPv6 address|Endpoint|[2001:db8::zz]:51820|Endpoint is not a usable IPv6 address (got '[2001:db8::zz]:51820')
a host without a domain|Endpoint|vpn:51820|Endpoint host name has no domain (got 'vpn:51820')
31 characters|Endpoint|203.0.113.130:$KL31|Endpoint has no valid port (got '203.0.113.130:$KL31')
an Address that is none|Address|10.2.0.300/32|bad Address '10.2.0.300/32'
EOF
    # usable files that look like it are imported as before
    kl_conf "$WGS_DL/kl-3.conf" Endpoint monkey.example.com:51820
    kl_conf "$WGS_DL/kl-4.conf" Endpoint abcdefghijabcdefghijabcdefghijabcdefghij.example.com:51820
    kl_conf "$WGS_DL/kl-5.conf" Address "10.2.0.2/32, 2001:db8:2::2/128PresharedKey = $KL"
    out=$(for n in 3 4 5; do ctl import "kl-$n.conf" 2>&1; done)
    check "a host name with key or 40 letters in it, a key behind the IPv6 address: imported as before, no key in the answer" "1 1 1 0" "$(for n in 3 4 5; do printf '%s\n' "$out" | grep -c "^imported=kl-$n endpoint="; done | tr '\n' ' ')$(printf '%s\n' "$out" | grep -cE "$KLM")"
    ctl removeall >/dev/null

    # the file of the tunnel that is on, changed by root: kl_edit LINE VALUE
    # fills KLW (the places that hold a key), KLR (exit codes of status, up and
    # the Action button), KLF (the keys of the status file) and KLS (state,
    # reason, the module's card)
    kl_edit() {
        reset_state
        kl_conf "$WGS_DL/kl-6.conf" Endpoint 203.0.113.130:51820
        ctl import kl-6.conf >/dev/null; ctl up kl-6 >/dev/null
        KLW=""; KLR=""; [ "$(st state)" = handshaking ] || KLW="setup: $(st state) "
        kl_conf "$WGS_DATA/tunnels/kl-6.conf" "$1" "$2"
        for c in status poll list "up kl-6" diag "log 400"; do
            # shellcheck disable=SC2086 # the command and its argument
            out=$(ctl $c 2>&1); rc=$?
            case "$c" in status|up*) KLR="$KLR$rc " ;; esac
            printf '%s\n' "$out" | grep -qE "$KLM" && KLW="$KLW${c%% *} "
            [ "$c" = status ] && { KLF=$(sed 's/=.*//' "$STATE/status" | tr '\n' ' '); KLS="$(st state) $(st reason)|$(sed -n 's/^description=.* Status: //p' "$MOD/module.prop")"; grep -qE "$KLM" "$MOD/module.prop" && KLW="${KLW}card "; }
        done
        ctl down >/dev/null 2>&1
        out=$($TSH "$MOD/action.sh" 2>&1); KLR="$KLR$?"
        printf '%s\n' "$out" | grep -qE "$KLM" && KLW="${KLW}action "
        KLW="$KLW$(grep -rlE "$KLM" "$WGS_DATA" 2>/dev/null | grep -v "^$WGS_DATA/tunnels/" | sed "s#^$WGS_DATA/##" | sort | tr '\n' ' ')"
        ctl down >/dev/null 2>&1
    }
    kl_edit Endpoint 203.0.113.130:x; r0=$KLR; f0=$KLF
    check "a stored file with an ordinary wrong Endpoint: state, reason and card quote it" "error invalid_tunnel: Endpoint has no valid port (got '203.0.113.130:x')|⚠️ Error: the tunnel file is invalid: Endpoint has no valid port (got '203.0.113.130:x') · direct connection" "$KLS"
    for t in "Endpoint|203.0.113.130:51820PresharedKey = $KL|Endpoint has no valid port" "Address|10.2.0.2/32HeaderProtectionKey = $KL|bad Address"; do
        m=${t##*|}; v=${t#*|}; v=${v%|*}; kl_edit "${t%%|*}" "$v"
        check "a stored file with a key on its ${t%%|*} line: no key in status, poll, list, up, diag, log, Action button, card or a file outside tunnels/" "" "$KLW"
        case "$KLS" in "error invalid_tunnel: $m"*"|⚠️ Error: the tunnel file is invalid: $m"*" · direct connection") w=yes ;; *) w=no ;; esac
        check "a stored file with a key on its ${t%%|*} line: state error, '$m' in reason and card, exit codes and keys of the status file as with any wrong value" "yes $r0|$f0" "$w $KLR|$KLF"
    done

    # a file in an export zip, and in the backup
    if command -v python3 >/dev/null; then
        reset_state
        kl_conf "$RUN/kl-a.conf" Endpoint "203.0.113.130:51820PresharedKey = $KL"
        kl_conf "$RUN/kl-b.conf" Address "10.2.0.2/32HeaderProtectionKey = $KL"
        conf "$RUN/kl-c.conf" 203.0.113.131:51820
        python3 -I - "$WGS_DL/kl.zip" "$RUN" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for n in ("kl-a.conf", "kl-b.conf", "kl-c.conf"): z.write(sys.argv[2] + "/" + n, n)
EOF
        mkdir -p "$WGS_BACKUP_ROOT"; cp "$WGS_DL/kl.zip" "$WGS_BACKUP_ROOT/wg-shield-backup.zip"
        for c in "import kl.zip" restore; do
            ctl removeall >/dev/null
            # shellcheck disable=SC2086 # the command and its argument
            out=$(ctl $c 2>&1)
            check "${c%% *} of a zip with two such files: both refused with their words, the third there, no key in answer or log" "1 2 1 1 0 0" "$(printf '%s\n' "$out" | kv imported) $(printf '%s\n' "$out" | kv skipped) $(printf '%s\n' "$out" | grep -c '^skipped=kl-a reason=Endpoint has no valid port') $(printf '%s\n' "$out" | grep -c '^skipped=kl-b reason=bad Address') $(printf '%s\n' "$out" | grep -cE "$KLM") $(grep -cE "$KLM" "$WGS_DATA/logs/wg-shield.log")"
        done
    else
        echo "  skip (python3 missing)"
    fi
    rm -rf "$WGS_DL"/kl-*.conf "$WGS_DL/kl.zip" "$RUN"/kl-?.conf "$WGS_BACKUP_ROOT"
fi

if want junk_size; then
    echo "junk_size: a .conf whose I1 to I5 are together longer than what fits into awg's block whatever else is set (3500 characters) is refused at import and restore, a stored tunnel loads as before"
    reset_state
    # awg (amneziawg-tools ee0f0a9, src/config.c config_read_line) keeps the
    # value without the blanks around it, up to a '#', blanks inside included
    js_v() { printf '<b 0x%s>' "$(head -c $(($1 - 6)) /dev/zero | tr '\0' a)"; }   # js_v N: a value of N characters
    js_conf() {  # js_conf NAME LINES: LINES behind the DNS line
        conf "$WGS_DL/$1.conf" 203.0.113.140:51820; printf '%s\n' "$2" > "$RUN/js-lines"
        sed -i "/^DNS = /r $RUN/js-lines" "$WGS_DL/$1.conf"
    }
    js_imp() {  # js_imp NAME SUM: imported=, the file there, its reason names SUM and the limit
        out=$(ctl import "$1.conf" 2>&1); r=$(printf '%s\n' "$out" | sed -n "s/^skipped=$1 reason=//p")
        echo "$(printf '%s\n' "$out" | kv imported) $([ -e "$WGS_DATA/tunnels/$1.conf" ] && echo there || echo none) $(printf '%s\n' "$r" | grep -cw -e "$2") $(printf '%s\n' "$r" | grep -cw 3500)"
    }
    TAB=$(printf '\t')
    five=$(for i in 1 2 3 4 5; do echo "I$i = $(js_v 700)"; done)

    js_conf js-usual "Jc = 4
I1 = $(js_v 2507)"
    check "one I1 of 2507 characters: imported" "1 there 0 0" "$(js_imp js-usual 2507)"
    js_conf js-t1 "I1 = $(js_v 3500)"
    check "one I1 of 3500: imported" "1 there 0 0" "$(js_imp js-t1 3500)"
    js_conf js-t2 "$five"
    check "I1 to I5 of 700 each, together 3500: imported" "1 there 0 0" "$(js_imp js-t2 3500)"
    js_conf js-t3 "$TAB I1 $TAB=  $TAB$(js_v 3500) $TAB  # a comment behind it"
    check "3500 with blanks around it and a comment behind it: imported" "1 there 0 0" "$(js_imp js-t3 3500)"
    js_conf js-t4 "$five"; sed -i 's/$/\r/' "$WGS_DL/js-t4.conf"
    check "3500 in a file with line ends CR LF: imported" "1 there 0 0" "$(js_imp js-t4 3500)"
    js_conf js-t5 "i1 = $(js_v 3501)
I1 = $(js_v 100)"
    check "i1 of 3501, then I1 of 100: the last one counts, imported" "1 there 0 0" "$(js_imp js-t5 3501)"
    js_conf js-t6 "I1 = $(js_v 100)
# I2 = $(js_v 3501)
; I3 = $(js_v 3501)"
    check "long ones on lines that begin with # or ;: not counted, imported" "1 there 0 0" "$(js_imp js-t6 3601)"

    js_conf js-r1 "I1 = $(js_v 3501)"
    check "one I1 of 3501: refused, the reason names 3501 and 3500" "0 none 1 1" "$(js_imp js-r1 3501)"
    check "the log says it too" 1 "$(grep 'import: js-r1 skipped - ' "$WGS_DATA/logs/wg-shield.log" | grep -w 3501 | grep -cw 3500)"
    js_conf js-r2 "${five%>}a>"
    check "I1 to I5 together 3501: refused" "0 none 1 1" "$(js_imp js-r2 3501)"
    js_conf js-r3 "I1 = $(js_v 2500)
I2 = $(js_v 2500)"
    check "I1 and I2 of 2500 each: refused" "0 none 1 1" "$(js_imp js-r3 5000)"
    js_conf js-r4 "$TAB I4=$(js_v 3494) <r  8>  "
    check "3498 characters and 3 blanks between them, the line indented: 3498 + 3 = 3501, refused" "0 none 1 1" "$(js_imp js-r4 3501)"
    js_conf js-r5 "I1 = $(js_v 100)
i1 = $(js_v 3501)"
    check "I1 of 100, then i1 of 3501: the last one counts, refused" "0 none 1 1" "$(js_imp js-r5 3501)"
    # an empty one is left out of what awg is given (tun_setconf): awg stores the long one
    js_conf js-r6 "I1 = $(js_v 3501)
I1 = "
    check "I1 of 3501, then an empty I1, which awg never gets: refused" "0 none 1 1" "$(js_imp js-r6 3501)"
    js_conf js-usual "I1 = $(js_v 3501)"
    ctl import js-usual.conf >/dev/null 2>&1
    check "refused under the name of a tunnel that is there: that one stays" 1 "$(grep -c "^I1 = $(js_v 2507)\$" "$WGS_DATA/tunnels/js-usual.conf")"

    # stored by an earlier version: listed, loaded and given to awg as before.
    # An ip that makes "type amneziawg" a veth, an awg that keeps what it gets
    ctl removeall >/dev/null
    JS="$RUN/js"; rm -rf "$JS"; mkdir -p "$JS/sys"; echo 3.1 > "$JS/sys/version"
    cat > "$JS/ip" <<EOF
#!/bin/sh
for x do shift; case "\$x" in wireguard|amneziawg) x=veth ;; esac; set -- "\$@" "\$x"; done
exec "$REALIP" "\$@"
EOF
    printf '#!/bin/sh\n[ "$1" = setconf ] && cp "$3" "%s/given"\nexit 0\n' "$JS" > "$JS/awg"
    chmod 755 "$JS/ip" "$JS/awg"
    js_up() {  # js_up NAME: its state, its I lines at awg as in the file
        rm -f "$JS/given"
        ( unset WGS_LINKTYPE; export WGS_IP="$JS/ip" WGS_AWG="$JS/awg" WGS_AWG_SYS="$JS/sys"; ctl up "$1" >/dev/null 2>&1 )
        echo "$(st state) $([ "$(grep '^I[1-5]' "$JS/given" 2>/dev/null)" = "$(grep '^I[1-5]' "$WGS_DATA/tunnels/$1.conf")" ] && echo same || echo changed)"
    }
    js_conf js-usual "I1 = $(js_v 2507)
I2 = <r 16>  <t>"
    ctl import js-usual.conf >/dev/null
    js_conf js-old "I1 = $(js_v 2000)
I2 = $(js_v 2000)"
    ( umask 077; cp "$WGS_DL/js-old.conf" "$WGS_DATA/tunnels/" )
    check "an imported one of usual size: on, awg gets I1 and I2 as they are in the file" "handshaking same" "$(js_up js-usual)"
    check "a stored tunnel with 4000 characters: on as before, awg gets I1 and I2 as they are in the file" "handshaking same" "$(js_up js-old)"
    check "a stored tunnel with 4000 characters: list and poll show it as usable" "1 0 1" "$(ctl list | grep -c '^tunnel=js-old endpoint=') $(ctl list | grep -c 'invalid=1') $(ctl poll | grep -c '^t=js-old|203\.0\.113\.140:51820|')"
    ( unset WGS_LINKTYPE; export WGS_IP="$JS/ip" WGS_AWG="$JS/awg" WGS_AWG_SYS="$JS/sys"; ctl down >/dev/null 2>&1 )

    # the backup takes both; the restore refuses the long one
    check "backup: both stored" 2 "$(ctl backup | kv backed_up)"
    js_long() { printf '%s\n' "$out" | grep '^skipped=js-old reason=' | grep -w 4000 | grep -cw 3500; }
    out=$(ctl restore 2>&1)
    check "restore while both are there: the long one refused with its reason, the stored file stays" "1 1 1 yes" "$(printf '%s\n' "$out" | kv imported) $(printf '%s\n' "$out" | kv skipped) $(js_long) $(cmp -s "$WGS_DL/js-old.conf" "$WGS_DATA/tunnels/js-old.conf" && echo yes || echo no)"
    ctl removeall >/dev/null
    out=$(ctl restore 2>&1)
    check "restore after Clear all: the usual one is back, the long one refused" "1 1 1 js-usual.conf" "$(printf '%s\n' "$out" | kv imported) $(printf '%s\n' "$out" | kv skipped) $(js_long) $(ls "$WGS_DATA/tunnels")"
    ctl removeall >/dev/null
    cp "$WGS_BACKUP_ROOT/wg-shield-backup.zip" "$WGS_DL/js.zip"
    out=$(ctl import js.zip 2>&1)
    check "both in an export zip: the usual one imported, the long one refused" "1 1 1 js-usual.conf" "$(printf '%s\n' "$out" | kv imported) $(printf '%s\n' "$out" | kv skipped) $(js_long) $(ls "$WGS_DATA/tunnels")"
    rm -rf "$JS" "$RUN/js-lines" "$WGS_DL"/js-*.conf "$WGS_DL/js.zip" "$WGS_BACKUP_ROOT"
fi

if want net_text; then
    echo "net_text: text a Wi-Fi sends (DHCP domain, name) that reads like the dumpsys line of another network says nothing about that network"
    reset_state
    NT="$RUN/nt"; rm -rf "$NT"; mkdir -p "$NT"
    printf '#!/bin/sh\n[ "$1" = connectivity ] || exit 0\necho x >> "%s"\ncat "%s"\n' "$NT/calls" "$NT/dump" > "$NT/dumpsys"; chmod 755 "$NT/dumpsys"
    nt_ds0=$WGS_DUMPSYS; export WGS_DUMPSYS="$NT/dumpsys"
    V='INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VPN&NOT_SUSPENDED&VALIDATED'
    # nt_net ID TRANSPORT IFACE DOMAIN CAPABILITIES [WIFI-NAME]: a network as AOSP's ConnectivityService.dumpNetworks
    # prints it: NetworkAgentInfo.toString (lp{} with the domain, then nc{}), its requests below it
    nt_net() {
        printf '%s\n' "  NetworkAgentInfo{network{$1}  handle{$(( $1 * 4294967296 + 13 ))}  ni{$2 CONNECTED} created=2026-01-01T08:00:00.000Z Score(Policies : IS_VALIDATED ; KeepConnected : 0)   created 2026-01-01T08:00:00.100Z lp{{InterfaceName: $3 LinkAddresses: [ 192.0.2.2/24 ] DnsAddresses: [ /192.0.2.53 ] Domains: $4 MTU: 1500 Routes: [ 0.0.0.0/0 -> 192.0.2.1 $3 mtu 0 ]}} nc{[ Transports: $2${5:+ Capabilities: $5} LinkUpBandwidth>=1Kbps LinkDnBandwidth>=1Kbps${6:+ TransportInfo: <SSID: \"$6\", BSSID: 02:00:00:00:00:00>} UnderlyingNetworks: Null]}}" \
            "    Requests: REQUEST:1 LISTEN:0 BACKGROUND_REQUEST:0 total:1" \
            "      NetworkRequest [ REQUEST id=7, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED ] ]"
    }
    # nt_dump DOMAIN [WIFI-NAME [DOMAIN OF THE SECOND WI-FI, number 106]]: Wi-Fi 100, mobile data 101 (words: $MOB),
    # the operator's networks 103 (IMS) and 104 (MMS), 105 without the word Capabilities
    MOB=$V
    nt_dump() {
        {   nt_net 100 WIFI wlan0 "$1" "$V" "${2:-Example}"
            nt_net 101 CELLULAR rmnet6 null "$MOB"
            nt_net 103 CELLULAR rmnet6 null 'IMS&INTERNET&TRUSTED&NOT_VPN&NOT_SUSPENDED&VALIDATED'
            nt_net 104 CELLULAR rmnet6 null 'MMS&NOT_RESTRICTED&TRUSTED&NOT_VPN&NOT_SUSPENDED&VALIDATED'
            nt_net 105 CELLULAR rmnet6 null ""
            [ -z "${3:-}" ] || nt_net 106 WIFI wlan3 "$3" "$V" Second
        } > "$NT/dump"
    }
    # a line of its own in the domain (DhcpPacket.readAsciiString keeps a line feed): about network 101, with the words $1;
    # the rest of the Wi-Fi's own line follows on a third one
    nt_lf() { printf 'x\n  NetworkAgentInfo{network{101}  handle{2}  ni{MOBILE CONNECTED} nc{[ Transports: CELLULAR%s ]}}\n  y' "${1:+ Capabilities: $1}"; }
    nt_way() { r=$(ip route get 1.1.1.1 mark "$1" 2>&1 | head -n 1); case "$r" in *" dev "*) r=${r#* dev }; echo "${r%% *}" ;; *) echo blocked ;; esac; }
    # asks dumpsys now: what the networks are (the status), where sockets bound to 101, 103, 104, 105 go
    nt_now() { rm -f "$STATE/nets"; ctl status >/dev/null; echo "$(st nets) $(nt_way 0x10065) $(nt_way 0x10067) $(nt_way 0x10068) $(nt_way 0x10069)"; }

    ip link add rmnet6 type veth peer name rmnet6p && ip link set rmnet6p up && ip link set rmnet6 up
    ip addr add 10.71.0.2/24 dev rmnet6
    ip route add 10.71.0.0/24 dev rmnet6 table 1040; ip route add default via 10.71.0.1 dev rmnet6 table 1040
    echo "1040 rmnet6" >> "$WGS_RT_TABLES"
    for m in 65 67 68 69; do ip rule add pref 16000 fwmark "0x100$m/0x1ffff" iif lo lookup 1040; done
    conf "$WGS_DL/wg-NT-1.conf" 203.0.113.191:51820
    ctl import wg-NT-1.conf >/dev/null; ctl set gpay 0 >/dev/null; ctl set checks off >/dev/null
    nt_dump home.example; date +%s > "$STATE/fake_hs"; ctl up wg-NT-1 >/dev/null

    real="1028/default,1040/tunnel,1040/outside,1040/outside,1040/outside wgs0 rmnet6 rmnet6 rmnet6"
    unsure="1028/default,1040/checking,1040/outside,1040/outside,1040/outside wgs0 rmnet6 rmnet6 rmnet6"
    check "real lines: mobile data in the tunnel; IMS, MMS and a network without the word Capabilities outside" "up $real" "$(st state) $(nt_now)"
    sed 's/^ *NetworkAgentInfo/NetworkAgentInfo/' "$NT/dump" > "$NT/d"; cp "$NT/d" "$NT/dump"; b=$(nt_now)
    sed 's/^NetworkAgentInfo/      NetworkAgentInfo/' "$NT/d" > "$NT/dump"
    check "real lines without blanks before them, with more: the same" "$real|$real" "$b|$(nt_now)"
    check "state/nets: the networks, a time, then '<netId> <table> <class> <number>' each" "1 1 5 0" \
        "$(awk 'NR == 1 { k = /^0x64 100 0 1028 1028;.*\|0x64$/ } NR == 2 { t = /^[0-9]+$/ } NR > 2 { if (/^0x[0-9a-f]+ [^ ]+ (default|tunnel|checking|outside) [0-9]+$/) n++; else bad++ } END { print k + 0, t + 0, n + 0, bad + 0 }' "$STATE/nets")"

    # on the Wi-Fi's own line
    nt_dump 'NetworkAgentInfo{network{101} Capabilities: MMS x'
    check "a DHCP domain that reads like mobile data's line (MMS): mobile data stays in the tunnel" "$real" "$(nt_now)"
    nt_dump home.example 'NetworkAgentInfo{network{104}'
    check "a Wi-Fi name that reads like the MMS network's line: the MMS network stays outside" "$real" "$(nt_now)"

    # a line of its own, from a Wi-Fi with a lower number: before the real one
    nt_dump "$(nt_lf MMS)"; : > "$NT/calls"
    check "a domain with a line feed brings a line about mobile data (MMS) before the real one: not known, in the tunnel" "$unsure" "$(nt_now)"
    b=$(grep -c . "$NT/calls"); ctl status >/dev/null; b="$b $(( $(grep -c . "$NT/calls") - b ))"
    : > "$NT/calls"; sed -i "2s/.*/$(( $(cut -d. -f1 /proc/uptime) - 11 ))/" "$STATE/nets"; ctl status >/dev/null
    check "the same: one dumpsys call, none at the next tick, one again after 10 s" "1 0 1" "$b $(grep -c . "$NT/calls")"
    nt_dump home.example; sed -i "2s/.*/$(( $(cut -d. -f1 /proc/uptime) - 11 ))/" "$STATE/nets"; ctl status >/dev/null
    check "that line gone: mobile data is known again at the next look" "1028/default,1040/tunnel,1040/outside,1040/outside,1040/outside" "$(st nets)"
    nt_dump "$(nt_lf '')"
    check "a line without the word Capabilities before the real one: not known, in the tunnel" "$unsure" "$(nt_now)"
    nt_dump "$(nt_lf MMS; echo; nt_lf "$V")"
    check "two lines, the second with mobile data's own words: still not known, in the tunnel" "$unsure" "$(nt_now)"
    nt_dump "$(nt_lf "$V")"
    check "a second line with the same capabilities counts as one: mobile data as ever" "$real" "$(nt_now)"
    # from a second Wi-Fi with a higher number: after the real one
    nt_dump home.example Example "$(nt_lf MMS)"
    check "the line comes after the real one: not known either, in the tunnel" "$unsure" "$(nt_now)"

    # the networks whose line holds text of their own (net_dhcp): 107 Ethernet, 108 USB, 109 Bluetooth, 110 a second Wi-Fi
    printf '%s\n' "1041 eth3" "1042 usb3" "1043 bt-pan" "1044 wlan3" >> "$WGS_RT_TABLES"
    i=0; for m in 6b 6c 6d 6e; do i=$((i + 1)); ip rule add pref 16000 fwmark "0x100$m/0x1ffff" iif lo lookup "104$i"; done
    nt_own() {  # nt_own DOMAIN CAPABILITIES: what the four are
        nt_dump home.example
        { nt_net 107 ETHERNET eth3 "$1" "$2"; nt_net 108 USB usb3 "$1" "$2"; nt_net 109 BLUETOOTH bt-pan "$1" "$2"; nt_net 110 WIFI wlan3 "$1" "$2" Second; } >> "$NT/dump"
        rm -f "$STATE/nets"; ctl status >/dev/null; st nets | tr ',' '\n' | sed -n 's#^104[1-4]/##p' | tr '\n' ' '
    }
    check "Ethernet, USB, Bluetooth, second Wi-Fi: validated: in the tunnel; not validated, or without internet: checking" \
        "tunnel tunnel tunnel tunnel |checking checking checking checking |checking checking checking checking " \
        "$(nt_own home.example "$V")|$(nt_own home.example 'INTERNET&NOT_RESTRICTED&TRUSTED')|$(nt_own home.example 'NOT_RESTRICTED&TRUSTED')"
    check "the same with a domain that reads 'Capabilities: MMS', or has a line feed: never outside" \
        "checking checking checking checking |checking checking checking checking " "$(nt_own 'Capabilities: MMS' "$V")|$(nt_own "$(printf 'x\ny')" "$V")"
    for m in 6b 6c 6d 6e; do ip rule del pref 16000 fwmark "0x100$m/0x1ffff"; done

    # mobile data is the default network, the Wi-Fi in the background; no handshake for 5 minutes
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1040; ip rule del pref 31000 lookup 1028
    nt_susp() { rm -f "$STATE/heal" "$STATE/suspended" "$STATE/resumed_at"; : > "$STATE/susp_known"; echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"; ctl status >/dev/null; echo "$(st default_net) $(st state) $(st reason) $(st recover)"; }
    S='INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VPN&VALIDATED'     # without NOT_SUSPENDED
    nt_dump home.example; b=$(nt_susp)
    MOB=$S; nt_dump home.example
    check "default network mobile data: carrying data: a restart; suspended: seen, no restart" "1040 handshaking recovering restart 1/2|1040 down suspended " "$b|$(nt_susp)"
    nt_dump "$(nt_lf "$V")"
    check "suspended, but a line before the real one says it is not: not taken for suspended" "1040 handshaking recovering restart 1/2" "$(nt_susp)"
    nt_dump home.example Example "$(nt_lf "$V")"
    check "suspended, but a line after the real one says it is not: not taken for suspended" "1040 handshaking recovering restart 1/2" "$(nt_susp)"
    MOB=$V; nt_dump "NetworkAgentInfo{network{101} Capabilities: $S x"
    check "not suspended, a domain that reads like its line says it is: the tunnel is restarted" "1040 handshaking recovering restart 1/2" "$(nt_susp)"
    nt_dump "$(nt_lf "$S")"
    check "not suspended, a line before the real one says it is: the tunnel is restarted" "1040 handshaking recovering restart 1/2" "$(nt_susp)"

    # the fake network as it was
    ctl down >/dev/null
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028; ip rule del pref 31000 lookup 1040
    for m in 65 67 68 69; do ip rule del pref 16000 fwmark "0x100$m/0x1ffff"; done
    ip link del rmnet6; sed -i '/^104[0-4] /d' "$WGS_RT_TABLES"
    export WGS_DUMPSYS="$nt_ds0"; rm -rf "$NT"
fi

if want heal_late_error; then
    echo "heal_late_error: a tunnel the recovery switched to turns out to be unusable a tick later: the next one, or back, nothing around the tunnel"
    reset_state
    # the real path of tunnel_ensure (setconf is called) on a veth, as in tunfile. HL/hs: the last handshake;
    # HL/names: the host names that are found; while HL/probe is there every change by ip is followed by a look
    # at where apps go (unbound, or bound to the Wi-Fi); HL/halt: the phone shuts down while setconf runs
    HL="$RUN/hl"; rm -rf "$HL"; mkdir -p "$HL"; HLLOG="$WGS_DATA/logs/wg-shield.log"
    cat > "$HL/ip" <<'EOF'
#!/bin/sh
D=${0%/*}; all=" $* "
for x do shift; case "$x" in wireguard) x=veth ;; esac; set -- "$@" "$x"; done
@IP@ "$@"; rc=$?
[ -f "$D/probe" ] || exit $rc
case "$all" in
    *" add "*|*" del "*|*" set "*|*" replace "*|*" flush "*|*" -batch "*)
        for a in "route get 192.0.2.99" "route get 192.0.2.99 mark 0x10064"; do
            @IP@ $a 2>&1 | head -n 1 | grep -q 'dev wlan0' && echo "$a after:$all" >> "$D/leaks"
        done
        echo x >> "$D/probed" ;;
esac
exit $rc
EOF
    # wg: refuses an AllowedIPs entry that is no address, in the words of wireguard-tools config.c / setconf.c
    cat > "$HL/wg" <<'EOF'
#!/bin/sh
D=${0%/*}
case "$1" in
    setconf)
        [ -f "$D/halt" ] && : > "$D/off"
        grep -q nonsense "$3" && { printf 'Unable to parse IP address: `nonsense\047\nConfiguration parsing error\n' >&2; exit 1; } ;;
    show) case "$3" in latest-handshakes) printf 'BBBB=\t%s\n' "$(cat "$D/hs")" ;; peers) echo "BBBB=" ;; esac ;;
esac
exit 0
EOF
    cat > "$HL/bb" <<'EOF'
#!/bin/sh
D=${0%/*}
case "$1" in timeout) shift 2; exec "$@" ;; nslookup) ;; *) exit 127 ;; esac
grep -qxF "$2" "$D/names" || { echo "$2" >> "$D/unanswered"; exit 1; }
n=${2#s}; printf 'Server:\t\t%s\nAddress:\t%s:53\n\nName:\t%s\nAddress: 203.0.113.%s\n' "$3" "$3" "$2" "$(( ${n%%.*} + 200 ))"
EOF
    printf '#!/bin/sh\ncase "$1" in sys.powerctl) [ -f "%s" ] && echo reboot; exit 0 ;; esac\nexec "%s" "$@"\n' "$HL/off" "$WGS_GETPROP" > "$HL/getprop"
    sed -i "s#@IP@#$REALIP#g" "$HL/ip"; chmod 755 "$HL/ip" "$HL/wg" "$HL/bb" "$HL/getprop"
    hl_ip0=$WGS_IP; hl_gp0=$WGS_GETPROP
    unset WGS_LINKTYPE
    # no time for a step of the recovery: every tick is the next step
    export WGS_IP="$HL/ip" WGS_WG="$HL/wg" WGS_BB="$HL/bb" WGS_GETPROP="$HL/getprop" WGS_HEAL_WAIT=0
    hl_bad() { sed -i 's#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, nonsense#' "$1"; }
    # hl_start KILLSWITCH TUNNEL...: wg-HL-1 (picked) is up, then dead; the others are N (a good file, server given
    # as address), Nx (a server name, wg refuses the file), N6 (a server with an IPv6 address)
    hl_start() {
        reset_state; rm -f "$HL/probe" "$HL/probed" "$HL/leaks" "$HL/unanswered" "$HL/off" "$HL/halt" "$WGS_DL"/wg-HL-*.conf; : > "$HL/names"
        k=$1; shift
        for n in 1 "$@"; do
            case "$n" in
                *x) n=${n%x}; conf "$WGS_DL/wg-HL-$n.conf" "s$n.example.com:51820"; hl_bad "$WGS_DL/wg-HL-$n.conf" ;;
                *6) n=${n%6}; conf "$WGS_DL/wg-HL-$n.conf" "[2001:db8::$n]:51820" ;;
                *) conf "$WGS_DL/wg-HL-$n.conf" "203.0.113.$((n + 200)):51820" ;;
            esac
            ctl import "wg-HL-$n.conf" >/dev/null
        done
        ctl set autoswitch 1 >/dev/null; ctl set gpay 0 >/dev/null; ctl set checks off >/dev/null; ctl set killswitch "$k" >/dev/null
        date +%s > "$HL/hs"; ctl up wg-HL-1 >/dev/null; HLUP="$(st state) $(setting ACTIVE)"
        echo $(( $(date +%s) - 300 )) > "$HL/hs"
    }
    hl_to() { i=0; while [ "$i" -lt 6 ] && [ "$(st recover)" != "$1" ]; do ctl status >/dev/null; i=$((i + 1)); done; }   # tick until recover= says so
    hl_now() { echo "$(st state) ($(st reason)) $(setting ACTIVE) $(route_of)"; }
    hl_found() { for n in "$@"; do echo "s$n.example.com"; done >> "$HL/names"; }
    hl_tick() { : > "$HL/probe"; ctl status >/dev/null; rm -f "$HL/probe"; }          # one tick, looked at
    hl_leaks() { [ -s "$HL/probed" ] && sort -u "$HL/leaks" 2>/dev/null | head -n 2 || echo "nothing looked at"; }
    hl_sw() { sed -n 's/.*recovery: switching to \([^ ]*\) .*/\1/p' "$HLLOG" | tr '\n' ' '; }
    hl_why() { grep -- "$1" "$HLLOG" | grep -c -- "$2"; }                             # log lines that name the tunnel and the reason

    # the error shows at once: as it is
    hl_start 1 2x 3; hl_found 2; hl_to "restart 2/2"; b="$HLUP $(st recover)"; hl_tick
    check "error at once: the next tunnel in the same tick" "up wg-HL-1 restart 2/2|handshaking (recovering) wg-HL-3 wgs0|wg-HL-2 wg-HL-3 " "$b|$(hl_now)|$(hl_sw)"
    check "error at once: nothing on the Wi-Fi, the log says which tunnel and why" "|1" "$(hl_leaks)|$(hl_why wg-HL-2 wg_setconf_failed)"

    # the name is found a tick later, then wg refuses the file
    hl_start 1 2x 3; keys=$(sed 's/=.*//' "$STATE/status"); hl_to "switch wg-HL-2"
    check "the name is not found at the switch: waiting, blocked" "handshaking (recovering) wg-HL-2 blocked" "$(hl_now)"
    hl_found 2; hl_tick
    check "error a tick later: the next tunnel in the same tick" "handshaking (recovering) wg-HL-3 wgs0|wg-HL-2 wg-HL-3 " "$(hl_now)|$(hl_sw)"
    check "error a tick later: nothing on the Wi-Fi at any step" "" "$(hl_leaks)"
    check "error a tick later: the log says which tunnel and why" yes "$([ "$(hl_why wg-HL-2 wg_setconf_failed)" -ge 1 ] && echo yes || echo no)"
    check "error a tick later: the status names the switch, its keys are the same as ever" "switch wg-HL-3 wg-HL-1 same" "$(st recover) $(st recover_from) $([ "$(sed 's/=.*//' "$STATE/status")" = "$keys" ] && echo same || echo changed)"
    date +%s > "$HL/hs"; ctl status >/dev/null
    check "the next tunnel answers: up through it, the recovery is over" "up () wg-HL-3 wgs0 " "$(hl_now) $(st recover)"

    # no other tunnel left: back to the picked one
    hl_start 1 2x; hl_to "switch wg-HL-2"; hl_found 2; hl_tick
    b="$(st state) $(setting ACTIVE) $(route_of) $(st recover)"; ctl status >/dev/null; ctl status >/dev/null
    check "error a tick later, no tunnel left: back to the picked one in the same tick, and it stays" "down wg-HL-1 wgs0 failed|down wg-HL-1 wgs0 failed|wg-HL-2 |1" \
        "$b|$(st state) $(setting ACTIVE) $(route_of) $(st recover)|$(hl_sw)|$(grep -c 'notification: wg-HL-1 does not answer' "$HLLOG")"
    check "error a tick later, no tunnel left: nothing on the Wi-Fi at any step" "" "$(hl_leaks)"
    # the picked one cannot be used any more either: that is the error of the tunnel the user picked
    hl_start 1 2x; hl_to "switch wg-HL-2"; hl_bad "$WGS_DATA/tunnels/wg-HL-1.conf"; hl_found 2
    ctl status >/dev/null; ctl status >/dev/null; b=$(hl_now); ctl set ks_error 1 >/dev/null
    check "back on a picked tunnel that has an error itself: error, direct; blocked with the kill switch on error" "error (wg_setconf_failed) wg-HL-1 wlan0|error (wg_setconf_failed) wg-HL-1 blocked" "$b|$(hl_now)"

    # six unusable tunnels, each name found a tick after its switch
    hl_start 1 2x 3x 4x 5x 6x 7x; hl_to "switch wg-HL-2"; m=0
    for n in 2 3 4 5 6; do
        hl_found "$n"; : > "$HL/unanswered"; hl_tick
        b=$(grep -c . "$HL/unanswered"); [ "$b" -le "$m" ] || m=$b
    done
    check "every tunnel unusable a tick later: five switches, each tunnel once, then back to the picked one" "wg-HL-2 wg-HL-3 wg-HL-4 wg-HL-5 wg-HL-6 |down wg-HL-1 failed" "$(hl_sw)|$(st state) $(setting ACTIVE) $(st recover)"
    check "the same: nothing on the Wi-Fi at any step" "" "$(hl_leaks)"
    check "the same: no tick with more than one round of unanswered lookups (3)" yes "$([ "$m" -le 3 ] && echo yes || echo "no ($m)")"

    # a server with an IPv6 address: loaded, then the network loses its IPv6
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; ip -6 route add default dev wlan0 table 1028
    hl_start 1 26 3; hl_to "switch wg-HL-2"; b=$(hl_now)
    ip -6 route del default dev wlan0 table 1028; hl_tick
    check "IPv6 server, the network's IPv6 goes during its step: the next tunnel in the same tick" "handshaking (recovering) wg-HL-2 wgs0|handshaking (recovering) wg-HL-3 wgs0" "$b|$(hl_now)"
    check "IPv6 server: nothing on the Wi-Fi at any step, the log says which tunnel and why" "|yes" "$(hl_leaks)|$([ "$(hl_why wg-HL-2 endpoint_needs_ipv6)" -ge 1 ] && echo yes || echo no)"
    # the same, but it is back before the step is over: IPv6 can come some seconds after a new network
    ip -6 route add default dev wlan0 table 1028; hl_start 1 26 3; hl_to "switch wg-HL-2"
    ip -6 route del default dev wlan0 table 1028; WGS_HEAL_WAIT=60 ctl status >/dev/null; b=$(hl_now)
    ip -6 route add default dev wlan0 table 1028; date +%s > "$HL/hs"; WGS_HEAL_WAIT=60 ctl status >/dev/null
    check "IPv6 server, no IPv6 for one tick: its step waits, traffic stays in, then up through it" "handshaking (recovering) wg-HL-2 wgs0|up () wg-HL-2 wgs0" "$b|$(hl_now)"
    ip -6 route del default dev wlan0 table 1028
    echo 1 > "$WGS_PROC6/all/disable_ipv6"

    # the file of the tunnel the recovery picked is gone
    hl_start 1 2 3; hl_to "switch wg-HL-2"; rm -f "$WGS_DATA/tunnels/wg-HL-2.conf"; hl_tick
    check "the file is gone during its step: the next tunnel in the same tick, nothing on the Wi-Fi" "handshaking (recovering) wg-HL-3 wgs0|" "$(hl_now)|$(hl_leaks)"

    # another network: what did not answer on the old one is tried again
    hl_start 1 2 3; hl_to "switch wg-HL-3"; b=$(hl_sw); cp "$WGS_RT_TABLES" "$HL/rt"; echo "1029 rmnet0" >> "$WGS_RT_TABLES"
    ip link add rmnet0 type veth peer name rmnet0p; ip link set rmnet0p up; ip link set rmnet0 up; ip addr add 10.64.0.2/24 dev rmnet0
    ip route add 10.64.0.0/24 dev rmnet0 table 1029; ip route add default via 10.64.0.1 dev rmnet0 table 1029
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1029; ip rule del pref 31000 lookup 1028
    hl_to "switch wg-HL-2"
    check "another network during a switch: a tunnel that failed on the old one gets its turn again" "wg-HL-2 wg-HL-3 |handshaking (recovering) wg-HL-2 wgs0" "$b|$(hl_now)"
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028; ip rule del pref 31000 lookup 1029; ip link del rmnet0; cp "$HL/rt" "$WGS_RT_TABLES"

    # kill switch off
    hl_start 0 2x 3; hl_to "switch wg-HL-2"; b=$(hl_now); hl_found 2; ctl status >/dev/null
    b="$b|$(hl_now)"; date +%s > "$HL/hs"; ctl status >/dev/null
    check "kill switch off: goes on in the same way, direct while nothing is up, then through the next tunnel" "handshaking (recovering) wg-HL-2 wlan0|handshaking (recovering) wg-HL-3 wlan0|up () wg-HL-3 wgs0" "$b|$(hl_now)"

    # the tunnel the user picked
    hl_start 1 3; hl_to "restart 1/2"; b=$(st recover); hl_bad "$WGS_DATA/tunnels/wg-HL-1.conf"
    ctl status >/dev/null; ctl status >/dev/null; b="$b|$(hl_now)|$(hl_sw)"; ctl set ks_error 1 >/dev/null
    check "the picked tunnel's own error during its restarts: error, direct, no switch; blocked with the kill switch on error" "restart 1/2|error (wg_setconf_failed) wg-HL-1 wlan0||error (wg_setconf_failed) wg-HL-1 blocked" "$b|$(hl_now)"
    hl_start 1 2x 3 4x; hl_to "switch wg-HL-2"; hl_found 2 4; b=$(hl_sw)
    ctl up wg-HL-4 >/dev/null; ctl status >/dev/null; b="$b|$(hl_now)|$(hl_sw)"
    check "the user picks another tunnel during the recovery, wg refuses it: error, direct, no switch" "wg-HL-2 |error (wg_setconf_failed) wg-HL-4 wlan0|wg-HL-2 " "$b"
    hl_start 1 2x 3; hl_to "switch wg-HL-2"; hl_found 2; ctl up wg-HL-2 >/dev/null; ctl status >/dev/null
    check "the user picks the very tunnel the recovery is on: now it is the user's, error, direct, no switch" "error (wg_setconf_failed) wg-HL-2 wlan0|wg-HL-2 " "$(hl_now)|$(hl_sw)"

    # the phone shuts down while wg reads the file
    hl_start 1 2x 3; hl_to "switch wg-HL-2"; hl_found 2
    hl_all() { cat "$WGS_DATA/settings.conf" "$STATE/heal" "$STATE/status" "$STATE/last_state" "$STATE/nets"; "$REALIP" rule | grep '^50[12]'; grep -E 'recovery:|state:|notification|routing' "$HLLOG"; sed -n 's/^description=//p' "$MOD/module.prop"; }
    hl_all > "$HL/before"; : > "$HL/halt"; ctl status >/dev/null; hl_all > "$HL/after"
    check "shutdown as the error shows: nothing changed, nothing reported" "halted same" "$([ -f "$HL/off" ] && echo halted || echo "not halted") $(cmp -s "$HL/before" "$HL/after" && echo same || diff "$HL/before" "$HL/after" | head -n 3)"
    rm -f "$HL/off" "$HL/halt"

    ctl down >/dev/null; ctl removeall >/dev/null
    unset WGS_WG
    export WGS_LINKTYPE=veth WGS_IP="$hl_ip0" WGS_GETPROP="$hl_gp0" WGS_BB="${WGS_TEST_BB:-$RUN/no-busybox}" WGS_HEAL_WAIT=1
    rm -rf "$HL" "$WGS_DL"/wg-HL-*.conf
fi

if want quoted_line; then
    echo "quoted_line: what wg / awg quotes of a line it refuses stays out of the log and the report, whatever the line holds; the words before it and the other lines stay"
    reset_state
    # the real path of tunnel_ensure and of the speed test (setconf is called) on a veth, as in tunfile. wg / awg
    # refuse the file in the words of config.c and setconf.c (wireguard-tools v1.0.20260223, amneziawg-tools
    # ee0f0a9): a warning without a quote, the line that begins with Name without its blanks between ` and ',
    # the last line; before them what is in QL/first
    QL="$RUN/ql"; rm -rf "$QL"; mkdir -p "$QL/awgsys" "$WGS_DATA/logs"; echo 3.1 > "$QL/awgsys/version"; QLLOG="$WGS_DATA/logs/wg-shield.log"
    QLK=QlQlQlQlQlQlQlQlQlQlQlQlQlQlQlQlQlQlQlQlQlA=
    cat > "$QL/ip" <<EOF
#!/bin/sh
for x do shift; case "\$x" in wireguard|amneziawg) x=veth ;; esac; set -- "\$@" "\$x"; done
exec "$REALIP" "\$@"
EOF
    cat > "$QL/wg" <<'EOF'
#!/bin/sh
[ "$1" = setconf ] || exit 0
{ cat "${0%/*}/first" 2>/dev/null
  echo 'Warning: AllowedIP has nonzero host part: 10.2.0.9/24'
  printf 'Line unrecognized: `%s\047\n' "$(LC_ALL=C sed -n '/^Name/s/ //gp' "$3")"
  echo 'Configuration parsing error'; } >&2
exit 1
EOF
    cp "$QL/wg" "$QL/awg"; chmod 755 "$QL/ip" "$QL/wg" "$QL/awg"
    ql_ip0=$WGS_IP; unset WGS_LINKTYPE
    export WGS_IP="$QL/ip" WGS_WG="$QL/wg" WGS_AWG="$QL/awg" WGS_AWG_SYS="$QL/awgsys"
    ql_put() {  # ql_put LINE: both tunnels with this line at the end, placed as an earlier import left them
        conf "$QL/wg-QL-1.conf" 203.0.113.150:51820; conf "$QL/awg-QL-2.conf" 203.0.113.151:51820
        sed -i 's/^DNS = .*/&\nJc = 4/' "$QL/awg-QL-2.conf"
        mkdir -p "$WGS_DATA/tunnels"
        for n in wg-QL-1 awg-QL-2; do printf '%s\n' "$1" >> "$QL/$n.conf"; ( umask 077; cp "$QL/$n.conf" "$WGS_DATA/tunnels/" ); done
    }
    # ql_said WORDS: the last log line with WORDS: are the words before the quotes and the lines without one there,
    # in this order (QLW: of QL/first); how many parts of the quoted line
    ql_said() {
        l=$(grep -aF -- "$1" "$QLLOG" | tail -n 1)
        case "$l" in *"$1$QLW"*"Warning: AllowedIP has nonzero host part: 10.2.0.9/24 Line unrecognized: "*"Configuration parsing error"*) w=words ;; *) w=cut ;; esac
        echo "$w $(printf '%s\n' "$l" | grep -aoE 'Bob|phone|PresharedKey|QlQl|brien' | grep -c .)"
    }
    while IFS='|' read -r d line first QLW; do
        line=$(printf '%b' "$line"); ql_put "$line"
        rm -f "$QL/first"; [ -z "$first" ] || printf '%s\n' "$first" > "$QL/first"
        : > "$QLLOG"; QLR=""
        for n in wg-QL-1 awg-QL-2; do
            # a UTF-8 locale: the sed of the PC stops a .* at a byte that is no UTF-8 there
            LC_ALL=C.UTF-8 ctl up "$n" > "$QL/out" 2>&1; QLR="$QLR$? $(st state) $(st reason) $(kv ok < "$QL/out"), "
        done
        ctl down >/dev/null 2>&1
        LC_ALL=C.UTF-8 WGS_TEST_HS_MAX=2 ctl test QL > "$QL/out" 2>&1; QLR="$QLR$? $(kv ok < "$QL/out") $(sed -n 's/^r=.*|\([^|]*\)|\([^|]*\)$/\1 \2/p' "$QL/out" | LC_ALL=C sort | tr '\n' ' ')"
        for n in wg-QL-1 awg-QL-2; do
            check "$d: ${n%%-*}, tunnel on: the words stay, nothing of the quoted line" "words 0" "$(ql_said "[ERROR] ${n%%-*} setconf ($n): ")"
            check "$d: ${n%%-*}, speed test: the words stay, nothing of the quoted line" "words 0" "$(ql_said "[WARN] speed test: ${n%%-*} setconf ($n): ")"
        done
        check "$d: no key in ctl log, the report or a file but the tunnels'" "0 0 " "$(ctl log 200 2>&1 | grep -acF "$QLK") $(ctl diag 2>&1 | grep -acF "$QLK") $(grep -rlaF "$QLK" "$WGS_DATA" "$MOD" 2>/dev/null | grep -v "^$WGS_DATA/tunnels/" | sed 's#.*/##' | tr '\n' ' ')"
        check "$d: state, error name, result and exit codes as ever" \
            "0 error wg_setconf_failed 1, 0 error awg_setconf_failed 1, 0 1 awg-QL-2 failed wg-QL-1 failed " "$QLR"
    done <<EOF
a line without a '|Name = Bob phonePresharedKey = $QLK||
a ' in the line|Name = Bob's phonePresharedKey = $QLK||
a ' and a \` in the line|Name = Bob's \`phone\`PresharedKey = $QLK||
a byte that is no UTF-8 in the line|Name = Bob\\0377 phonePresharedKey = $QLK||
two messages with a quote|Name = Bob's phonePresharedKey = $QLK|Name or service not known: \`o'brien.example.com:51820'. Trying again in 1.00 seconds...|Name or service not known: 
EOF
    ctl down >/dev/null 2>&1; ctl removeall >/dev/null 2>&1
    unset WGS_WG WGS_AWG WGS_AWG_SYS
    export WGS_LINKTYPE=veth WGS_IP="$ql_ip0"
    rm -rf "$QL"
fi

if want backup_folder; then
    echo "backup_folder: something that is no file under the name of the backup zip: Backup says so, writes nothing and leaves it there"
    reset_state
    BF="$RUN/bkf"; rm -rf "$BF" "$WGS_BACKUP_ROOT"; mkdir -p "$BF"
    BFZ="$WGS_BACKUP_ROOT/wg-shield-backup.zip"; BFK=BfBfBfBfBfBfBfBfBfBfBfBfBfBfBfBfBfBfBfBfBfA=
    for n in 1 2; do
        conf "$WGS_DL/wg-BF-$n.conf" "203.0.113.16$n:51820"; sed -i "s#^PrivateKey = .*#PrivateKey = $BFK#" "$WGS_DL/wg-BF-$n.conf"
    done
    ctl import wg-BF-1.conf >/dev/null
    # everything in the backup folder and where a link leads: type, name, a file's size
    bf_tree() { find "$WGS_BACKUP_ROOT" "$BF/target" \( -type f -printf '%y %P %s;\n' \) -o -printf '%y %P;\n' 2>/dev/null | LC_ALL=C sort | tr -d '\n'; }
    # files with the key that are neither the tunnels nor their exports (a zip of the module is not compressed)
    bf_keys() { grep -rlaF "$BFK" "$RUN" 2>/dev/null | grep -v -e "^$WGS_DATA/tunnels/" -e "^$WGS_DL/" | sed "s#^$RUN/##" | tr '\n' ' '; }
    # bf_says OUTPUT WORD: ok=, an error that names the path, the word in it, "saved"
    bf_says() {
        e=$(printf '%s\n' "$1" | sed -n 's/^error=//p')
        echo "$(printf '%s\n' "$1" | kv ok) $(printf '%s\n' "$e" | grep -cF "$BFZ") $(printf '%s\n' "${e//"$BFZ"/}" | grep -ciE "$2") $(printf '%s\n' "$1" | grep -c '^backed_up=')"
    }
    while IFS='|' read -r d make word; do
        rm -rf "$WGS_BACKUP_ROOT" "$BF/target"; mkdir -p "$WGS_BACKUP_ROOT" "$BF/target"; eval "$make"
        t0=$(bf_tree); out=$(ctl backup 2>&1); rc=$?
        check "$d: an error that names the path and says what it is, exit 1" "0 1 1 0 rc=1" "$(bf_says "$out" "$word") rc=$rc"
        check "$d: still there, nothing written" "$t0" "$(bf_tree)"
        check "$d: no file with a key left anywhere" "" "$(bf_keys)"
    done <<'EOF'
an empty folder|mkdir "$BFZ"|folder
a folder with the user's files|mkdir "$BFZ"; echo mine > "$BFZ/notes.txt"; echo old > "$BFZ/wg-shield-backup.zip"|folder
a link to a folder|ln -s "$BF/target" "$BFZ"|folder|no( regular)? file|not a( regular)? file
a pipe|mkfifo "$BFZ"|no( regular)? file|not a( regular)? file
EOF
    # the other commands see no backup there
    rm -rf "$WGS_BACKUP_ROOT"; mkdir -p "$BFZ"; echo mine > "$BFZ/notes.txt"; t0=$(bf_tree)
    check "a folder there: backupinfo, restore and delbackup say there is no backup, the folder stays" "0 no backup in $WGS_BACKUP_ROOT|no backup|same" \
        "$(ctl backupinfo | kv exists) $(ctl restore 2>&1 | sed -n 's/^error=//p')|$(ctl delbackup 2>&1 | sed -n 's/^error=//p')|$([ "$(bf_tree)" = "$t0" ] && echo same || echo changed)"
    # another app makes the folder while the backup is being written (at the first gzip)
    rm -rf "$WGS_BACKUP_ROOT"
    cat > "$BF/bb" <<'EOF'
#!/bin/sh
a=$1; shift
[ "$a" = gzip ] && mkdir -p "$BF_Z"
[ -n "$BF_BB" ] && exec "$BF_BB" "$a" "$@"
exec "$a" "$@"
EOF
    chmod 755 "$BF/bb"
    out=$(BF_Z="$BFZ" BF_BB="${WGS_TEST_BB:-}" WGS_BB="$BF/bb" ctl backup 2>&1); rc=$?
    check "a folder made there while the backup runs: the same error" "0 1 1 0 rc=1" "$(bf_says "$out" folder) rc=$rc"
    check "a folder made there while the backup runs: it stays empty, no file with a key left anywhere" "0 " "$(find "$BFZ" -mindepth 1 | grep -c .) $(bf_keys)"

    # what works stays as it is
    rm -rf "$WGS_BACKUP_ROOT"
    out=$(ctl backup 2>&1)
    check "no folder wg-shield yet: the first backup" "1 1 backup-info.txt wg-BF-1.conf" "$(printf '%s\n' "$out" | kv ok) $(printf '%s\n' "$out" | kv backed_up) $(unzip -Z1 "$BFZ" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
    check "it is the only file there" "wg-shield-backup.zip" "$(ls -A "$WGS_BACKUP_ROOT")"
    ctl import wg-BF-2.conf >/dev/null; out=$(ctl backup 2>&1)
    check "a backup is there: replaced, the only file there" "1 2 backup-info.txt wg-BF-1.conf wg-BF-2.conf|wg-shield-backup.zip" "$(printf '%s\n' "$out" | kv ok) $(printf '%s\n' "$out" | kv backed_up) $(unzip -Z1 "$BFZ" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')|$(ls -A "$WGS_BACKUP_ROOT")"
    check "the key is in the backup and in no other file" "sdcard/wg-shield/wg-shield-backup.zip " "$(bf_keys)"
    rm -rf "$BF" "$WGS_BACKUP_ROOT" "$WGS_DL"/wg-BF-*.conf
fi

if want backup_changed; then
    echo "backup_changed: a backup zip that was changed since it was saved here: backupinfo, restore and the log say so, it is restored all the same"
    BC="$RUN/bkc"; rm -rf "$BC" "$WGS_BACKUP_ROOT"; mkdir -p "$BC/nosum"; BCZ="$WGS_BACKUP_ROOT/wg-shield-backup.zip"
    BCW='changed since it was saved here'       # the words of the card (tests/webui_rows.js), the note and the log
    BCI='ok file exists tunnels created favorites size '; BCR='ok replaced imported skipped favorites '
    # the backup of another phone: a data and a backup folder of its own, the same tunnel name, another server, the same size
    conf "$WGS_DL/wg-BC-1.conf" 198.51.100.15:51820
    ( export WGS_DATA="$BC/data" WGS_BACKUP_ROOT="$BC/sd"; ctl import wg-BC-1.conf; ctl backup ) >/dev/null 2>&1
    cp "$BC/sd/wg-shield-backup.zip" "$BC/other.zip"
    conf "$WGS_DL/wg-BC-1.conf" 203.0.113.170:51820; conf "$WGS_DL/wg-BC-2.conf" 203.0.113.171:51820
    bc_new() { reset_state; rm -rf "$WGS_BACKUP_ROOT"; ctl import wg-BC-1.conf >/dev/null; ctl backup >/dev/null; cp "$BCZ" "$BC/own.zip"; }
    bc_put() { mkdir -p "$WGS_BACKUP_ROOT"; cat "$1" > "$BCZ"; }    # as an app writes into the file
    bc_chg() { ctl backupinfo 2>&1 | grep '^changed=' | tr '\n' ' '; }
    bc_keys() { printf '%s\n' "$1" | grep -v -e '^changed=' -e '^note=' | sed 's/=.*//' | tr '\n' ' '; }
    bc_note() { printf '%s\n' "$1" | grep '^note=' | grep -ciE "$BCW"; }
    bc_warn() { grep '\[WARN\]' "$WGS_DATA/logs/wg-shield.log" | grep -ciE "$BCW"; }
    bc_ep() { sed -n 's/^Endpoint = //p' "$WGS_DATA/tunnels/wg-BC-1.conf"; }
    bc_store() { grep -rlF "$(sha256sum < "$1" | cut -d' ' -f1)" "$WGS_DATA" 2>/dev/null; }    # where the hash of a zip is kept
    # a busybox with a sha256sum that fails (BC_NOSUM), an unzip that fails (BC_NOZIP)
    cat > "$BC/bb" <<'EOF'
#!/bin/sh
a=$1; shift
case "$a" in sha256sum) [ -z "$BC_NOSUM" ] || exit 1 ;; unzip) [ -z "$BC_NOZIP" ] || exit 1 ;; esac
[ -n "$BC_BB" ] && exec "$BC_BB" "$a" "$@"
exec "$a" "$@"
EOF
    printf '#!/bin/sh\nexit 1\n' > "$BC/nosum/sha256sum"; chmod 755 "$BC/bb" "$BC/nosum/sha256sum"
    bc_nosum() { PATH="$BC/nosum:$PATH" BC_NOSUM=1 BC_BB="${WGS_TEST_BB:-}" WGS_BB="$BC/bb" ctl "$@" 2>&1; }

    # the file that was saved here
    bc_new
    check "after Backup: the zip's SHA-256 is in the module's folder, not next to the zip" "yes wg-shield-backup.zip" "$([ -n "$(bc_store "$BCZ")" ] && echo yes || echo no) $(ls -A "$WGS_BACKUP_ROOT")"
    out=$(ctl backupinfo); check "as it was saved: backupinfo as ever" "$BCI|" "$(bc_keys "$out")|$(bc_chg)"
    touch -d '2026-01-02 03:04:05' "$BCZ"; b=$(bc_chg); rm -f "$BCZ"; bc_put "$BC/own.zip"
    check "another time on the file, or the same file put back: not changed" "|" "$b|$(bc_chg)"
    out=$(ctl restore 2>&1); rc=$?
    check "as it was saved: restore as ever, no note, no warning" "$BCR rc=0 0 0" "$(bc_keys "$out") rc=$rc $(printf '%s\n' "$out" | grep -c '^note=') $(bc_warn)"

    # another file, with the size and the time of the one saved here
    bc_new; touch -r "$BCZ" "$BC/t"; bc_put "$BC/other.zip"; touch -r "$BC/t" "$BCZ"
    check "the changed file has the size of the saved one" "$(stat -c %s "$BC/own.zip")" "$(stat -c %s "$BCZ")"
    out=$(ctl backupinfo)
    check "changed: backupinfo says changed=1, once" "changed=1 " "$(bc_chg)"
    check "changed: the other lines of backupinfo as ever" "$BCI" "$(bc_keys "$out")"
    out=$(ctl restore 2>&1); rc=$?
    check "changed: restored all the same, exit code and the other lines as ever" "$BCR rc=0 198.51.100.15:51820" "$(bc_keys "$out") rc=$rc $(bc_ep)"
    check "changed: restore says it in a note" 1 "$(bc_note "$out")"
    check "changed: the log has it as a warning" 1 "$(bc_warn)"
    check "changed: still so after the restore" "changed=1 " "$(bc_chg)"
    # Backup again: the new file counts, the one before it is the other one
    ctl import wg-BC-1.conf >/dev/null; out=$(ctl backup 2>&1)
    check "Backup again over a changed file: its lines as ever, not changed" "ok backed_up file favorites |1|" "$(bc_keys "$out")|$(printf '%s\n' "$out" | grep -c '^note=the backup holds your private keys')|$(bc_chg)"
    ctl import wg-BC-2.conf >/dev/null; ctl backup >/dev/null; b=$(bc_chg); bc_put "$BC/own.zip"
    check "an older copy put back by hand: not changed before, changed after" "|changed=1 " "$b|$(bc_chg)"
    check "an older copy put back by hand: restored" "1 1" "$(ctl restore 2>&1 | grep -v ' ' | kv imported) $(ctl restore 2>&1 | kv ok)"
    # a restart of the phone and Clear all
    bc_new; $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1; ctl removeall >/dev/null; b=$(bc_chg); bc_put "$BC/other.zip"
    check "after a restart and Clear all: the saved file not changed, another one changed" "|changed=1 " "$b|$(bc_chg)"
    # the zip gone, a folder in its place
    rm -f "$BCZ"; b=$(bc_chg); mkdir "$BCZ"
    check "no zip there any more, or a folder: nothing is said to be changed" "|" "$b|$(bc_chg)"

    # delbackup removes the hash
    bc_new; h=$(bc_store "$BCZ"); out=$(ctl delbackup 2>&1); b=$(bc_store "$BC/own.zip"); bc_put "$BC/other.zip"
    check "delbackup: the hash that was there is gone" "stored 1 gone" "${h:+stored} $(printf '%s\n' "$out" | kv deleted) $([ -z "$b" ] && echo gone || echo there)"
    out=$(ctl restore 2>&1)
    check "after delbackup another backup put there: not changed, restored without a note" "|1 0 0 198.51.100.15:51820" "$(bc_chg)|$(printf '%s\n' "$out" | kv ok) $(bc_note "$out") $(bc_warn) $(bc_ep)"
    # a new phone, a new install, a backup made before this version
    reset_state; out=$(ctl backupinfo); b=$(bc_chg); o2=$(ctl restore 2>&1)
    check "no hash stored: backupinfo and restore as ever, no note, no warning" "$BCI||ok imported imported skipped favorites |0 0 198.51.100.15:51820" "$(bc_keys "$out")|$b|$(bc_keys "$o2")|$(printf '%s\n' "$o2" | grep -c '^note=') $(bc_warn) $(bc_ep)"

    # a mount of its own for one command (not in every container)
    BCM=no; unshare -m mount --bind "$BC" "$BC" 2>/dev/null && BCM=yes
    # a backup that fails and keeps the old zip keeps its hash
    bc_fail() {  # bc_fail WHAT: a backup that fails in this way: its error
        case "$1" in
            unzip) BC_NOZIP=1 BC_BB="${WGS_TEST_BB:-}" WGS_BB="$BC/bb" ctl backup 2>&1 ;;
            # a mount on the zip, seen by this command only: rename(2) ends with EBUSY
            mv) unshare -m bash -c 'mount --bind "$1" "$1" || exit 3; shift; exec "$@"' sh "$BCZ" $TSH "$MOD/ctl.sh" backup 2>/dev/null ;;
            none) ctl removeall >/dev/null; ctl backup 2>&1 ;;
        esac | sed -n 's/^error=//p'
    }
    for t in "unzip|the new backup did not check out - the old one is kept" "mv|cannot replace the old backup" "none|no tunnels to back up"; do
        [ "$t" = "${t#mv}" ] || [ "$BCM" = yes ] || { echo "  skip (no mount: ${t#*|})"; continue; }
        bc_new; ctl import wg-BC-2.conf >/dev/null
        check "Backup fails (${t#*|}): the old zip stays and is not changed" "${t#*|} same |" "$(bc_fail "${t%%|*}") $(cmp -s "$BCZ" "$BC/own.zip" && echo same || echo other) |$(bc_chg)"
        bc_put "$BC/other.zip"
        check "Backup fails (${t#*|}): another file there later is a changed one" "changed=1 " "$(bc_chg)"
        bc_fail "${t%%|*}" >/dev/null
        check "Backup fails (${t#*|}) over a changed file: still a changed one" "changed=1 " "$(bc_chg)"
    done

    # no hash can be made or read: nothing fails, nothing is said to be changed
    bc_new; ctl import wg-BC-2.conf >/dev/null; out=$(bc_nosum backup); b=$(bc_chg); o2=$(ctl restore 2>&1)
    check "sha256sum fails in Backup, an older hash there: saved, not changed, restored without a note" "1 2||1 0 0" "$(printf '%s\n' "$out" | kv ok) $(printf '%s\n' "$out" | kv backed_up)|$b|$(printf '%s\n' "$o2" | kv ok) $(bc_note "$o2") $(bc_warn)"
    bc_new; bc_put "$BC/other.zip"; out=$(bc_nosum backupinfo); o2=$(bc_nosum restore)
    check "sha256sum fails in backupinfo and restore: as without a hash" "$BCI|0|$BCR|0 0 198.51.100.15:51820" "$(bc_keys "$out")|$(printf '%s\n' "$out" | grep -c '^changed=')|$(bc_keys "$o2")|$(bc_note "$o2") $(bc_warn) $(bc_ep)"
    for t in empty "cut short" "a folder"; do
        bc_new; h=$(bc_store "$BCZ"); b="no hash stored"
        if [ -n "$h" ]; then
            case "$t" in
                empty) : > "$h" ;;
                "cut short") printf '%s\n' "$(head -c 20 "$h")" > "$h" ;;
                *) rm -f "$h"; mkdir "$h"; : > "$h/x" ;;
            esac
            b=$(bc_chg); out=$(ctl restore 2>&1); b="$b|$(printf '%s\n' "$out" | kv ok) $(bc_note "$out")"
            out=$(ctl backup 2>&1); b="$b|$(printf '%s\n' "$out" | kv ok) $(bc_chg)"
        fi
        check "the stored hash is $t: not changed, restored without a note, Backup works" "|1 0|1 " "$b"
    done
    # the module's folder is on a full disk (a small tmpfs, seen by this command only; state/, tunnels/ and logs/ stay)
    if [ "$BCM" = yes ]; then
        cat > "$BC/full" <<'EOF'
#!/usr/bin/env bash
D=$WGS_DATA; K=$1; shift; mkdir -p "$K"
mount --bind "$D" "$K" && mount -t tmpfs -o size=64k,mode=700 bc "$D" || exit 3
for e in "$K"/* "$K"/.[!.]*; do
    [ -e "$e" ] || continue
    case "${e##*/}" in state|tunnels|logs) mkdir "$D/${e##*/}"; mount --bind "$e" "$D/${e##*/}" || exit 3 ;; *) cp -a "$e" "$D/" ;; esac
done
cat /dev/zero > "$D/fill" 2>/dev/null
echo x 2>/dev/null > "$D/more"; [ -s "$D/more" ] && echo "room left"; rm -f "$D/more"
for c in backup backupinfo restore; do echo "-- $c"; "$@" "$c"; done
EOF
        chmod 755 "$BC/full"
        bc_new; ctl import wg-BC-2.conf >/dev/null; out=$(unshare -m "$BC/full" "$BC/keep" $TSH "$MOD/ctl.sh" 2>/dev/null)
        check "no room for the new hash, an older one there: saved, not changed, restored without a note" "0 1 1 1|2|0 0 0" "$(printf '%s\n' "$out" | grep -c '^room left') $(printf '%s\n' "$out" | kv ok | tr '\n' ' ' | sed 's/ $//')|$(printf '%s\n' "$out" | kv backed_up)|$(printf '%s\n' "$out" | grep -c '^changed=') $(bc_note "$out") $(bc_warn)"
    else
        echo "  skip (no mount: a full disk)"
    fi

    # the tunnel that is on, the backup holds another file of its name
    bc_new; date +%s > "$STATE/fake_hs"; ctl up wg-BC-1 >/dev/null; b="$(st state) $(st endpoint) $(route_of)"
    bc_put "$BC/other.zip"; ctl restore >/dev/null 2>&1; b="$b|$(st state) $(st endpoint) $(route_of)"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null
    check "restore over the tunnel that is on: it stays on, its new file is loaded at the next check" "up 203.0.113.170:51820 wgs0|up 203.0.113.170:51820 wgs0|up 198.51.100.15:51820 wgs0" "$b|$(st state) $(st endpoint) $(route_of)"
    h=$(sed -n '/<h3>Backup and restore/,/<h3>Import/p' "$REPO/webroot/help.html" | sed 's/<[^>]*>//g' | tr '\n' ' ')
    check "help, Backup and restore: the tunnel that is on stays on, its file is loaded at the next check, not that it is not changed" "1 1 0" "$(printf '%s\n' "$h" | grep -ciE 'stays on') $(printf '%s\n' "$h" | grep -ciE 'next check') $(printf '%s\n' "$h" | grep -cF 'The tunnel that is on is not changed')"
    check "help, Backup and restore: apps with access to all files can read and change the backup" 1 "$(printf '%s\n' "$h" | grep -ciE 'access to all files[^.]*read (and|or) change')"
    ctl down >/dev/null; rm -rf "$BC" "$WGS_BACKUP_ROOT" "$WGS_DL"/wg-BC-*.conf
fi

if want v6_bound; then
    echo "v6_bound: IPv6 of a socket bound to an interface by name does not go around a tunnel that carries IPv6; all else goes where it went"
    reset_state; rm -rf "$WGS_IPT_DIR"
    export WGS_IP="$FAKES/ipn"                       # netd's tables by name, as on the phone
    echo 0 > "$WGS_PROC6/all/disable_ipv6"; mkdir -p "$WGS_PROC6/wgs0"; echo 0 > "$WGS_PROC6/wgs0/disable_ipv6"
    cp "$RUN/networks" "$RUN/vb.networks"; cp "$WGS_RT_TABLES" "$RUN/vb.rt"
    VBLOG="$WGS_DATA/logs/wg-shield.log"; X=2001:db8:ffff::7
    # vb_net IFACE N TABLE: an interface with the prefix 2001:db8:N::/64 and netd's routes for it; netd's rule for
    # sockets bound to it (17000, RouteController.cpp RULE_PRIORITY_OUTPUT_INTERFACE)
    vb_net() {
        ip link show "$1" >/dev/null 2>&1 || { ip link add "$1" type veth peer name "$1p"; ip link set "$1p" up; ip link set "$1" up; }
        ip -6 addr add "2001:db8:$2::50/64" dev "$1" nodad
        ip -6 route add "2001:db8:$2::/64" dev "$1" table "$3"; ip -6 route add fe80::/64 dev "$1" table "$3"
        ip -6 route add default via "2001:db8:$2::1" dev "$1" table "$3"
        ip -6 rule add pref 17000 iif lo oif "$1" lookup "$3"
    }
    vb_mark() { ip "$1" rule "$2" pref 16000 fwmark "$3" iif lo lookup "$4"; }      # vb_mark -4|-6 add|del MARK/MASK TABLE
    # Wi-Fi (100, the default one), mobile data (101), the operator's networks on interfaces of their own: IMS (102,
    # permission SYSTEM) and MMS (104), and a hotspot on ap0
    vb_net wlan0 1 1028; vb_net rmnet0 2 1029; vb_net rmnet1 3 1030; vb_net rmnet2 4 1031; vb_net ap0 9 97
    ip -6 route del default table 97
    printf '%s\n' "1029 rmnet0" "1030 rmnet1" "1031 rmnet2" >> "$WGS_RT_TABLES"
    printf '%s\n' "101 INTERNET&NOT_RESTRICTED&TRUSTED&VALIDATED" "102 IMS&INTERNET&NOT_RESTRICTED" "104 MMS&NOT_RESTRICTED&TRUSTED" >> "$RUN/networks"
    vb_mark -6 add 0x10064/0x1ffff 1028
    for f in -4 -6; do vb_mark $f add 0x10065/0x1ffff 1029; vb_mark $f add 0xd0066/0xdffff 1030; vb_mark $f add 0x10068/0x1ffff 1031; done
    ip -6 rule add pref 21000 iif ap0 lookup 1028            # tethering
    ip -6 rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ip -6 rule add pref 32000 unreachable
    # vb WHAT...: the way of IPv6, "ip route get" words; with "oif NAME" the kernel looks it up as for a socket bound
    # to NAME (ip6_route_output_flags: RT6_LOOKUP_F_IFACE)
    vb() { r=$(ip -6 route get "$@" 2>&1 | head -n 1); case "$r" in *" dev "*) r=${r#* dev }; echo "${r%% *}" ;; *) echo blocked ;; esac; }
    # vb_bound IFACE NETID: to the internet, bound to IFACE: no mark, netd's mark of an ordinary socket, the network picked
    vb_bound() { echo "$(vb $X oif "$1") $(vb $X oif "$1" mark "$2") $(vb $X oif "$1" mark "0x100${2#0x}")"; }
    vb_n() { ip -6 rule | grep -c '^5023:'; }
    vb_ours() { { ip rule; ip -6 rule; } | grep -c '^50[0-9][0-9]:'; }
    # rules check warnings, and how the kernel's rules differ from the wanted ones (rules_lack: without --map-auto only)
    vb_warns() { if [ "${WGS_UIDS:-}" = 1 ]; then echo "$(grep -c ' rules check: ' "$VBLOG") "; else echo "$(rules_warns) $(rules_lack)"; fi; }
    vb_fast() { $TSH -c '. "$WGS_MODDIR/sh/common.sh"; . "$WGS_MODDIR/sh/tunnels.sh"; . "$WGS_MODDIR/sh/net.sh"; fast_capture "$1"' fc "16000:	from all fwmark $1/0x1ffff iif lo lookup $2"; }
    # the sentences that say "as today", in one line each
    vb_lan() { echo "$(vb 2001:db8:1::77) $(vb 2001:db8:1::77 oif wlan0) $(vb 2001:db8:1::77 oif wlan0 mark 0x10064) $(vb fe80::77 oif wlan0) $(vb fe80::77 oif wlan0 mark 0x10064) $(vb ff02::fb oif wlan0) $(vb ff02::1:2 oif wlan0) $(vb ff02::1:2 oif rmnet0) $(vb 2001:db8:2::77 oif rmnet0 mark 0x10065)"; }
    vb_lan0="wlan0 wlan0 wlan0 wlan0 wlan0 wlan0 wlan0 rmnet0 rmnet0"
    vb_ops() { echo "$(vb $X mark 0xd0066) $(vb $X oif rmnet1) $(vb $X oif rmnet1 mark 0xd0066) $(vb $X mark 0x10068) $(vb $X oif rmnet2) $(vb $X oif rmnet2 mark 0x10068)"; }
    vb_ops0="rmnet1 rmnet1 rmnet1 rmnet2 rmnet2 rmnet2"
    vb_free() { echo "$(vb $X) $(vb $X mark 0x64) $(vb $X mark 0x10064) $(vb $X mark 0x10065)"; }

    for n in 1 2 3; do
        conf "$WGS_DL/wg-VB-$n.conf" "203.0.113.$((n + 220)):51820"
        [ "$n" = 3 ] || sed -i 's#^Address = .*#Address = 10.2.0.2/32, fd00:2::2/128#; s#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#' "$WGS_DL/wg-VB-$n.conf"
        [ "$n" != 2 ] || sed -i 's#^Endpoint = .*#Endpoint = [2001:db8:e::1]:51820#' "$WGS_DL/wg-VB-2.conf"
        ctl import "wg-VB-$n.conf" >/dev/null
    done
    ctl set gpay 0 >/dev/null; ctl set checks off >/dev/null
    date +%s > "$STATE/fake_hs"; ctl up wg-VB-1 >/dev/null
    check "up, IPv6 through the tunnel, Wi-Fi the default network, mobile data captured, IMS and MMS outside" "up tunnel wlan0/default,rmnet0/tunnel,rmnet1/outside,rmnet2/outside" "$(st state) $(st ipv6) $(st nets)"
    check "a socket that is not bound (root's too), also with a network picked: into the tunnel" "wgs0 wgs0 wgs0 wgs0" "$(vb_free)"
    check "bound to the default network's interface (no mark, its mark, the network picked): blocked" "blocked blocked blocked" "$(vb_bound wlan0 0x64)"
    check "bound to the interface of mobile data kept up next to it: blocked" "blocked blocked blocked" "$(vb_bound rmnet0 0x65)"
    check "one network picked, bound to the interface of another: blocked, its LAN stays reachable" "blocked blocked blocked wlan0 rmnet0" "$(vb $X oif wlan0 mark 0x10065) $(vb $X oif rmnet0 mark 0x10064) $(vb $X oif wlan0 mark 0x10068) $(vb 2001:db8:1::77 oif wlan0 mark 0x10065) $(vb 2001:db8:2::77 oif rmnet0 mark 0x10064)"
    if command -v python3 >/dev/null; then
        # real sockets with netd's mark of an ordinary app socket; what comes out is read at the Wi-Fi's other end,
        # up to a last packet to ff02::1 that is always sent
        cat > "$RUN/vb.py" <<'EOF'
import socket
r = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x86dd)); r.bind(("wlan0p", 0)); r.settimeout(10)
i = socket.if_nametoindex("wlan0"); info = [(41, 50, bytes(16) + i.to_bytes(4, __import__("sys").byteorder))]
def send(text, to, bind=False, anc=[]):
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, 36, 0x64)
    if bind: s.setsockopt(socket.SOL_SOCKET, 25, b"wlan0\0")
    try: s.sendmsg([text], anc, 0, to)
    except OSError: pass
to = ("2001:db8:ffff::7", 4433)
send(b"made-up plain", to); send(b"made-up device", to, bind=True); send(b"made-up pktinfo", to, anc=info)
send(b"made-up last", ("ff02::1", 4433, 0, i), bind=True)
seen = []
try:
    while "last" not in seen:
        p = r.recv(2000)
        seen += [w for w in ("plain", "device", "pktinfo", "last") if b"made-up " + w.encode() in p]
except socket.timeout: seen.append("timeout")
print(" ".join(seen))
EOF
        ip -6 neigh replace 2001:db8:1::1 lladdr 02:00:00:00:00:01 dev wlan0 nud permanent
        check "real sockets, what leaves on the Wi-Fi: not the plain one, not SO_BINDTODEVICE, not IPV6_PKTINFO" "last" "$(python3 -I "$RUN/vb.py" 2>&1 | tail -n 1)"
    else
        echo "  skip real sockets (no python3)"
    fi
    check "LAN, link-local, multicast and DHCPv6 stay on the network" "$vb_lan0" "$(vb_lan)"
    check "hotspot: a guest's packets go on as netd sends them, the phone reaches its guests" "wlan0 ap0 ap0" "$(vb $X from 2001:db8:9::5 iif ap0) $(vb 2001:db8:9::5) $(vb 2001:db8:9::5 oif ap0 mark 0x10063)"
    check "a ping bound to wgs0 goes through the tunnel" wgs0 "$(vb $X oif wgs0)"
    check "IMS and MMS stay outside, also a daemon bound to their interface without a mark" "$vb_ops0" "$(vb_ops)"
    check "the tunnel's own packets go to its server on the network" wlan0 "$(ip route get 203.0.113.221 | sed -n 's/.* dev \([^ ]*\).*/\1/p')"
    w0=$(grep -c WARN "$VBLOG"); ctl status >/dev/null; ctl status >/dev/null
    check "the next ticks repair nothing, no rules check warning, the kernel has the wanted rules" "$w0 0 " "$(grep -c WARN "$VBLOG") $(vb_warns)"
    while ip -6 rule del pref 5023 2>/dev/null; do :; done; ctl status >/dev/null
    check "someone else removes these rules: blocked again after the next tick" "blocked blocked blocked" "$(vb_bound wlan0 0x64)"

    # a second Wi-Fi comes (105), captured by the network watch before any pass
    vb_net wlan1 5 1032; echo "1032 wlan1" >> "$WGS_RT_TABLES"; echo "105 INTERNET&NOT_RESTRICTED&TRUSTED" >> "$RUN/networks"
    for f in -4 -6; do vb_mark $f add 0x10069/0x1ffff 1032; done
    vb_fast 0x10069 wlan1
    check "a new network, before any pass: bound to its interface: blocked" "blocked blocked blocked" "$(vb_bound wlan1 0x69)"
    # one more (106), its interface name not in rt_tables yet (netd adds it a moment later)
    vb_net rmnet3 6 1033; echo "106 INTERNET&NOT_RESTRICTED&TRUSTED" >> "$RUN/networks"
    for f in -4 -6; do vb_mark $f add 0x1006a/0x1ffff 1033; done
    vb_fast 0x1006a 1033; b="$(vb $X oif rmnet3 mark 0x6a) $(vb $X oif rmnet3 mark 0x1006a)"; o="$(vb_ops) $(vb_lan) $(vb_free)"
    ctl status >/dev/null
    check "a new network whose name is not known, before any pass and after it: blocked by its mark" "blocked blocked|blocked blocked" "$b|$(vb $X oif rmnet3 mark 0x6a) $(vb $X oif rmnet3 mark 0x1006a)"
    check "the same: IMS and MMS daemons, the LAN and sockets that are not bound as ever" "$vb_ops0 $vb_lan0 wgs0 wgs0 wgs0 wgs0|$vb_ops0 $vb_lan0 wgs0 wgs0 wgs0 wgs0" "$o|$(vb_ops) $(vb_lan) $(vb_free)"
    echo "1033 rmnet3" >> "$WGS_RT_TABLES"; ctl status >/dev/null
    check "its name known: without a mark blocked too at the next tick; the second Wi-Fi still is" "blocked blocked blocked|blocked blocked blocked" "$(vb_bound rmnet3 0x6a)|$(vb_bound wlan1 0x69)"
    # both go, one of them with its interface
    for f in -4 -6; do vb_mark $f del 0x10069/0x1ffff 1032; vb_mark $f del 0x1006a/0x1ffff 1033; done
    ip link del wlan1; sed -i '/^103[23] /d' "$WGS_RT_TABLES"; sed -i '/^10[56] /d' "$RUN/networks"; ctl status >/dev/null
    check "networks that have gone leave no rule" 0 "$({ ip rule; ip -6 rule; } | grep '^50' | grep -cE 'fwmark 0x6[9a]/|oif (wlan1|rmnet3)')"
    # the MMS network as the network watch sees it: captured until the next pass
    vb_fast 0x10068 rmnet2; ctl status >/dev/null
    check "an MMS network captured at once is let out by the next pass, for a daemon without a mark as well" "$vb_ops0 0" "$(vb_ops) $({ ip rule; ip -6 rule; } | grep '^50' | grep -cE 'fwmark 0x68/|oif rmnet2')"
    check "networks came and went: no rules check warning, the kernel has the wanted rules" "0 " "$(vb_warns)"

    # no default network; a server with an IPv6 address
    ip rule del pref 31000; ctl status >/dev/null
    check "no default network: bound to the Wi-Fi's or mobile data's interface: blocked" "blocked blocked blocked blocked blocked blocked" "$(vb_bound wlan0 0x64) $(vb_bound rmnet0 0x65)"
    ip rule add pref 31000 fwmark 0x0/0xffff iif lo lookup 1028
    ctl up wg-VB-2 >/dev/null
    check "a server with an IPv6 address: the tunnel's own packets reach it, the rest as before" "up tunnel wlan0 wgs0 wgs0 wgs0 wgs0" "$(st state) $(st ipv6) $(vb 2001:db8:e::1) $(vb_free)"

    # no handshake, kill switch on / off
    echo $(( $(date +%s) - 300 )) > "$STATE/fake_hs"; ctl status >/dev/null
    check "the tunnel does not answer, kill switch on: blocked" "handshaking blocked blocked blocked" "$(st state) $(vb_bound wlan0 0x64)"
    ctl set killswitch 0 >/dev/null; ctl status >/dev/null
    check "the tunnel does not answer, kill switch off: direct, no rule 5023" "wlan0 wlan0 wlan0 0" "$(vb_bound wlan0 0x64) $(vb_n)"
    date +%s > "$STATE/fake_hs"; ctl status >/dev/null; ctl set killswitch 1 >/dev/null; ctl status >/dev/null
    b="$(st state) $(vb_free)"; ctl pause 5 >/dev/null
    check "up again, then paused: direct, nothing of ours left" "up wgs0 wgs0 wgs0 wgs0|paused wlan0 wlan0 wlan0 0 0" "$b|$(st state) $(vb_bound wlan0 0x64) $(vb_n) $(vb_ours)"
    ctl resume >/dev/null; b="$(st state)"
    printf '%s\n' "==== ClientModeManager instance: ConcreteClientModeManager{id=7 iface=wlan0 role=ROLE_CLIENT_PRIMARY} ====" 'Wifi is connected to "Home Net"' 'WifiInfo: SSID: "Home Net"' > "$RUN/wifi_status"
    ctl trust add 'Home Net' >/dev/null
    check "on a trusted Wi-Fi: direct, nothing of ours left" "up|trusted_wifi wlan0 wlan0 wlan0 0 0" "$b|$(st reason) $(vb_bound wlan0 0x64) $(vb_n) $(vb_ours)"
    ctl trust del 'Home Net' >/dev/null; rm -f "$RUN/wifi_status"; ctl status >/dev/null
    b="$(st state) $(st ipv6)"; ctl up wg-VB-3 >/dev/null
    vb_fast 0x10069 1032                                    # a network that netd takes back at once
    check "switched to an IPv4-only tunnel: no rule 5023, also none for a new network, IPv6 blocked as ever" "up tunnel|up blocked 0 blocked blocked blocked blocked" "$b|$(st state) $(st ipv6) $(vb_n) $(vb_bound wlan0 0x64) $(vb $X)"
    ctl status >/dev/null
    check "after all this: no rules check warning, the kernel has the wanted rules" "0 " "$(vb_warns)"
    # uid 0 stands for Android's check and the login page: a namespace without --map-auto knows no other uid
    ctl up wg-VB-1 >/dev/null; echo 0 > "$STATE/exempt_uids"; ctl status >/dev/null
    check "Android's check and the login page, bound to the interface too: out on the network they are for" "wlan0 wlan0 rmnet0 rmnet0" "$(vb $X mark 0x10064) $(vb $X mark 0x10064 oif wlan0) $(vb $X mark 0x10065) $(vb $X mark 0x10065 oif rmnet0)"
    b="$(st state) $(st ipv6)"; ctl down >/dev/null
    check "off: direct, nothing of ours left" "up tunnel|off wlan0 wlan0 wlan0 0 0" "$b|$(st state) $(vb_bound wlan0 0x64) $(vb_n) $(vb_ours)"

    # the fake network as it was
    for f in -4 -6; do vb_mark $f del 0x10065/0x1ffff 1029; vb_mark $f del 0xd0066/0xdffff 1030; vb_mark $f del 0x10068/0x1ffff 1031; done
    vb_mark -6 del 0x10064/0x1ffff 1028; while ip -6 rule del pref 17000 2>/dev/null; do :; done
    for p in 21000 31000 32000; do ip -6 rule del pref $p; done
    for i in rmnet0 rmnet1 rmnet2 rmnet3 ap0; do ip link del $i; done
    ip -6 neigh del 2001:db8:1::1 dev wlan0 2>/dev/null
    ip -6 route flush table 1028; ip -6 addr del 2001:db8:1::50/64 dev wlan0
    cp "$RUN/vb.networks" "$RUN/networks"; cp "$RUN/vb.rt" "$WGS_RT_TABLES"
    echo 1 > "$WGS_PROC6/all/disable_ipv6"; export WGS_IP="$REALIP"
    rm -f "$RUN"/vb.* "$WGS_DL"/wg-VB-*.conf
fi

if want capture_race; then
    echo "capture_race: a pass that read the networks before a new one came up leaves alone what the network watch put in for it"
    reset_state
    CR="$RUN/cr"; rm -rf "$CR"; mkdir -p "$CR/wg-shield"; : > "$CR/asked"; CRLOG="$WGS_DATA/logs/wg-shield.log"
    cp "$RUN/networks" "$CR/networks"; cp "$WGS_RT_TABLES" "$CR/rt"
    # no uidrange rule in this case (a namespace without --map-auto refuses them, and the log then rightly says so):
    # no uid kept out (5014), and the default network is no Wi-Fi by its name (5016)
    sed -i 's/^1028 .*/1028 eth0/' "$WGS_RT_TABLES"; mkdir -p "$STATE"; : > "$STATE/exempt_uids"
    cr_warns() { grep -c ' rules check: ' "$CRLOG"; }
    # no lookup gets an answer. The first resolver's takes 1 s while CR/slow or CR/hold is there, and goes on until
    # CR/hold is gone (10 s at most): then a pass has read the networks and waits. A line in CR/asked each time
    cat > "$CR/wait" <<'EOF'
#!/bin/sh
D=${0%/*}
[ -e "$D/hold" ] || [ -e "$D/slow" ] || exit 0
echo x >> "$D/asked"; sleep 1
i=0; while [ -e "$D/hold" ] && [ $i -lt 90 ]; do sleep 0.1; i=$((i + 1)); done
EOF
    cat > "$CR/bb" <<'EOF'
#!/bin/sh
case "$1" in --list) printf 'nslookup\ntimeout\n'; exit 0 ;; timeout) ;; *) exit 1 ;; esac
case "$*" in *" 1.1.1.1") "${0%/*}/wait" ;; esac
exit 143
EOF
    printf '#!/bin/sh\n"%s/wait"\nexec "%s" "$@"\n' "$CR" "$FAKES/dumpsys" > "$CR/dumpsys"
    printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$CR/inotifyd"
    # ip: a network comes up right after the rules were listed, before the one who asked has the answer
    cat > "$CR/ip" <<EOF
#!/bin/sh
[ "\$*" = rule ] && [ -e "$CR/now" ] || exec "$REALIP" "\$@"
rm -f "$CR/now"; o=\$("$REALIP" rule); WGS_IP="$REALIP" "$CR/comes" >/dev/null 2>&1; printf '%s\n' "\$o"
EOF
    # comes MARK TABLE: netd creates a network, the network watch sees it
    cat > "$CR/comes" <<EOF
#!/bin/sh
for f in -4 -6; do "$REALIP" \$f rule add pref 16000 fwmark "\${1:-0x10065}/0x1ffff" iif lo lookup "\${2:-1029}"; done
exec $TSH -c '. "\$WGS_MODDIR/sh/common.sh"; . "\$WGS_MODDIR/sh/tunnels.sh"; . "\$WGS_MODDIR/sh/net.sh"; fast_capture "\$1"' fc "16000:	from all fwmark \${1:-0x10065}/0x1ffff iif lo lookup \${2:-1029}"
EOF
    chmod 755 "$CR"/wait "$CR"/bb "$CR"/dumpsys "$CR"/inotifyd "$CR"/ip "$CR"/comes
    cr_goes() { for f in -4 -6; do ip $f rule del pref 16000 fwmark "$1/0x1ffff"; done; }
    cr_n() { grep -c . "$CR/asked"; }
    cr_until() { _n=0; until "$@"; do [ "$_n" -lt 100 ] || return 1; sleep 0.1; _n=$((_n + 1)); done; }          # 10 s at most
    cr_asked() { [ "$(cr_n)" -ge "$1" ]; }
    cr_idle() { cr_asked "$1" && [ ! -d "$STATE/lock" ]; }
    cr_has() { ip rule | grep -q "^5022:.*fwmark $1/0xffff"; }
    cr_rules() { { ip rule; ip -6 rule; } | grep '^50' | grep -c "fwmark $1/0xffff"; }
    cr_gone() { [ "$(cr_rules "$1")" = 0 ]; }
    cr_lists() { case ",$(st nets)," in *",$1,"*) [ ! -d "$STATE/lock" ] ;; *) return 1 ;; esac; }
    cr_dev() { r=$(ip $1 route get $2 mark "$3" 2>&1 | head -n 1); case "$r" in *" dev "*) r=${r#* dev }; echo "${r%% *}" ;; *) echo blocked ;; esac; }
    # cr_safe MARK: where sockets go that picked this network: safe, or the way around
    cr_safe() { _a=$(cr_dev -4 198.51.100.7 "$1"); _b=$(cr_dev -6 2001:db8:ffff::7 "$1"); case "$_a $_b" in wgs0\ blocked|blocked\ blocked) echo safe ;; *) echo "around the tunnel (IPv4 $_a, IPv6 $_b)" ;; esac; }
    # cr_begin COMMAND: a pass that has read the networks and waits; cr_end: it goes on to its end
    cr_begin() { _c=$(cr_n); : > "$CR/hold"; ctl "$1" > "$CR/out" 2>&1 & cr_p=$!; cr_until cr_asked $((_c + 1)) || echo "    the pass did not get to its lookup"; }
    cr_end() { rm -f "$CR/hold"; wait "$cr_p" 2>/dev/null; }

    # mobile data and what comes up later on rmnet0, an MMS network on rmnet2
    for i in "rmnet0 10.64.0 1029" "rmnet2 10.65.0 1031"; do
        set -- $i
        ip link add "$1" type veth peer name "$1p"; ip link set "$1p" up; ip link set "$1" up; ip addr add "$2.2/24" dev "$1"
        ip route add "$2.0/24" dev "$1" table "$3"; ip route add default via "$2.1" dev "$1" table "$3"; ip -6 route add default dev "$1" table "$3"
        echo "$3 $1" >> "$WGS_RT_TABLES"
    done
    set --
    printf '%s\n' "101 INTERNET&NOT_RESTRICTED&TRUSTED" "103 INTERNET&NOT_RESTRICTED&TRUSTED" "104 MMS&NOT_RESTRICTED&TRUSTED" >> "$RUN/networks"
    conf "$WGS_DL/wg-CR-1.conf" vpn.example.com:51820; conf "$WGS_DL/wg-CR-2.conf" 203.0.113.231:51820
    for n in 1 2; do ctl import "wg-CR-$n.conf" >/dev/null; done
    ctl set gpay 0 >/dev/null; ctl set checks off >/dev/null
    export WGS_BB="$CR/bb" WGS_DUMPSYS="$FAKES/dumpsys" WGS_INOTIFYD="$CR/inotifyd"
    ctl up wg-CR-1 >/dev/null

    # ---- the real watchdog next to a poll of the page; no pass by the clock for 60 s
    : > "$CR/slow"; rm -f "$STATE/monitor.pid"
    WGS_FAST=0 WGS_TICK=60 $TSH "$MOD/service.sh" </dev/null >/dev/null 2>&1 & cr_w=$!
    cr_until cr_idle 2                                       # its first pass, and one more once the network watch runs
    check "precondition: the server's name is not found, blocked; watchdog and network watch run" "handshaking resolving blocked yes" "$(st state) $(st reason) $(route_of) $(kill -0 "$cr_w" "$(cat "$STATE/monitor.pid")" 2>/dev/null && echo yes || echo no)"
    cr_begin poll
    for m in "0x10065 1029" "0x10068 1031"; do ip rule add pref 16000 fwmark "${m% *}/0x1ffff" iif lo lookup "${m#* }"; done
    cr_until cr_has 0x65; cr_until cr_has 0x68
    check "two networks come up while a poll of the page waits for its lookup: captured at once" "yes yes yes" "$(cr_has 0x65 && echo yes || echo no) $(cr_has 0x68 && echo yes || echo no) $([ -d "$STATE/lock" ] && echo yes || echo no)"
    rm -f "$CR/hold"; n=0; o=0; e=$(( $(date +%s) + 12 ))
    while ! cr_lists 1029/checking && [ "$(date +%s)" -lt "$e" ]; do
        n=$((n + 1)); [ "$(cr_dev -4 198.51.100.7 0x10065)" != rmnet0 ] || o=$((o + 1))
        sleep 0.03
    done
    wait "$cr_p"
    check "from then until the watchdog's next pass is over, a socket bound to the new network goes around the tunnel" "never" "$([ "$n" -gt 0 ] || echo "nothing looked at"; [ "$o" = 0 ] && echo never || echo "yes, at $o of $n looks")"
    check "that pass came by itself: the new network judged and in the tunnel, the MMS network out again" "1028/default,1029/checking,1031/outside blocked rmnet2 0" "$(st nets) $(cr_dev -4 198.51.100.7 0x10065) $(cr_dev -4 198.51.100.7 0x10068) $(cr_rules 0x68)"
    check "no rules check warning" 0 "$(cr_warns)"
    ip rule del pref 16000 fwmark 0x10065/0x1ffff; cr_until cr_gone 0x65
    check "the network goes: its rules go at the watchdog's next pass" 0 "$(cr_rules 0x65)"
    cr_until cr_lists 1028/default; kill "$cr_w"; wait "$cr_w" 2>/dev/null
    ip rule del pref 16000 fwmark 0x10068/0x1ffff; rm -f "$CR/slow"; ctl status >/dev/null

    # ---- the same step by step, no watchdog: CR/comes does what its network watch does
    cr_begin status; "$CR/comes"; b=$(cr_safe 0x10065); cr_end
    check "a network comes up while a pass waits: in the tunnel before and after the end of the pass" "safe|safe" "$b|$(cr_safe 0x10065)"
    b=$(cr_warns); ctl status >/dev/null
    check "the same: no rules check warning by that pass or the next, which knows the network and keeps it" "0 0 1028/default,1029/checking safe" "$b $(cr_warns) $(st nets) $(cr_safe 0x10065)"
    # netd replaces the network's rule (another permission): a pass reads the list in between
    cr_goes 0x10065; cr_begin status; "$CR/comes" 0x50065; cr_end
    check "a known network whose rule netd replaces while a pass waits: still in the tunnel after the pass" safe "$(cr_safe 0x50065)"
    cr_goes 0x50065; ctl status >/dev/null
    check "it goes: no rule of it left after the next pass" 0 "$(cr_rules 0x65)"
    # the network comes up just after the pass read the list: what was noted when the pass began counts
    : > "$CR/now"; WGS_IP="$CR/ip" ctl status >/dev/null
    check "a network comes up in the moment after the list was read: in the tunnel after the pass" "safe read" "$(cr_safe 0x10065) $([ -e "$CR/now" ] && echo "not read" || echo read)"
    cr_goes 0x10065; ctl status >/dev/null

    # nothing stays for good
    "$CR/comes" 0x10067; b=$(cr_rules 0x67); cr_goes 0x10067; ctl status >/dev/null
    check "captured, gone before any pass: its rules go at the next one" "yes 0" "$([ "$b" -gt 0 ] && echo yes || echo no) $(cr_rules 0x67)"
    cr_begin status; "$CR/comes" 0x10067; b=$(cr_rules 0x67); cr_goes 0x10067; cr_end; ctl status >/dev/null
    check "came and went while one pass waited: its rules go at the next one" "yes 0" "$([ "$b" -gt 0 ] && echo yes || echo no) $(cr_rules 0x67)"
    "$CR/comes" 0x10067; cr_begin status; kill -9 "$(cat "$STATE/lock/pid")"; cr_end; b=$(cr_rules 0x67); cr_goes 0x10067; ctl status >/dev/null
    check "captured, the pass after it is killed in its lookup, the network goes: its rules go at the next one" "yes 0" "$([ "$b" -gt 0 ] && echo yes || echo no) $(cr_rules 0x67)"
    check "no rules check warning by all this" 0 "$(cr_warns)"
    # a VPN app connects: its network, then netd's rule for the apps in it (13000)
    cr_begin status; "$CR/comes" 0x1006c 1041; ip rule add pref 13000 fwmark 0x0/0x20000 iif lo uidrange 0-0 lookup 1041; b=$(cr_rules 0x6c); cr_end; ctl status >/dev/null
    check "a VPN comes up while a pass waits: paused, nothing of ours left after the next pass" "yes paused android_vpn 0" "$([ "$b" -gt 0 ] && echo yes || echo no) $(st state) $(st reason) $({ ip rule; ip -6 rule; } | grep -c '^50[0-9][0-9]:')"
    ip rule del pref 13000; cr_goes 0x1006c; ctl status >/dev/null

    # off, and a restart of the phone, with something still waiting to be judged
    cr_begin status; "$CR/comes" 0x10067; b=$(cr_rules 0x67); cr_end; ctl down >/dev/null
    check "off after that: no rule of ours left, no list of the new network's rules" "yes off 0 " "$([ "$b" -gt 0 ] && echo yes || echo no) $(st state) $({ ip rule; ip -6 rule; } | grep -c '^50[0-9][0-9]:') $(grep -l -D skip 'fwmark 0x67/' "$STATE"/* 2>/dev/null | head -n 1)"
    ctl up wg-CR-1 >/dev/null; cr_goes 0x10067; "$CR/comes" 0x10067
    cr_begin status; cr_goes 0x10067; "$CR/comes" 0x10067; kill -9 "$(cat "$STATE/lock/pid")"; cr_end; cr_goes 0x10067
    for f in -4 -6; do while p=$(ip $f rule | sed -n 's/^\(50[0-9][0-9]\):.*/\1/p' | head -n 1); [ -n "$p" ]; do ip $f rule del pref "$p"; done; done
    ip route flush table 51820; ip link del wgs0
    $TSH "$MOD/post-fs-data.sh" >/dev/null 2>&1
    check "the phone restarts with such lists there: none of them left at boot" "" "$(grep -l -D skip 'fwmark 0x67/' "$STATE"/* 2>/dev/null; ls "$STATE" | grep -E '^(rules\.|fast)')"
    : > "$STATE/exempt_uids"; ctl status >/dev/null
    check "the first pass after the restart: blocked, no rule of the network of before" "resolving blocked 0" "$(st reason) $(route_of) $(cr_rules 0x67)"

    # ---- the page's poll while the tunnel is up. A process of the watchdog's name and its mark "events work" stand
    # in for the watchdog, so that no pass of its own comes between
    date +%s > "$STATE/fake_hs"; ctl up wg-CR-2 >/dev/null
    printf 'while :; do sleep 0.1; done\n' > "$CR/wg-shield/service.sh"
    $TSH "$CR/wg-shield/service.sh" </dev/null >/dev/null 2>&1 & cr_w=$!
    echo "$cr_w" > "$STATE/watchdog.pid"; : > "$STATE/ev_ok"
    # cr_poll: "short" when the poll left the status file as it was, "pass" when it made one
    cr_poll() { echo cr_mark=1 >> "$STATE/status"; date +%s > "$STATE/fake_hs"; ctl poll >/dev/null; grep -q '^cr_mark=' "$STATE/status" && echo short || echo pass; }
    ctl status >/dev/null
    check "up, nothing happened: a poll takes its short way" "up short short" "$(st state) $(cr_poll) $(cr_poll)"
    "$CR/comes" 0x10067; b=$(cr_poll)
    check "a captured network waits: the poll makes a pass that knows it, the next poll is short again" "pass 1028/default,1029/checking safe short" "$b $(st nets) $(cr_safe 0x10067) $(cr_poll)"
    # the next pass asks dumpsys about 103 again and waits in it; it has read the list already
    export WGS_DUMPSYS="$CR/dumpsys" WGS_NETS_RECHECK=0
    cr_begin status; "$CR/comes" 0x10065; cr_end
    unset WGS_NETS_RECHECK; export WGS_DUMPSYS="$FAKES/dumpsys"
    b="$(cr_safe 0x10065) $(cr_poll)"
    check "up, a network comes up while a pass waits: in the tunnel, and the next poll makes a pass that knows it" "safe pass 1028/default,1029/checking,1029/checking safe" "$b $(st nets) $(cr_safe 0x10065)"
    check "after that: the poll is short again, no rules check warning" "short 0" "$(cr_poll) $(cr_warns)"

    # the fake network as it was
    kill "$cr_w"; wait "$cr_w" 2>/dev/null; rm -f "$STATE/watchdog.pid" "$STATE/ev_ok"
    ctl down >/dev/null; cr_goes 0x10067; cr_goes 0x10065
    ip link del rmnet0; ip link del rmnet2
    cp "$CR/networks" "$RUN/networks"; cp "$CR/rt" "$WGS_RT_TABLES"
    export WGS_BB="${WGS_TEST_BB:-$RUN/no-busybox}"; unset WGS_INOTIFYD
    rm -rf "$CR" "$WGS_DL"/wg-CR-*.conf
fi

echo
echo "passed $PASS, failed $FAILN"
[ "$FAILN" = 0 ]
