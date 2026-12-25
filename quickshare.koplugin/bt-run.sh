#!/bin/sh
# Receives Quick Share transfers over Bluetooth for a while. Starts Broadcom's
# bsa_server the way Amazon's btd does, runs kindle-quickshare, then undoes it all.
# Usage: bt-run.sh [SECS] [NAME] [INBOX] [OWNER_PID] [ask]
#        bt-run.sh recover     only cleans up after a run that was killed
# SECS 0: until stopped. Stops when OWNER_PID is gone or when the pid in $OUT/pid
# gets TERM. With "ask", files need an answer in $OUT (see session.rs).
# While it runs, $OUT/restore holds the normal CPU and Wi-Fi settings.
SECS=${1:-60}; NAME=${2:-Kindle}; INBOX=${3:-/mnt/us/received}; OWNER=${4:-$PPID}; ASK=$5; HERE=$(cd "$(dirname "$0")" && pwd)
OUT=/var/tmp/quickshare; RUN=/var/tmp/zbt; DRV=/sys/bus/platform/drivers/imx-uart; DEV=2034000.serial
FW=/opt/brcm_4343w/bluetooth/firmware/BCM4343A1_001.002.009.0152.0515.hcd
GOV=/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor; SPEED=; PM=; BSA=; CLI=; QUIT=; LOG=$OUT/start.log
mkdir -p $OUT $RUN

# The lock goes away even on SIGKILL. Neither child may inherit it.
exec 9>"$OUT/lock"
flock -n 9 || { usleep 200000; flock -n 9 || { echo "already running"; exit 1; }; }
# An older copy may still be running without the lock.
if [ -s $OUT/pid ]; then
    read -r OLD < $OUT/pid
    case "$OLD" in
        ""|*[!0-9]*) ;;
        *) if [ "$OLD" != $$ ] && [ -r /proc/$OLD/cmdline ]; then
               case "$(tr '\0' '\n' < /proc/$OLD/cmdline | sed -n '2p')" in
                   bt-run.sh|*/bt-run.sh) echo "already running"; exit 1 ;;
               esac
           fi ;;
    esac
fi
trap 'QUIT=1; [ -n "$CLI" ] && kill $CLI 2>/dev/null' INT TERM HUP
echo $$ > $OUT/pid || exit 1
: > $LOG
say() { read -r UP _ < /proc/uptime; echo "$(date +%T) [$UP] $*" >> $LOG; }
# Waits up to $1 tenths of a second for the test in $2. Gives up when told to stop.
until_true() { N=$1; while ! eval "$2"; do N=$((N - 1)); [ $N -le 0 ] || [ -n "$QUIT" ] && return 1; usleep 100000; done; }
# Our processes, also those of a killed run: only we give bsa_server this folder.
ours() { for P in $(pidof bsa_server kindle-quickshare); do tr '\0' '\n' < /proc/$P/cmdline 2>/dev/null | grep -Fxq "$RUN/" && echo $P; done; }
cleanup() {
    trap 'QUIT=1' INT TERM HUP
    SAVED=$QUIT; QUIT=
    P=$(ours); [ -n "$P" ] && kill $P 2>/dev/null && ! until_true 15 '[ -z "$(ours)" ]' && kill -9 $(ours) 2>/dev/null
    if [ -z "$(pidof btd bsa_server)" ]; then
        [ -e $DRV/$DEV ] || echo $DEV > $DRV/bind
        echo 0 > /proc/bluetooth/btenable
        echo 0 > /proc/bluetooth/sleep/uart_clk
    fi
    [ -n "$PM" ] && wl PM "$PM" >> $LOG 2>&1
    # This kernel counts requests for full speed, so ask until it really ends.
    N=5; while [ -n "$SPEED" ] && [ "$SPEED" != performance ] && [ $N -gt 0 ] && [ "$(cat $GOV)" != "$SPEED" ]; do
        echo "$SPEED" > $GOV; N=$((N - 1))
    done
    say "DONE power=$(cat /proc/bluetooth/btenable) port=$([ -e $DRV/$DEV ] && echo bound || echo MISSING)"
    rm -f $OUT/restore $OUT/ask-* $OUT/answer-* $OUT/draft-* $OUT/receiving-* $OUT/phone
    [ -n "$SAVED" ] && QUIT=1
}
finish() { rm -f $OUT/pid; exit $1; }
refuse() { say "STOP: $*"; finish 1; }
fail() { say "STOP: $*"; cleanup; finish 1; }

if [ -e $OUT/restore ]; then
    say "cleaning up after a killed run"
    read -r SPEED PM < $OUT/restore
    cleanup
    trap 'QUIT=1; [ -n "$CLI" ] && kill $CLI 2>/dev/null' INT TERM HUP
fi
[ "$SECS" = recover ] && finish 0
[ -z "$QUIT" ] || finish 0
: > $OUT/client.log; rm -f $OUT/ask-* $OUT/answer-* $OUT/draft-* $OUT/receiving-* $OUT/phone
[ -z "$(pidof btd bsa_server)" ] || refuse "Bluetooth is already in use"
[ -e $DRV/$DEV ] || refuse "Bluetooth port not found"
PM=$(wl PM 2>/dev/null | grep -oE '[0-9]+' | head -1); SPEED=$(cat $GOV)
[ -n "$SPEED" ] || refuse "cannot read CPU governor"
echo "$SPEED $PM" > $OUT/restore || refuse "cannot save power settings"
# Boosted until the receiver is announcing; from then on it decides (see Boost in bsa.rs).
say "boost (was $SPEED, wifi power saving ${PM:-unknown})"
# Do not add a counted performance request if another program already has one.
[ "$SPEED" = performance ] && SPEED=
[ -z "$SPEED" ] || echo performance > $GOV
chrt -r -p 30 $$ >/dev/null 2>&1
[ -n "$PM" ] && wl PM 0 >> $LOG 2>&1
[ -z "$QUIT" ] || { cleanup; finish 0; }
say "clock"; echo 1 > /proc/bluetooth/sleep/uart_clk || fail "clock"
say "port"; echo $DEV > $DRV/unbind || fail "unbind"
until_true 20 '[ ! -e /dev/ttymxc2 ]' || fail "port did not detach or stopped"
echo $DEV > $DRV/bind || fail "bind"
until_true 30 '[ -e /dev/ttymxc2 ]' || fail "port did not come back"
# No -lpm: with chip sleep on, incoming data stalls a second after a phone connects.
say "bsa_server"; cd $RUN || fail "cannot enter server directory"
rm -f bt-daemon-socket ble_local_keys server.txt  # left by the last run
bsa_server -d /dev/ttymxc2 -u $RUN/ -p $FW 9>&- >> $RUN/server.txt 2>&1 &
BSA=$!
until_true 150 '[ -S $RUN/bt-daemon-socket ] || ! kill -0 $BSA 2>/dev/null' || fail "no server socket"
kill -0 $BSA 2>/dev/null || fail "bsa_server exited"
[ -z "$QUIT" ] || { cleanup; finish 0; }
say "receiver"
QS_GOVERNOR=$SPEED QS_WIFI_PM=$PM QS_SERVER=$BSA "$HERE/kindle-quickshare" bt $RUN/ "$INBOX" "$SECS" "$NAME" ${ASK:+$OUT} 9>&- > $OUT/client.log 2>&1 &
CLI=$!; chrt -o -p 0 $$ >/dev/null 2>&1
[ -n "$QUIT" ] && kill $CLI 2>/dev/null
LEFT=$((SECS + 30)); GRACE=10; ROUND=0
while kill -0 $CLI 2>/dev/null; do
    sleep 1 9>&-
    kill -0 $OWNER 2>/dev/null || QUIT=1
    kill -0 $BSA 2>/dev/null || { [ -n "$QUIT" ] || say "bsa_server is gone"; QUIT=1; }
    [ "$SECS" -gt 0 ] && LEFT=$((LEFT - 1)) && [ $LEFT -le 0 ] && QUIT=1
    if [ -n "$QUIT" ]; then
        # It gets ten seconds to detach from the library.
        [ $GRACE -eq 10 ] && kill $CLI 2>/dev/null
        [ $GRACE -le 0 ] && kill -9 $CLI 2>/dev/null
        GRACE=$((GRACE - 1))
    fi
    ROUND=$((ROUND + 1))
    [ $((ROUND % 300)) -eq 0 ] && [ "$(wc -c < $RUN/server.txt)" -gt 500000 ] && : > $RUN/server.txt
done
wait $CLI; say "receiver finished: $?"
cleanup
finish 0
