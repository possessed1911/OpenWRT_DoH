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
DOMAIN=$(uci -q get dhcp.main.domain)
[ -z "$DOMAIN" ] && DOMAIN="lan"
V6_DOMAIN="${V6_DOMAIN:-web}"
network_get_device LAN_DEV lan || LAN_DEV="br-lan"

AUTH_B64=$(ADGH_USER="$ADGH_USER" ADGH_PASS="$ADGH_PASS" ucode -e 'print(b64enc(getenv("ADGH_USER") + ":" + getenv("ADGH_PASS")));')
TMP_LIST="/tmp/adgh-rewrites.$$"
TMP_DESIRED="/tmp/adgh-desired.$$"
TMP_NEIGH="/tmp/adgh-neigh.$$"
TMP_LEASES="/tmp/adgh-leases.$$"
TMP_UC="/tmp/adgh-plan.$$.uc"
TMP_ACTIONS="/tmp/adgh-actions.$$"
exec 8>/tmp/adguard-rewrite.lock
flock -x 8 || exit 0
trap 'rm -f "$TMP_LIST" "$TMP_DESIRED" "$TMP_NEIGH" "$TMP_LEASES" "$TMP_UC" "$TMP_ACTIONS"; flock -u 8 2>/dev/null; exec 8>&- 2>/dev/null' EXIT

# POST a JSON payload to /control/rewrite/<endpoint>
api_post() {
    uclient-fetch -q -T 15 -O /dev/null \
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
LAN_V6_SAMPLE=$(printf '%s\n' "$ROUTER_V6" | head -n 1)

printf '%s.%s|%s\n' "$ROUTER_HOST" "$DOMAIN" "$LAN_IP" > "$TMP_DESIRED"
for a in $ROUTER_V6; do
    printf '%s.%s|%s\n' "$ROUTER_HOST" "$V6_DOMAIN" "$a" >> "$TMP_DESIRED"
done

# Neighbour table: "<mac> <canonical global ipv6>" filtered to current /64 prefix
ip -6 neigh show dev "$LAN_DEV" 2>/dev/null | LAN_V6="$LAN_V6_SAMPLE" ucode -e '
    import { stdin } from "fs";
    let sample = getenv("LAN_V6") || "";
    let pfx = sample ? slice(iptoarr(sample) || [], 0, 8) : null;
    function same_pfx(a) {
        if (!pfx || length(pfx) != 8) return true;
        let arr = iptoarr(a);
        if (!arr || length(arr) != 16) return false;
        for (let i = 0; i < 8; i++) if (arr[i] != pfx[i]) return false;
        return true;
    }
    for (let line = stdin.read("line"); length(line) > 0; line = stdin.read("line")) {
        if (match(line, /FAILED|INCOMPLETE/)) continue;
        let f = split(trim(line), /[ \t]+/);
        if (!f[0] || !match(f[0], /^[23]/)) continue;
        let mac = "";
        for (let i = 1; i + 1 < length(f); i++) {
            if (f[i] == "lladdr") { mac = lc(f[i + 1]); break; }
        }
        if (!mac || !same_pfx(f[0])) continue;
        printf("%s %s\n", mac, arrtoip(iptoarr(f[0])));
    }
' > "$TMP_NEIGH"

# DHCPv6 leases: "<hostname>|<duid>|<canonical ipv6>" scanning $9..$NF, filtered to /64
if [ -f /tmp/odhcpd.leases ]; then
    LAN_V6="$LAN_V6_SAMPLE" ucode -e '
        import { open } from "fs";
        let sample = getenv("LAN_V6") || "";
        let pfx = sample ? slice(iptoarr(sample) || [], 0, 8) : null;
        function same_pfx(a) {
            if (!pfx || length(pfx) != 8) return true;
            let arr = iptoarr(a);
            if (!arr || length(arr) != 16) return false;
            for (let i = 0; i < 8; i++) if (arr[i] != pfx[i]) return false;
            return true;
        }
        let fh = open("/tmp/odhcpd.leases", "r");
        if (fh) {
            for (let line = fh.read("line"); length(line) > 0; line = fh.read("line")) {
                if (substr(line, 0, 1) != "#") continue;
                let f = split(trim(line), /[ \t]+/);
                let duid = lc(f[2] || "");
                let host = lc(f[4] || "");
                for (let i = 8; i < length(f); i++) {
                    let ip = split(f[i], "/")[0];
                    if (index(ip, ":") >= 0 && same_pfx(ip)) {
                        printf("%s|%s|%s\n", host, duid, arrtoip(iptoarr(ip)));
                    }
                }
            }
            fh.close();
        }
    ' > "$TMP_LEASES"
else
    : > "$TMP_LEASES"
fi

collect_host() {
    local cfg="$1" name ip macs duid hostid m a addrs neigh eui lname hid_ip v6_source
    config_get name "$cfg" name
    config_get ip "$cfg" ip
    [ -n "$name" ] && [ -n "$ip" ] || return 0
    ip="${ip%%/*}"
    name="${name%.$DOMAIN}"
    printf '%s.%s|%s\n' "$name" "$DOMAIN" "$ip" >> "$TMP_DESIRED"
    printf '%s.%s|\n' "$name" "$V6_DOMAIN" >> "$TMP_DESIRED"

    config_get macs "$cfg" mac
    config_get duid "$cfg" duid
    config_get hostid "$cfg" hostid
    lname=$(printf '%s' "$name" | tr 'A-Z' 'a-z')
    duid=$(printf '%s' "$duid" | tr 'A-Z' 'a-z')

    # Strict fallback priority:
    #  1. active DHCPv6 leases (by hostname or DUID) + static `hostid` on LAN prefix
    #  2. stable EUI-64 addresses seen in the neighbour table for its MAC(s)
    #  3. privacy addresses from the neighbour table for its MAC(s)
    addrs=$(awk -F'|' -v n="$lname" -v d="$duid" '
        (n != "" && $1 == n) || (d != "" && $2 == d) { print $3 }
    ' "$TMP_LEASES")

    if [ -n "$hostid" ] && [ -n "$LAN_V6_SAMPLE" ]; then
        hid_ip=$(LAN_V6="$LAN_V6_SAMPLE" HOSTID="$hostid" ucode -e '
            let pfx = iptoarr(getenv("LAN_V6"));
            let hid = getenv("HOSTID");
            if (index(hid, ":") < 0) hid = "::" + hid;
            else if (substr(hid, 0, 1) != ":") hid = "::" + hid;
            let suf = iptoarr(hid);
            if (pfx && suf && length(pfx) == 16 && length(suf) == 16) {
                for (let i = 8; i < 16; i++) pfx[i] = suf[i];
                print(arrtoip(pfx));
            }
        ')
        [ -n "$hid_ip" ] && addrs="$addrs $hid_ip"
    fi

    v6_source="stable"
    if [ -z "$(printf '%s' $addrs)" ]; then
        neigh=""
        for m in $macs; do
            m=$(printf '%s' "$m" | tr 'A-Z' 'a-z')
            a=$(awk -v m="$m" '$1 == m {print $2}' "$TMP_NEIGH")
            neigh="$neigh $a"
        done
        eui=$(printf '%s\n' $neigh | grep -E 'ff:fe[0-9a-f]{2}:')
        if [ -n "$eui" ]; then
            addrs="$eui"
        else
            addrs="$neigh"
            v6_source="privacy"
        fi
    fi

    printf '%s\n' $addrs | sort -u | while read -r a; do
        [ -n "$a" ] && printf '%s.%s|%s|%s\n' "$name" "$V6_DOMAIN" "$a" "$v6_source" >> "$TMP_DESIRED"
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
# ---------------------------------------------------------------------------
cat > "$TMP_UC" <<'EOF'
import { readfile } from 'fs';

let existing = json(readfile('@LIST@') || '[]') || [];
let desired = split(trim(readfile('@DESIRED@') || ''), '\n');
let purge = '@PURGE@' == '1';
let lanSample = '@LAN_V6@';
let lanPfx8 = lanSample ? slice(iptoarr(lanSample) || [], 0, 8) : null;

function same_prefix(addr) {
    if (!lanPfx8 || length(lanPfx8) != 8)
        return false;
    let arr = iptoarr(addr);
    if (!arr || length(arr) != 16)
        return false;
    for (let i = 0; i < 8; i++)
        if (arr[i] != lanPfx8[i])
            return false;
    return true;
}

let want = {};
let order = [];
for (let line in desired) {
    let p = split(line, '|');
    let dom = p[0], ans = lc(p[1] || ''), src = p[2] || 'stable';
    if (!dom)
        continue;

    let ldom = lc(dom);
    if (!want[ldom]) {
        want[ldom] = { dom: dom, v4: [], v6: [], v6_privacy: true };
        push(order, ldom);
    }
    if (!ans)
        continue;
    let fam = index(ans, ':') >= 0 ? 'v6' : 'v4';
    if (fam == 'v6') {
        let arr = iptoarr(ans);
        if (arr) ans = arrtoip(arr);
        if (src != 'privacy')
            want[ldom].v6_privacy = false;
    }
    if (index(want[ldom][fam], ans) < 0)
        push(want[ldom][fam], ans);
}

function reconcile(dom, wantList, haveList) {
    let kept = {}, stale = [], missing = [];

    for (let e in haveList) {
        let a = lc(e.answer);
        if (index(a, ':') >= 0) {
            let arr = iptoarr(a);
            if (arr) a = arrtoip(arr);
        }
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
    if (length(w.v6) > 0) {
        let target6 = w.v6;
        if (w.v6_privacy && length(have6) > 0) {
            let euiKeep = [];
            for (let e in have6) {
                let a = lc(e.answer);
                if (same_prefix(a) && match(a, /ff:fe[0-9a-f]{2}:/)) {
                    let arr = iptoarr(a);
                    let ca = arr ? arrtoip(arr) : a;
                    if (index(euiKeep, ca) < 0)
                        push(euiKeep, ca);
                }
            }
            if (length(euiKeep) > 0)
                target6 = euiKeep;
        }
        reconcile(w.dom, target6, have6);
    } else if (!(purge && length(w.v4) > 0) && lanPfx8 && length(have6) > 0) {
        let keep = [];
        for (let e in have6) {
            let a = lc(e.answer);
            if (same_prefix(a)) {
                let arr = iptoarr(a);
                let ca = arr ? arrtoip(arr) : a;
                if (index(keep, ca) < 0)
                    push(keep, ca);
            }
        }
        reconcile(w.dom, keep, have6);
    }
}
EOF
PURGE=1
[ "$V6_DOMAIN" = "$DOMAIN" ] && PURGE=0
sed -i "s|@LIST@|$TMP_LIST|; s|@DESIRED@|$TMP_DESIRED|; s|@PURGE@|$PURGE|; s|@LAN_V6@|$LAN_V6_SAMPLE|" "$TMP_UC"

# Fetch the current rewrites and build the action plan into $TMP_ACTIONS
build_plan() {
    if ! uclient-fetch -q -T 15 -O "$TMP_LIST" \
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
                if api_post delete "$(printf '{"domain":"%s","answer":"%s"}' "$a" "$b")" \
                    && api_post add "$(printf '{"domain":"%s","answer":"%s"}' "$c" "$d")"; then
                    logger -t adguard-rewrite "Replaced rewrite: ${a} ${b} -> ${d}"
                    echo "Replaced: ${a} ${b} -> ${d}"
                else
                    logger -t adguard-rewrite "Failed to replace rewrite: ${a} ${b} -> ${d}"
                    echo "Failed: replace ${a} ${b} -> ${d}" >&2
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
