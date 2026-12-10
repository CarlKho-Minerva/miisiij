#!/bin/bash
# Shapes one person's link in the lab. Only the `lab` network is touched.
#   link.sh <alice|bob> up   <netem args...>   what the person SENDS (their uplink)
#   link.sh <alice|bob> down <netem args...>   what the person RECEIVES (their downlink)
#   link.sh <alice|bob> clear                  remove all shaping and blocks for that person
#   link.sh <alice|bob> cut | uncut            drop everything both ways (an outage)
#   link.sh <alice|bob> block-udp | unblock-udp
#   link.sh <alice|bob> move                   give the person a new address mid-call,
#                                              as when a phone goes from Wi-Fi to mobile data
# netem args go straight to `tc qdisc ... netem`, for example:
#   delay 70ms 10ms distribution normal loss 0.3% rate 2mbit
set -euo pipefail
export DOCKER_HOST="${DOCKER_HOST:-unix://$HOME/.colima/miisiij/docker.sock}"
WHO="${1:?alice or bob}"; ACT="${2:?action}"; shift 2
case "$WHO" in alice) BAND=4; HANDLE=40; HOME_IP=172.31.77.21; AWAY_IP=172.31.77.31 ;; bob) BAND=5; HANDLE=50; HOME_IP=172.31.77.22; AWAY_IP=172.31.77.32 ;; *) echo "alice or bob" >&2; exit 64 ;; esac
C="miisiij-netem-$WHO-1"; S="miisiij-netem-server-1"; NET="miisiij-netem_lab"; SERVER_IP=172.31.77.10
cex() { docker exec "$1" sh -c "$2"; }
# The interface and address this person currently has on the lab network.
lab_if() { cex "$C" "ip -o -4 addr show | awk '/172\\.31\\.77\\./ {print \$2; exit}'"; }
lab_ip() { cex "$C" "ip -o -4 addr show | awk '/172\\.31\\.77\\./ {split(\$4,a,\"/\"); print a[1]; exit}'"; }
server_if() { cex "$S" "ip -o -4 addr show | awk '/172\\.31\\.77\\./ {print \$2; exit}'"; }
server_root() {
  local i; i="$(server_if)"
  # One prio qdisc on the server with a private band per person, so each
  # person's downlink is shaped on its own. Unmatched traffic uses band 1.
  cex "$S" "tc qdisc show dev $i | grep -q 'prio 1:' || tc qdisc replace dev $i root handle 1: prio bands 6 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0"
}
case "$ACT" in
  up)    cex "$C" "tc qdisc replace dev $(lab_if) root netem $*" ;;
  down)  server_root; i="$(server_if)"
         cex "$S" "tc qdisc replace dev $i parent 1:$BAND handle $HANDLE: netem $*"
         cex "$S" "tc filter del dev $i parent 1:0 prio $BAND 2>/dev/null || true; tc filter add dev $i protocol ip parent 1:0 prio $BAND u32 match ip dst $(lab_ip)/32 flowid 1:$BAND" ;;
  clear) cex "$C" "tc qdisc del dev $(lab_if) root 2>/dev/null || true; iptables -F OUTPUT; iptables -F INPUT"
         i="$(server_if)"
         cex "$S" "tc filter del dev $i parent 1:0 prio $BAND 2>/dev/null || true; tc qdisc del dev $i parent 1:$BAND 2>/dev/null || true" ;;
  cut)   cex "$C" "iptables -A OUTPUT -d $SERVER_IP -j DROP; iptables -A INPUT -s $SERVER_IP -j DROP" ;;
  uncut) cex "$C" "iptables -F OUTPUT; iptables -F INPUT" ;;
  block-udp)   cex "$C" "iptables -A OUTPUT -p udp -d $SERVER_IP -j DROP; iptables -A INPUT -p udp -s $SERVER_IP -j DROP" ;;
  unblock-udp) cex "$C" "iptables -F OUTPUT; iptables -F INPUT" ;;
  move)  NOW="$(lab_ip)"; if [ "$NOW" = "$HOME_IP" ]; then NEW="$AWAY_IP"; else NEW="$HOME_IP"; fi
         docker network disconnect "$NET" "$C"
         docker network connect --ip "$NEW" "$NET" "$C"
         echo "$WHO moved from $NOW to $NEW" ;;
  *) echo "unknown action $ACT" >&2; exit 64 ;;
esac
