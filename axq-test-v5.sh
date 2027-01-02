#!/bin/sh
# AX3000T download only. Trigger new connections after startup.
set -eu
export LC_ALL=C
D=/sys/kernel/debug/hnat
T=/sys/kernel/debug/mtketh/axq_trial
fail() { echo "AXQ: $*" >&2; exit 1; }
usage() {
 echo 'axq-test-v5 check | down KBIT LOW [queue|token|leaky|fair|fair-token] [2|4|8|16]'
 echo 'KBIT=100000..1000000 in 10000 steps. LOW=16..512 or base (no RED).'
 echo 'Final argument is bucket depth in KB. Defaults queue 16. AXQ_SECONDS=90 (30..180).'
 echo 'fair = 4 physical queues with equal weights and aggregate leaky bucket.'
}
num() {
 case "$1" in ''|*[!0-9]*|0?*|????????*) fail "Invalid decimal $1";; esac
 [ "$1" -ge "$2" ] && [ "$1" -le "$3" ] || fail "Outside $2..$3"
}
action=${1:-help}
case "$action" in
 check) [ "$#" = 1 ] || fail 'Use check alone'; set -- down 820000 32 ;;
 down) [ "$#" -ge 3 ] && [ "$#" -le 5 ] || fail 'See help' ;;
 help|-h|--help) usage; exit 0 ;;
 *) usage; exit 1 ;;
esac
num "$2" 100000 1000000
[ $(($2 % 10000)) = 0 ] || fail 'Use steps of 10000'
rate=$(($2 / 1000))
if [ "$3" = base ]; then low=0; else num "$3" 16 512; low=$3; fi
secs=${AXQ_SECONDS:-90}
num "$secs" 30 180
mode=${4:-queue}
kb=${5:-16}
case "$kb" in 2) dep=0 ;; 4) dep=1 ;; 8) dep=2 ;; 16) dep=3 ;; *) fail 'Bucket KB must be 2,4,8,16' ;; esac
count=1
qs=62
case "$mode" in
 queue) kind=0 ;; token) kind=1 ;; leaky) kind=2 ;;
 fair|fair-token) count=4; qs='62 61 60 59'; kind=2; if [ "$mode" = fair-token ]; then kind=1; fi ;;
 *) fail 'Unknown mode' ;;
esac
echo "Download only rate=$rate Mbps low=$low mode=$mode bucket=$kb KB seconds=$secs"
[ -r "$T" ] || fail 'Missing v5 debugfs'
status=$(cat "$T")
echo "$status" | head -n 7
case "$status" in
 "v=5 active=0 "*"red=0000 "*"h1=ffffffff h2=00000000 fc=00174444"*"vq_num=00000000 "*) ;;
 *) fail 'Requires idle v5, stock RED and inactive virtual queues' ;;
esac
signature() {
 awk 'NR==1 {print $6,$7,$8,$9,$10} NR==2 {print} NR>=3 && NR<=6 {print $1,$2,$3}'
}
before=$(echo "$status" | signature)
[ "$(cat "$D/hook_toggle")" = enabled ] || fail 'HNAT hooks disabled'
[ "$(uci -q get eqos.config.enabled)" = 0 ] || fail 'Disable EQoS'
[ "$(uci -q get 'mtkhqos.@global[0].hqos')" = 0 ] || fail 'Disable mtkhqos'
hqoff() {
 cat "$D/qos_toggle" >/dev/null
 dmesg | tail -n 8 | grep -q 'HQoS is disabled now!'
}
hqoff || fail 'Cannot confirm HQoS off'
for dev in br-lan pppoe-wan; do ip link show dev "$dev" >/dev/null; done
S=$D/qdma_sch3
orig=$(cat "$S")
echo "$orig" | awk 'NR==2 && $1==0 && NF==3 {ok=1} END{exit !ok}' || fail 'SCH3 occupied'
for q in $qs; do
 echo "$status" | grep -Eq "^q$q tx=[0-3][0-9a-f]{7} resv=0404 depth=0$" || fail "Q$q busy or nonstock"
done
rules() {
 {
  echo 'create table inet axqtest'
  echo 'add chain inet axqtest axq_forward { type filter hook forward priority -149; policy accept; }'
  echo 'add chain inet axqtest axq_class'
  echo 'add rule inet axqtest axq_forward iifname "pppoe-wan" oifname "br-lan" meta mark & 0x000000bf == 0 jump axq_class'
  if [ "$count" = 4 ]; then
   for proto in tcp udp; do
    for k in 0 1 2; do
     echo "add rule inet axqtest axq_class $proto dport & 0x0003 == $k counter meta mark set meta mark | $((59+k)) return"
    done
   done
  fi
  echo 'add rule inet axqtest axq_class counter meta mark set meta mark | 62'
 } | nft "$@" -f -
}
rules -c || fail 'nft preflight failed'
/bin/busybox printf '%s' '' || fail 'BusyBox printf unavailable'
if [ "$action" = check ]; then
 count=4
 rules -c || fail 'Four-queue nft check failed'
 echo 'Preflight OK. No settings changed.'
 exit 0
fi
pid= toggled=0 own=0
cleanup() {
 trap - EXIT
 trap '' INT HUP TERM
 set +e
 bad=0
 if [ "$toggled" = 1 ]; then echo 0 > "$D/qos_toggle" || bad=1; fi
 if [ "$own" = 1 ]; then nft delete table inet axqtest || bad=1; fi
 if [ -n "$pid" ]; then kill -TERM "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fi
 final=$(cat "$T") || bad=1
 echo "$final"
 case "$final" in "v=5 active=0 "*"red=0000 "*) ;; *) bad=1 ;; esac
 [ "$(echo "$final" | signature)" = "$before" ] || bad=1
 [ "$(cat "$S")" = "$orig" ] || bad=1
 hqoff || bad=1
 if [ "$bad" != 0 ]; then echo 'RESTORE CHECK FAILED. Stop and reboot.' >&2; exit 1; fi
 echo 'Queue, scheduler, HQoS and RED readback restored.'
}
trap cleanup EXIT
trap 'exit 1' INT HUP TERM
rules || fail 'nft transaction failed'
own=1
/bin/busybox printf '%s\n' "$rate $dep $kind $count $low $secs" > "$T" &
pid=$!
sleep 1
verify() {
 line=$(cat "$T")
 case "$line" in "v=5 active=1 queues=$count "*"low=$low "*) ;; *) echo "$line"; fail 'Trial rejected or ended early' ;; esac
}
verify
cat "$S"
for q in $qs; do cat "$D/qdma_txq$q"; done
toggled=1
echo '1 downlink' > "$D/qos_toggle"
cat "$D/qos_toggle" >/dev/null
state=$(dmesg | tail -n 8)
echo "$state"
echo "$state" | grep -q 'HQoS downlink is enabled now!' || fail 'Downlink inactive'
echo "$state" | grep -q 'HQoS uplink is disabled now!' || fail 'Uplink unexpectedly active'
echo 'Start fresh download now. Ctrl+C to stop.'
i=0
while [ "$i" -lt $((secs-6)) ]; do
 verify
 echo "$i $line"
 for q in $qs; do
  awk -v q="$q" '/^packet count:/ {p=$3} /^bytes count:/ {b=$3} /^packet drop:/ {print "Q"q,"packets="p,"bytes="b,"drops="$3}' "$D/qdma_txq$q"
 done
 sleep 5
 i=$((i+5))
done
rc=0
wait "$pid" || rc=$?
pid=
[ "$rc" = 0 ] || fail "Kernel writer failed ($rc)"

