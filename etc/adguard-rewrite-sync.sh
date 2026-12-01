#!/bin/sh
# Sync OpenWrt hostnames (static DHCP hosts + the router) to AdGuard Home DNS
# rewrites: IPv4 from the static lease, IPv6 from DHCPv6 leases, the static
# `hostid`, and the neighbour table (matched by MAC).
# IPv4 rewrites go under the DHCP domain (name.lan); IPv6 rewrites go under
# $V6_DOMAIN (name.web by default; set V6_DOMAIN in /etc/adguard-rewrite.conf).
# Usage: adguard-rewrite-sync.sh [--dry-run]
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:$PATH

CONF="/etc/adguard-rewrite.conf"
[ -f "$CONF" ] || { echo "Missing $CONF" >&2; exit 1; }
. "$CONF"

if [ -z "$ADGH_USER" ] || [ -z "$ADGH_PASS" ]; then
    echo "Set ADGH_USER and ADGH_PASS in $CONF first." >&2
    exit 1
fi

. /lib/functions.sh
. /lib/functions/network.sh

LAN_IP=$(uci -q get network.lan.ipaddr | cut -d/ -f1)
[ -z "$LAN_IP" ] && LAN_IP="192.168.0.1"
ROUTER_HOST=$(uci -q get system.@system[0].hostname)
[ -z "$ROUTER_HOST" ] && ROUTER_HOST="OpenWrt"
DOMAIN=$(uci -q get dhcp.@dnsmasq[0].domain)
[ -z "$DOMAIN" ] && DOMAIN="lan"
V6_DOMAIN="${V6_DOMAIN:-web}"
network_get_device LAN_DEV lan || LAN_DEV="br-lan"

AUTH_B64=$(ucode -e "print(b64enc('${ADGH_USER}:${ADGH_PASS}'));")
TMP_LIST="/tmp/adgh-rewrites.$$"
TMP_DESIRED="/tmp/adgh-desired.$$"
TMP_NEIGH="/tmp/adgh-neigh.$$"
TMP_UC="/tmp/adgh-plan.$$.uc"
TMP_ACTIONS="/tmp/adgh-actions.$$"
trap 'rm -f "$TMP_LIST" "$TMP_DESIRED" "$TMP_NEIGH" "$TMP_UC" "$TMP_ACTIONS"' EXIT

# POST a JSON payload to /control/rewrite/<endpoint>
api_post() {
    uclient-fetch -q -O /dev/null \
        --header="Authorization: Basic ${AUTH_B64}" \
        --header="Content-Type: application/json" \
        --post-data="$2" \
        "${ADGH_URL}/control/rewrite/$1"
}

# ---------------------------------------------------------------------------
# Desired state: one "name.<domain>|address" line per IPv4/IPv6 address
# ---------------------------------------------------------------------------

# Router: IPv4 + its global IPv6 addresses on the LAN device
ROUTER_V6=$(ip -6 addr show dev "$LAN_DEV" scope global 2>/dev/null \
    | awk '/inet6/ && !/tentative|deprecated/ {split($2, a, "/"); print a[1]}')
# First 4 groups of the LAN prefix (used to build static hostid addresses)
LAN_PFX=$(printf '%s\n' "$ROUTER_V6" | head -n 1 \
    | sed -n 's/^\(\([0-9a-f]*:\)\{3\}[0-9a-f]*\)::.*$/\1/p')

printf '%s.%s|%s\n' "$ROUTER_HOST" "$DOMAIN" "$LAN_IP" > "$TMP_DESIRED"
for a in $ROUTER_V6; do
    printf '%s.%s|%s\n' "$ROUTER_HOST" "$V6_DOMAIN" "$a" >> "$TMP_DESIRED"
done

# Neighbour table: "<mac> <global ipv6>" for entries that are not FAILED
ip -6 neigh show dev "$LAN_DEV" 2>/dev/null | awk '
    $1 ~ /^[23]/ && !/FAILED|INCOMPLETE/ {
        for (i = 1; i <= NF; i++)
            if ($i == "lladdr") print tolower($(i + 1)), tolower($1)
    }' > "$TMP_NEIGH"

collect_host() {
    local cfg="$1" name ip macs duid hostid m a addrs neigh eui lname
    config_get name "$cfg" name
    config_get ip "$cfg" ip
    [ -n "$name" ] && [ -n "$ip" ] || return 0
    ip="${ip%%/*}"
    name="${name%.$DOMAIN}"
    printf '%s.%s|%s\n' "$name" "$DOMAIN" "$ip" >> "$TMP_DESIRED"

    config_get macs "$cfg" mac
    config_get duid "$cfg" duid
    config_get hostid "$cfg" hostid
    lname=$(printf '%s' "$name" | tr 'A-Z' 'a-z')
    duid=$(printf '%s' "$duid" | tr 'A-Z' 'a-z')

    # Prefer stable addresses, in this order of trust:
    #  1. active DHCPv6 leases for this host (matched by hostname or DUID)
    #  2. the static DHCPv6 `hostid` on the LAN prefix
    #  3. stable EUI-64 addresses seen in the neighbour table for its MAC(s)
    # Only if none of those exist, fall back to whatever (privacy) addresses
    # the neighbour table shows for the MAC(s).
    addrs=""
    a=$(awk -v n="$lname" -v d="$duid" '
        /^#/ && ((n != "" && tolower($5) == n) || (d != "" && tolower($3) == d)) {
            split($9, x, "/"); print x[1]
        }' /tmp/odhcpd.leases 2>/dev/null)
    addrs="$addrs $a"
    [ -n "$hostid" ] && [ -n "$LAN_PFX" ] && addrs="$addrs ${LAN_PFX}::${hostid}"

    neigh=""
    for m in $macs; do
        m=$(printf '%s' "$m" | tr 'A-Z' 'a-z')
        a=$(awk -v m="$m" '$1 == m {print $2}' "$TMP_NEIGH")
        neigh="$neigh $a"
    done
    eui=$(printf '%s\n' $neigh | grep -E 'ff:fe[0-9a-f]{2}:')
    addrs="$addrs $eui"
    [ -z "$(printf '%s' $addrs)" ] && addrs="$neigh"

    printf '%s\n' $addrs | sort -u | while read -r a; do
        [ -n "$a" ] && printf '%s.%s|%s\n' "$name" "$V6_DOMAIN" "$a" >> "$TMP_DESIRED"
    done
}

config_load dhcp
config_foreach collect_host host

# ---------------------------------------------------------------------------
# Planner. Per domain and per address family (A / AAAA) it compares the desired
# addresses with the existing rewrites and emits:
#   ADD|domain|addr                    missing
#   UPD|domain|old|domain|new          stale entry replaced by a missing one
#   DEL|domain|addr                    stale or duplicate entry
# Entries that are already correct are left alone. Domains that are not in the
# desired list and CNAME rewrites are never touched. If no IPv6 address is known
# for a host right now (e.g. device offline), its existing AAAA rewrites are kept.
# ---------------------------------------------------------------------------
cat > "$TMP_UC" <<'EOF'
import { readfile } from 'fs';

let existing = json(readfile('@LIST@') || '[]') || [];
let desired = split(trim(readfile('@DESIRED@') || ''), '\n');
// Remove legacy AAAA rewrites from the IPv4 domain (IPv6 now lives in $V6_DOMAIN)
let purge = '@PURGE@' == '1';

let want = {};
let order = [];
for (let line in desired) {
    let p = split(line, '|');
    let dom = p[0], ans = lc(p[1] || '');
    if (!dom || !ans)
        continue;

    let ldom = lc(dom);
    if (!want[ldom]) {
        want[ldom] = { dom: dom, v4: [], v6: [] };
        push(order, ldom);
    }
    let fam = index(ans, ':') >= 0 ? 'v6' : 'v4';
    if (index(want[ldom][fam], ans) < 0)
        push(want[ldom][fam], ans);
}

function reconcile(dom, wantList, haveList) {
    let kept = {}, stale = [], missing = [];

    for (let e in haveList) {
        let a = lc(e.answer);
        if (index(wantList, a) >= 0 && !kept[a])
            kept[a] = true;
        else
            push(stale, e);
    }
    for (let a in wantList)
        if (!kept[a])
            push(missing, a);

    let i = 0;
    while (i < length(stale) && i < length(missing)) {
        printf('UPD|%s|%s|%s|%s\n', stale[i].domain, stale[i].answer, dom, missing[i]);
        i++;
    }
    for (let j = i; j < length(stale); j++)
        printf('DEL|%s|%s\n', stale[j].domain, stale[j].answer);
    for (let j = i; j < length(missing); j++)
        printf('ADD|%s|%s\n', dom, missing[j]);
}

for (let ldom in order) {
    let w = want[ldom];
    let have4 = [], have6 = [];

    for (let e in existing) {
        if (lc(e.domain) != ldom)
            continue;
        if (match(e.answer, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/))
            push(have4, e);
        else if (index(e.answer, ':') >= 0)
            push(have6, e);
    }

    if (length(w.v4) > 0) {
        reconcile(w.dom, w.v4, have4);
        if (purge && length(w.v6) == 0)
            reconcile(w.dom, [], have6);
    }
    if (length(w.v6) > 0)
        reconcile(w.dom, w.v6, have6);
}
EOF
PURGE=1
[ "$V6_DOMAIN" = "$DOMAIN" ] && PURGE=0
sed -i "s|@LIST@|$TMP_LIST|; s|@DESIRED@|$TMP_DESIRED|; s|@PURGE@|$PURGE|" "$TMP_UC"

# Fetch the current rewrites and build the action plan into $TMP_ACTIONS
build_plan() {
    if ! uclient-fetch -q -O "$TMP_LIST" \
        --header="Authorization: Basic ${AUTH_B64}" \
        "${ADGH_URL}/control/rewrite/list"; then
        logger -t adguard-rewrite "Failed to fetch ${ADGH_URL}/control/rewrite/list"
        echo "Failed to fetch rewrite list" >&2
        return 1
    fi
    if ! ucode "$TMP_UC" > "$TMP_ACTIONS"; then
        logger -t adguard-rewrite "Failed to build rewrite plan"
        echo "Failed to build rewrite plan" >&2
        return 1
    fi
}

# Execute $TMP_ACTIONS and set CHANGES to the number of actions
apply() {
    CHANGES=0
    while IFS='|' read -r op a b c d; do
        [ -z "$op" ] && continue
        CHANGES=$((CHANGES + 1))
        case "$op" in
            ADD)
                if api_post add "$(printf '{"domain":"%s","answer":"%s"}' "$a" "$b")"; then
                    logger -t adguard-rewrite "Added rewrite: ${a} -> ${b}"
                    echo "Added: ${a} -> ${b}"
                else
                    logger -t adguard-rewrite "Failed to add rewrite: ${a} -> ${b}"
                    echo "Failed: add ${a} -> ${b}" >&2
                fi
                ;;
            UPD)
                payload=$(printf '{"target":{"domain":"%s","answer":"%s"},"update":{"domain":"%s","answer":"%s"}}' "$a" "$b" "$c" "$d")
                if api_post update "$payload"; then
                    logger -t adguard-rewrite "Updated rewrite: ${a} ${b} -> ${d}"
                    echo "Updated: ${a} ${b} -> ${d}"
                elif api_post delete "$(printf '{"domain":"%s","answer":"%s"}' "$a" "$b")" \
                    && api_post add "$(printf '{"domain":"%s","answer":"%s"}' "$c" "$d")"; then
                    # Older AdGuard Home without /rewrite/update: delete + add
                    logger -t adguard-rewrite "Replaced rewrite: ${a} ${b} -> ${d}"
                    echo "Replaced: ${a} ${b} -> ${d}"
                else
                    logger -t adguard-rewrite "Failed to update rewrite: ${a} ${b} -> ${d}"
                    echo "Failed: update ${a} ${b} -> ${d}" >&2
                fi
                ;;
            DEL)
                if api_post delete "$(printf '{"domain":"%s","answer":"%s"}' "$a" "$b")"; then
                    logger -t adguard-rewrite "Removed rewrite: ${a} -> ${b}"
                    echo "Removed: ${a} -> ${b}"
                else
                    logger -t adguard-rewrite "Failed to remove rewrite: ${a} -> ${b}"
                    echo "Failed: delete ${a} -> ${b}" >&2
                fi
                ;;
        esac
    done < "$TMP_ACTIONS"
}

build_plan || exit 1

if [ "$1" = "--dry-run" ]; then
    cat "$TMP_ACTIONS"
    exit 0
fi

# AdGuard Home deletes *every* identical copy of an entry in one call, so
# after removing duplicates re-read the list and re-plan; this converges
# (re-adding the surviving entry) within a couple of passes.
PASS=0
while [ "$PASS" -lt 3 ]; do
    PASS=$((PASS + 1))
    apply
    [ "$CHANGES" -eq 0 ] && break
    build_plan || exit 1
    [ -s "$TMP_ACTIONS" ] || break
done

[ "$PASS" -eq 1 ] && [ "$CHANGES" -eq 0 ] && echo "Rewrites already up to date"
exit 0
