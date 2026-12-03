#!/bin/bash
# 물리 NIC 의 IP 를 브리지로 옮긴다. 실패하면 원래 프로필로 되돌린다.
# 사용법: switch-to-bridge.sh <브리지> <물리 NIC> <기존 프로필> <확인할 IP>...
# 순서: 브리지를 먼저 켜서(dummy 포트) 같은 IP 를 미리 올린 뒤 물리 NIC 를 꽂는다.
#       그래서 노드 자신의 IP 가 사라지는 순간이 없고, 노드 안의 iSCSI 세션이 유지된다.

# SSH(Wi-Fi 위의 Tailscale)가 중간에 끊겨도 끝까지 실행한다
trap '' HUP PIPE
export LC_ALL=C

BR=$1 PHYS=$2 OLD=$3
shift 3

reachable() {
  local ip
  for ip in "$@"; do
    ping -n -q -c 1 -W 1 "$ip" >/dev/null 2>&1 && return 0
  done
  return 1
}

rollback() {
  echo "ROLLBACK: $1"
  nmcli -w 20 connection up id "$OLD" ifname "$PHYS"
  nmcli -w 20 connection down id "$BR-keep"
  nmcli -w 20 connection down id "$BR"
  exit 1
}

# 전환 전부터 통신이 안 되면 전환 결과를 판단할 수 없으므로 아무것도 바꾸지 않는다
reachable "$@" || { echo "ABORT: no reply from $* before switching"; exit 2; }

nmcli -w 20 connection up id "$BR-keep" || rollback "cannot activate $BR-keep"

# 물리 NIC 를 떼기 전에 브리지에 IP 가 모두 올라왔는지 확인한다
want=$(ip -4 -o addr show dev "$PHYS" | awk '{print $4}')
[ -n "$want" ] || rollback "$PHYS has no IPv4 address"
for addr in $want; do
  ok=
  for _ in $(seq 10); do
    ip -4 -o addr show dev "$BR" | grep -qwF "$addr" && { ok=1; break; }
    sleep 1
  done
  [ -n "$ok" ] || rollback "$addr is not on $BR"
done

nmcli -w 20 connection up id "$BR-uplink" ifname "$PHYS" || rollback "cannot attach $PHYS to $BR"

for _ in $(seq 10); do
  if reachable "$@"; then
    echo "OK: $PHYS is now a port of $BR"
    exit 0
  fi
  sleep 1
done
rollback "no reply from $* after switching"
