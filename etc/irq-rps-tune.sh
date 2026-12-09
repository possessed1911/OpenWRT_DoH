#!/bin/sh
# Pin MT7621 Ethernet and MT7915E Wi-Fi IRQs, NAPI/TX threads, and non-colliding RPS/RFS.

ETH_IRQ=$(awk "/1e100000\.ethernet/ {gsub(/:/,\"\",\$1); print \$1}" /proc/interrupts)
HIF_IRQ=$(awk "/mt7915e-hif/ {gsub(/:/,\"\",\$1); print \$1}" /proc/interrupts)
WIFI_IRQ=$(awk "\$NF == \"mt7915e\" {gsub(/:/,\"\",\$1); print \$1}" /proc/interrupts)

[ -n "$ETH_IRQ" ]  && [ -f "/proc/irq/$ETH_IRQ/smp_affinity" ]  && echo 1 > "/proc/irq/$ETH_IRQ/smp_affinity"
[ -n "$WIFI_IRQ" ] && [ -f "/proc/irq/$WIFI_IRQ/smp_affinity" ] && echo 4 > "/proc/irq/$WIFI_IRQ/smp_affinity"
[ -n "$HIF_IRQ" ]  && [ -f "/proc/irq/$HIF_IRQ/smp_affinity" ]  && echo 8 > "/proc/irq/$HIF_IRQ/smp_affinity"

for p in /proc/[0-9]*; do
    [ -r "$p/status" ] || continue
    name=$(awk "/^Name:/{print \$2; exit}" "$p/status" 2>/dev/null)
    pid=${p#/proc/}
    case "$name" in
        napi/mtk_eth-*)
            taskset -p -c 0 "$pid" >/dev/null 2>&1 || true
            ;;
        napi/phy0-*|mt76-tx*)
            taskset -p -c 2 "$pid" >/dev/null 2>&1 || true
            ;;
    esac
done

set_rps() {
    local dev="$1" mask="$2" flows="$3" q
    [ -d "/sys/class/net/$dev/queues" ] || return 0
    for q in /sys/class/net/"$dev"/queues/rx-*; do
        [ -f "$q/rps_cpus" ] && echo "$mask" > "$q/rps_cpus" 2>/dev/null || true
        [ -f "$q/rps_flow_cnt" ] && echo "$flows" > "$q/rps_flow_cnt" 2>/dev/null || true
    done
}

set_rps eth0 2 1024
set_rps wan 2 1024
set_rps phy0-ap0 a 1024
set_rps phy1-ap0 a 1024

exit 0
