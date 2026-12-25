#!/bin/sh
# Opens the two ports only while the receiver runs, then closes them again.
PORT=47800; SECS=${1:-600}; DIR=$(dirname "$0")
rule() { iptables "$1" INPUT -i wlan0 -p "$2" --dport "$3" -j ACCEPT; }
# A separate shell owns the rules, so it can undo them even on kill -9 of this script.
OWNER=$$
(
    UDP= TCP= STOP=
    trap 'STOP=1' TERM INT HUP
    trap '[ -z "$TCP" ] || rule -D tcp $PORT; [ -z "$UDP" ] || rule -D udp 5353' EXIT
    rule -I udp 5353 || exit 1
    UDP=1
    rule -I tcp $PORT || exit 1
    TCP=1
    "$DIR/kindle-quickshare" wifi /mnt/us/received $PORT "$SECS" Kindle &
    PID=$!
    while kill -0 $PID 2>/dev/null; do
        if [ -n "$STOP" ] || ! kill -0 $OWNER 2>/dev/null; then
            kill $PID 2>/dev/null
            break
        fi
        sleep 1
    done
    wait $PID
) &
GUARD=$!
trap 'kill $GUARD 2>/dev/null; wait $GUARD; exit' TERM INT HUP
wait $GUARD
