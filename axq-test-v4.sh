#!/bin/sh
# AXQ v4, stock AX3000T. Foreground trials only. Rates in kbit/s.
set -eu
export LC_ALL=C
D=/sys/kernel/debug/hnat
T=/sys/kernel/debug/mtketh/axq_trial
fail() { echo "AXQ: $*" >&2; exit 1; }
usage() {
 cat <<'EOF'
axq-test-v4 check
axq-test-v4 both DOWN UP LOW [MID HIGH]
axq-test-v4 down DOWN LOW [MID HIGH]
axq-test-v4 up UP LOW [MID HIGH]
LOW can be auto, base (no RED), or 16..512. Defaults MID=2*LOW HIGH=3*LOW.
Optional env: AXQ_SECONDS=90 (30..180), AXQ_MODE=1 (0 or 1 for manual),
AXQ_RED=both|up|down|off (default follows shaped directions).
AXQ_DOWN_RESV and AXQ_UP_RESV=1..32 (each sets HW and SW reservation,
not a guaranteed depth). AXQ_PORT=0 enables the matched Q30 control;
1..65535 assigns ALL LAN-to-WAN TCP to this destination port to Q30.
Use a dedicated reverse TCP test port. Never use 443 for ACK detection.
Port trials require both directions and both gates. SCH2 caps Q30+31.
Examples:
 AXQ_PORT=0 axq-test-v4 both 820000 52000 32
 AXQ_PORT=5201 axq-test-v4 both 820000 52000 32
 axq-test-v4 both 820000 48000 96
 AXQ_RED=down axq-test-v4 both 820000 48000 96 192 288
 axq-test-v4 down 820000 128
EOF
}
num() {
 case "$1" in ''|*[!0-9]*|0?*|????????*) fail "Invalid decimal: $1";; esac
 [ "$1" -ge "$2" ] && [ "$1" -le "$3" ] || fail "$1 outside $2..$3"
}
ratecheck() {
 num "$1" 10000 1000000
 x=$1
 while [ "$x" -gt 127 ]; do
  [ $((x % 10)) -eq 0 ] || fail "Rate $1 is not exactly representable. Try 820000 or 48000."
  x=$((x / 10))
 done
}
action=${1:-help}
case "$action" in
 help|-h|--help) usage; exit 0 ;;
 check) [ "$#" = 1 ] || fail 'Use check alone'; paths=3; dl=820000; ul=48000; set -- 96 ;;
 both) [ "$#" -ge 4 ] || fail 'Use both DOWN UP LOW'; paths=3; dl=$2; ul=$3; shift 3 ;;
 down) [ "$#" -ge 3 ] || fail 'Use down DOWN LOW'; paths=2; dl=$2; ul=0; shift 2 ;;
 up) [ "$#" -ge 3 ] || fail 'Use up UP LOW'; paths=1; ul=$2; dl=0; shift 2 ;;
 *) usage; exit 1 ;;
esac
[ "$dl" = 0 ] || ratecheck "$dl"
[ "$ul" = 0 ] || ratecheck "$ul"
[ "$paths" = 1 ] || [ "$dl" != 0 ] || fail 'Missing download cap'
[ "$paths" = 2 ] || [ "$ul" != 0 ] || fail 'Missing upload cap'
secs=${AXQ_SECONDS:-90}
mode=${AXQ_MODE:-1}
num "$secs" 30 180
num "$mode" 0 1
case ${AXQ_RED:-selected} in
 selected) gates=$paths ;; both) gates=3 ;; down) gates=2 ;; up) gates=1 ;; off) gates=0 ;;
 *) fail 'Invalid AXQ_RED' ;;
esac
[ $((paths & gates)) = "$gates" ] || fail 'RED requires a shaped direction'
case "$1" in
 auto|base)
  [ "$#" = 1 ] && [ "$mode" = 1 ] || fail 'auto/base take no extra codes and require mode 1'
  if [ "$1" = base ]; then gates=0; fi
  lo=0; mi=0; hi=0 ;;
 *)
  [ "$gates" != 0 ] || fail 'Use base for no RED'
  lo=$1; num "$lo" 16 512
  case $# in
   1) mi=$((lo*2)); hi=$((lo*3)) ;;
   3) mi=$2; hi=$3; num "$mi" 17 1535; num "$hi" 18 1536 ;;
   *) fail 'Specify LOW or LOW MID HIGH' ;;
  esac
  [ "$lo" -lt "$mi" ] && [ "$mi" -lt "$hi" ] || fail 'Require LOW < MID < HIGH' ;;
esac
ur=${AXQ_UP_RESV:-1}
dr=${AXQ_DOWN_RESV:-1}
num "$ur" 1 32
num "$dr" 1 32
port=${AXQ_PORT:-off}
if [ "$port" != off ]; then
 num "$port" 0 65535
 [ "$paths/$gates" = 3/3 ] || fail 'Port trial requires both paths and both gates'
fi
echo "port=$port up_resv=$ur down_resv=$dr"
echo "paths=$paths gates=$gates down=$dl up=$ul HRED=$lo/$mi/$hi mode=$mode duration=$secs"
[ -r "$T" ] || fail 'Missing v4 debugfs interface'
status=$(cat "$T")
echo "$status" | head -n 2
stock() {
 case "$1" in
  "v=4 active=0 "*"red31=0 red62=0 "*"fc=00174444 mode=1 "*"hred1=ffffffff hred2=00000000 "*"red30=0"*) return 0 ;;
  *) return 1 ;;
 esac
}
stock "$status" || fail 'Expected idle v4 with stock register settings'
[ "$(cat "$D/hook_toggle")" = enabled ] || fail 'HNAT hooks disabled'
[ "$(uci -q get eqos.config.enabled)" = 0 ] || fail 'Disable EQoS'
[ "$(uci -q get 'mtkhqos.@global[0].hqos')" = 0 ] || fail 'Disable mtkhqos'
hqoff() {
 cat "$D/qos_toggle" >/dev/null
 dmesg | tail -n 8 | grep -q 'HQoS is disabled now!'
}
hqoff || fail 'Cannot confirm HQoS off'
for dev in br-lan pppoe-wan; do ip link show dev "$dev" >/dev/null; done
case $paths in
 1) queues=31; toggle='1 uplink' ;;
 2) queues=62; toggle='1 downlink' ;;
 3) queues='31 62'; toggle=1 ;;
esac
if [ "$port" != off ]; then queues="31 62 30"; fi
min30= min31= min62= sch2= sch3=
selectq() {
 Q=$D/qdma_txq$1
 if [ "$1" = 31 ]; then s=2; rate=$ul; minimum=$min31; orig=$sch2; res=$ur
 elif [ "$1" = 30 ]; then s=2; rate=$ul; minimum=$min30; orig=$sch2; res=1
 else s=3; rate=$dl; minimum=$min62; orig=$sch3; res=$dr; fi
 S=$D/qdma_sch$s
}
snapshot() {
 awk '/^scheduler:/ {s=$2;a++} /^(hw|sw) resv:/ && $3==4 {b++}
 /^max / && $2==0 && $3==0 && $4==0 {c++}
 /^min / && (($2==1 && $3==10000)||($2==0 && $3==0)) {en=$2;mn=$3;d++}
 END{if(a==1 && s==0 && b==2 && c==1 && d==1) print en,mn; else exit 1}' "$Q"
}
for q in $queues; do
 selectq "$q"
 old=$(cat "$S")
 echo "$old" | awk 'NR==2 && NF==3 && $1==0 && $2=="WRR" {ok=1} END{exit !ok}' || fail "SCH$s must be empty and disabled WRR"
 m=$(snapshot) || fail "Unexpected Q$q defaults"
 if [ "$q" = 31 ]; then min31=$m; sch2=$old; elif [ "$q" = 30 ]; then min30=$m; else min62=$m; sch3=$old; fi
 echo "Q$q original minimum: $m"
done
if [ "$port" != off ]; then
 echo "$sch2" | awk 'NR==2 && $3==0 {ok=1} END{exit !ok}' || fail 'SCH2 must have zero idle rate'
fi
rules() {
 {
  echo 'create table inet axqtest'
  echo 'add chain inet axqtest axq_forward { type filter hook forward priority -149; policy accept; }'
  if [ "$port" != off ] && [ "$port" != 0 ]; then
   echo 'add rule inet axqtest axq_forward iifname "br-lan" oifname "pppoe-wan" tcp dport '"$port"' meta mark & 0x000000bf == 0 counter meta mark set meta mark | 30'
  fi
  if [ "$ul" != 0 ]; then echo 'add rule inet axqtest axq_forward iifname "br-lan" oifname "pppoe-wan" meta mark & 0x000000bf == 0 counter meta mark set meta mark | 31'; fi
  if [ "$dl" != 0 ]; then echo 'add rule inet axqtest axq_forward iifname "pppoe-wan" oifname "br-lan" meta mark & 0x000000bf == 0 counter meta mark set meta mark | 62'; fi
 } | nft "$@" -f -
}
rules -c || fail 'nft preflight failed'
/bin/busybox printf '%s' '' || fail 'BusyBox printf unavailable'
if [ "$action" = check ]; then
 echo 'Preflight OK. No QoS settings or rules changed.'
 exit 0
fi
parent=0
pid= touched= toggled=0
cleanup() {
 trap - EXIT
 trap '' INT HUP TERM
 set +e
 bad=0
 if [ -n "$pid" ]; then
  kill -TERM "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
 fi
 if [ "$toggled" = 1 ]; then echo 0 > "$D/qos_toggle" || bad=1; fi
 nft delete table inet axqtest || bad=1
 for q in $touched; do
  selectq "$q"
  echo "0 $minimum 0 0 0 4" > "$Q" || bad=1
  [ "$(snapshot)" = "$minimum" ] || bad=1
 done
 if [ "$parent" = 1 ]; then echo '0 wrr 0' > "$D/qdma_sch2" || bad=1; fi
 for q in $touched; do
  selectq "$q"
  [ "$(cat "$S")" = "$orig" ] || bad=1
 done
 final=$(cat "$T") || bad=1
 echo "$final"
 stock "$final" || bad=1
 hqoff || bad=1
 if [ "$bad" != 0 ]; then echo 'RESTORE CHECK FAILED. Stop and reboot.' >&2; exit 1; fi
 echo 'Queue, scheduler, HQoS and RED readback restored.'
}
rules || fail 'nft transaction failed'
trap cleanup EXIT
trap 'exit 1' INT HUP TERM
for q in $queues; do
 selectq "$q"
 touched="$q $touched"
 echo "$s $minimum 1 $rate 4 $res" > "$Q"
 cat "$S" "$Q"
 awk -v r="$res" '/^(hw|sw) resv:/ && $3==r {n++} END{exit n!=2}' "$Q" || fail "Q$q reservation mismatch"
 if [ "$q" = 30 ]; then
  parent=1
  echo "1 wrr $ul" > "$S"
  cat "$S"
  awk -v r="$ul" 'NR==2 && NF==5 && $1==1 && $2=="WRR" && $3==r && $4==30 && $5==31 {ok=1} END{exit !ok}' "$S" || fail 'Aggregate cap failed'
 else
 awk -v q="$q" 'NR==2 && NF==4 && $1==0 && $2=="WRR" && $4==q {ok=1} END{exit !ok}' "$S" || fail "SCH$s mapping failed"
 fi
 awk -v r="$rate" -v mn="$minimum" '/^max / && $2==1 && $3==r && $4==4 {ok=1} /^min / && ($2 " " $3)==mn {m=1} END{exit !(ok && m)}' "$Q" || fail "Q$q rate mismatch"
done
toggled=1
echo "$toggle" > "$D/qos_toggle"
cat "$D/qos_toggle" >/dev/null
state=$(dmesg | tail -n 8)
echo "$state"
case "$paths" in 1|3) echo "$state" | grep -q 'HQoS uplink is enabled now!' || fail 'Uplink inactive' ;; esac
case "$paths" in 2|3) echo "$state" | grep -q 'HQoS downlink is enabled now!' || fail 'Downlink inactive' ;; esac
if [ "$port" != off ]; then paths=7; gates=7; fi
/bin/busybox printf '%s\n' "$paths $gates $lo $mi $hi $mode $secs" > "$T" &
pid=$!
sleep 1
i=0
while [ "$i" -lt $((secs - 5)) ]; do
 line=$(cat "$T")
 case "$line" in
  "v=4 active=1 paths=$paths gates=$gates "*"red31=$((gates & 1)) red62=$(((gates >> 1) & 1)) "*"red30=$((gates >> 2))"*) ;;
  *) echo "$line"; fail 'Trial rejected or stopped. Save log and check dmesg.' ;;
 esac
 if [ "$i" = 0 ]; then echo 'Start fresh traffic now. Ctrl+C stops this trial.'; fi
 echo "$i $line"
 for q in $queues; do
  awk -v q="$q" '/^packet count:/ {p=$3} /^bytes count:/ {b=$3} /^packet drop:/ {print "Q"q,"packets="p,"bytes="b,"drops="$3}' "$D/qdma_txq$q"
 done
 sleep 5
 i=$((i+5))
done
rc=0
wait "$pid" || rc=$?
pid=
echo "Writer status=$rc. Five-second bins below (sec = start)."
[ "$rc" = 0 ] || fail 'Trial failed or interrupted'
