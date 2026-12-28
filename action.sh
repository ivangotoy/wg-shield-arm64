#!/system/bin/sh
# WG Shield Arm64 - Action button in the manager: tunnel on/off
MODDIR=${0%/*}
. "$MODDIR/sh/common.sh"
settings_load
if [ -n "$S_ACTIVE" ]; then
    echo "Turning the tunnel off (direct connection)..."
    out=$(sh "$MODDIR/ctl.sh" down)
else
    echo "Turning the tunnel on..."
    out=$(sh "$MODDIR/ctl.sh" up)
fi
# printf, not echo: an error or reason can quote a tunnel file's text, and
# mksh's echo (/system/bin/sh) reads its backslashes
val() { printf '%s\n' "$out" | sed -n "s/^$1=//p"; }
st=$(val state); tn=$(val tunnel); er=$(val error); hs=$(val handshake_age)
[ -n "$er" ] && { printf '%s\n' "Error: $er"; exit 0; }
case "$st" in
    up) printf '%s\n' "Protected: $tn (handshake ${hs}s ago)" ;;
    handshaking)
        case "$(val reason)" in
            no_network) printf '%s\n' "Connecting: no network yet - $tn starts when one is up" ;;
            resolving) h=$(val endpoint_host); printf '%s\n' "Connecting: looking up ${h%:*} for $tn - check again in a few seconds" ;;
            *) printf '%s\n' "Connecting: $tn - check again in a few seconds" ;;
        esac ;;
    off) echo "Off - direct connection" ;;
    error) printf '%s\n' "Error: $(reason_words "$(val reason)")" ;;
    down)
        if [ "$(val reason)" = suspended ]; then printf '%s\n' "Waiting: mobile data paused by the phone (a call?) - $tn goes on by itself after it"
        else printf '%s\n' "Tunnel down: $(reason_words "$(val reason)")"; fi ;;
    paused)
        if [ "$(val reason)" = trusted_wifi ]; then
            printf '%s\n' "Off on trusted Wi-Fi $(val trusted_wifi) - direct connection; the tunnel starts on other networks"
        else
            printf '%s\n' "Paused: $(reason_words "$(val reason)")"
        fi ;;
    *) printf '%s\n' "State: $st $(val reason)" ;;
esac
