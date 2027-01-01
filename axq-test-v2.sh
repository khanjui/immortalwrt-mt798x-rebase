#!/bin/sh
# AX3000T experimental v2. Keep this foreground session open.
set -eu
export LC_ALL=C
D=/sys/kernel/debug/hnat
T=/sys/kernel/debug/mtketh/axq_trial
fail() { echo "AXQ: $*" >&2; exit 1; }
usage() { fail "Usage: axq-test-v2 check [up] | down|up base|auto|ref|mid|low|small|tiny|gentle [kbit/s]"; }
check=0
case ${1:-} in
 check) check=1; dir=${2:-down}; profile=base ;;
 up|down) dir=$1; profile=${2:-} ;;
 *) usage ;;
esac
case "$dir" in
 down) q=62; s=3; direction=downlink; src=pppoe-wan; dst=br-lan; rate=${3:-820000}
       case $rate in 800000|820000|850000|900000) ;; *) fail 'Use 800000, 820000, 850000 or 900000';; esac ;;
 up) q=31; s=2; direction=uplink; src=br-lan; dst=pppoe-wan; rate=${3:-48000}
     case $rate in 40000|45000|48000|50000) ;; *) fail 'Use 40000, 45000, 48000 or 50000';; esac ;;
 *) usage ;;
esac
case "$profile" in
 base) red=0 ;;
 auto|ref|mid|low|small|tiny|gentle) red=1 ;;
 *) usage ;;
esac
Q=$D/qdma_txq$q
S=$D/qdma_sch$s
[ -r "$T" ] || fail 'Missing patched driver'
status=$(cat "$T")
echo "$status"
stock() {
 case "$1" in
  "v=2 active=0 "*"red31=0 red62=0 "*"fc=00174444 mode=1 "*"hred1=ffffffff hred2=00000000 "*) return 0 ;;
  *) return 1 ;;
 esac
}
stock "$status" || fail 'Requires idle AXQ v2 and stock FC/HRED. Do not force.'
[ "$(cat "$D/hook_toggle")" = enabled ] || fail 'HNAT hooks disabled'
[ "$(uci -q get eqos.config.enabled)" = 0 ] || fail 'Disable EQoS'
[ "$(uci -q get 'mtkhqos.@global[0].hqos')" = 0 ] || fail 'Disable mtkhqos'
cat "$D/qos_toggle" >/dev/null
dmesg | tail -n 8 | grep -q 'HQoS is disabled now!' || fail 'Cannot confirm HQoS is off'
for dev in "$src" "$dst"; do ip link show dev "$dev" >/dev/null; done
sch=$(cat "$S")
echo "$sch"
echo "$sch" | awk 'NR==2 && NF==3 && $1==0 && $2=="WRR" {ok=1} END{exit !ok}' || fail "SCH$s must be empty, WRR, disabled"
snapshot() {
 awk '/^scheduler:/ {s=$2;a++} /^(hw|sw) resv:/ && $3==4 {b++}
 /^max / && $2==0 && $3==0 && $4==0 {c++}
 /^min / && (($2==1 && $3==10000)||($2==0 && $3==0)) {en=$2;mn=$3;d++}
 END{if(a==1 && s==0 && b==2 && c==1 && d==1) print en,mn; else exit 1}' "$Q"
}
minimum=$(snapshot) || fail "Unexpected idle Q$q. Save its readback."
echo "Q$q original minimum: $minimum"
rules() {
 nft "$@" -f - <<EOF
create table inet axqtest
add chain inet axqtest axq_forward { type filter hook forward priority -149; policy accept; }
add rule inet axqtest axq_forward iifname "$src" oifname "$dst" meta mark & 0x000000bf == 0 counter meta mark set meta mark | $q
EOF
}
rules -c || fail 'nft preflight failed'
/bin/busybox printf '%s' '' || fail 'BusyBox printf unavailable'
if [ "$check" = 1 ]; then
 echo "Preflight OK for $dir. No rules or QoS settings changed."
 exit 0
fi
pid=
cleanup() {
 trap - EXIT
 trap '' INT HUP TERM
 set +e
 bad=0
 if [ -n "$pid" ]; then
  kill -TERM "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
 fi
 echo 0 > "$D/qos_toggle" || bad=1
 nft delete table inet axqtest || bad=1
 echo "0 $minimum 0 0 0 4" > "$Q" || bad=1
 final=$(cat "$T") || bad=1
 echo "$final"
 stock "$final" || bad=1
 [ "$(snapshot)" = "$minimum" ] || bad=1
 [ "$(cat "$S")" = "$sch" ] || bad=1
 if [ "$bad" != 0 ]; then
  echo 'RESTORE CHECK FAILED. Stop testing and reboot.' >&2
  exit 1
 fi
 echo "Q$q, SCH$s and RED readback restored."
}
rules || fail 'nft transaction failed'
trap cleanup EXIT
trap 'exit 1' INT HUP TERM
echo "$s $minimum 1 $rate 4 1" > "$Q"
cat "$S" "$Q"
awk -v q="$q" 'NR==2 && NF==4 && $1==0 && $2=="WRR" && $4==q {ok=1} END{exit !ok}' "$S" || fail 'Mapping failed'
awk -v r="$rate" -v mn="$minimum" '/^max / && $2==1 && $3==r && $4==4 {ok=1} /^min / && ($2 " " $3)==mn {m=1} END{exit !(ok && m)}' "$Q" || fail 'Rate mismatch'
echo "1 $direction" > "$D/qos_toggle"
cat "$D/qos_toggle" >/dev/null
dmesg | tail -n 5
/bin/busybox printf '%s %s\n' "$q" "$profile" > "$T" &
pid=$!
sleep 1
i=0
while [ "$i" -lt 53 ]; do
 line=$(cat "$T")
 case "$line" in
  "v=2 active=1 qid=$q "*"red$q=$red "*) ;;
  *) echo "$line"; fail 'Trial rejected or stopped. Save output and check dmesg.' ;;
 esac
 if [ "$i" = 0 ]; then echo "Start a fresh $dir load now. $profile Q$q $rate kbit/s. Ctrl+C to stop."; fi
 if [ $((i % 5)) = 0 ]; then
  echo "$i $line"
  awk '/^(packet|bytes) / {print}' "$Q"
 fi
 sleep 1
 i=$((i+1))
done
rc=0
wait "$pid" || rc=$?
pid=
echo "Writer status=$rc. Final 60-second stats follow."
[ "$rc" = 0 ] || fail 'Kernel trial failed or interrupted'
