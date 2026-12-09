#!/bin/sh

. /etc/doh-common.sh

PROBE_DOMAIN="cloudflare.com"
DOH_SERVER="127.0.0.1:5000"
LAN_IP="192.168.0.1"
HEALTHY_INTERVAL=60
DEGRADED_INTERVAL=15
FAIL_THRESHOLD=3
FAIL_COUNT=0

trap "doh_unlock" EXIT
SLEEP_PID=""
trap '[ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null; doh_unlock; exit 0' INT TERM

logger -t doh-watchdog "Starting dynamic DoH failover watchdog (Healthy: ${HEALTHY_INTERVAL}s, Degraded: ${DEGRADED_INTERVAL}s, Target: ${DOH_SERVER})."

check_pppoe_connectivity() {
    local wan_up
    wan_up=$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e "@.up")
    [ "$wan_up" = "true" ] || return 1

    ping -c 1 -W 2 -I pppoe-wan 1.1.1.1 >/dev/null 2>&1 \
        || ping -c 1 -W 2 -I pppoe-wan 8.8.8.8 >/dev/null 2>&1 \
        || ping -6 -c 1 -W 2 -I pppoe-wan 2606:4700:4700::1111 >/dev/null 2>&1 \
        || ping -6 -c 1 -W 2 -I pppoe-wan 2001:4860:4860::8888 >/dev/null 2>&1 \
        || return 1

    return 0
}

# One-time cleanup of any legacy persistent firewall.doh_*.enabled="0"
if doh_lock; then
    fw_dirty=0
    for r in $(doh_get_redirects); do
        if [ "$(uci -q get firewall."$r".enabled)" = "0" ]; then
            uci -q delete firewall."$r".enabled
            fw_dirty=1
        fi
    done
    if [ "$fw_dirty" -eq 1 ]; then
        uci commit firewall
        /etc/init.d/firewall reload >/dev/null 2>&1
    fi
    doh_sync_dnsmasq "$LAN_IP"
    doh_unlock
fi

while true; do
    sleep_time="$HEALTHY_INTERVAL"
    if nslookup "$PROBE_DOMAIN" "$DOH_SERVER" >/dev/null 2>&1; then
        FAIL_COUNT=0
        if doh_failover_active || [ -f /tmp/doh-failover ]; then
            logger -t doh-watchdog "AdGuard DoH is healthy. Restoring RAM nftables & dnsmasq upstream to primary."
            if doh_lock; then
                doh_failover_disable
                doh_unlock
            fi
        fi
    else
        if ! check_pppoe_connectivity; then
            logger -t doh-watchdog "AdGuard probe failed, but PPPoE WAN has no connectivity. Suppressing DoH swap."
            FAIL_COUNT=0
        else
            [ "$FAIL_COUNT" -lt "$FAIL_THRESHOLD" ] && FAIL_COUNT=$((FAIL_COUNT + 1))
            sleep_time="$DEGRADED_INTERVAL"
            logger -t doh-watchdog "AdGuard DoH probe failed ($FAIL_COUNT/$FAIL_THRESHOLD) while PPPoE is online."
            if [ "$FAIL_COUNT" -ge "$FAIL_THRESHOLD" ]; then
                if ! doh_failover_active; then
                    logger -t doh-watchdog "AdGuard DoH confirmed DOWN! Activating RAM failover to Google DoH (port 5054)."
                    if doh_lock; then
                        doh_failover_enable
                        doh_unlock
                    fi
                fi
            fi
        fi
    fi
    doh_failover_active && sleep_time="$DEGRADED_INTERVAL"
    sleep "$sleep_time" &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null || true
    SLEEP_PID=""
done
