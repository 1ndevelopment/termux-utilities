#!/system/bin/sh
# docker-net.sh - Android policy routing and NAT for Docker bridges.
#
# Android's rule list ends in "unreachable" and has no "lookup main", so the
# bridge routes dockerd writes to the main table are never consulted: packets
# from containers never reach FORWARD, and replies to containers are routed
# out the default interface instead of the bridge. Containers then cannot
# even ping their own gateway.
#
# This puts Docker's subnets in table 100, with rules at preference 90 (ahead
# of Android's "iif lo" rules at 25000+), and does NAT with Android's own
# iptables.
#
# Usage: docker-net.sh up|down
# Docker's default address pools live in 172.16.0.0/12. If your LAN uses that
# range, change NETS to the actual subnet of your docker networks.
#
# shortcut: only docker0/br-* bridges present at run time get FORWARD rules;
# re-run "up" after creating a user-defined network.

NETS=172.16.0.0/12
TID=100

DEV=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
GW=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* via \([0-9.]*\).*/\1/p' | head -1)

if [ "${1:-up}" = "down" ]; then
    ip rule del from $NETS lookup $TID pref 90 2>/dev/null
    ip rule del to $NETS lookup $TID pref 90 2>/dev/null
    ip route flush table $TID 2>/dev/null
    for b in docker0 $(ip -o link 2>/dev/null | grep -oE 'br-[0-9a-f]+'); do
        iptables -D FORWARD -i "$b" -o "$DEV" -j ACCEPT 2>/dev/null
        iptables -D FORWARD -i "$DEV" -o "$b" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null
    done
    iptables -t nat -D POSTROUTING -s $NETS -o "$DEV" -j MASQUERADE 2>/dev/null
    exit 0
fi

[ -n "$DEV" ] || { echo "docker-net: no default interface" >&2; exit 1; }

echo 1 > /proc/sys/net/ipv4/ip_forward

# dockerd runs with --iptables=false, so nothing maintains bridge filtering.
# With bridge-nf-call-* on, netd's FORWARD chain sees bridged container
# traffic and drops what it does not know: container-to-container TCP (for
# example forgejo -> db:5432) then times out even though ping and DNS work.
# Stock Android has no BRIDGE_NETFILTER at all, so 0 is the normal state.
for f in iptables ip6tables arptables; do
    echo 0 > /proc/sys/net/bridge/bridge-nf-call-$f 2>/dev/null
done

ip rule del from $NETS lookup $TID pref 90 2>/dev/null
ip rule del to $NETS lookup $TID pref 90 2>/dev/null
ip route flush table $TID 2>/dev/null
[ -n "$GW" ] && ip route add default via "$GW" dev "$DEV" table $TID
ip route show | awk '$2 == "dev" && ($3 == "docker0" || $3 ~ /^br-/) {print $1, $3}' |
    while read -r p i; do
        ip route add "$p" dev "$i" table $TID 2>/dev/null
    done
ip rule add from $NETS lookup $TID pref 90
ip rule add to $NETS lookup $TID pref 90
ip route flush cache

iptables -t nat -C POSTROUTING -s $NETS -o "$DEV" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s $NETS -o "$DEV" -j MASQUERADE
for b in docker0 $(ip -o link 2>/dev/null | grep -oE 'br-[0-9a-f]+'); do
    iptables -C FORWARD -i "$b" -o "$DEV" -j ACCEPT 2>/dev/null \
        || iptables -I FORWARD -i "$b" -o "$DEV" -j ACCEPT
    iptables -C FORWARD -i "$DEV" -o "$b" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
        || iptables -I FORWARD -i "$DEV" -o "$b" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
done
