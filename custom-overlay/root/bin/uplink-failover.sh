#!/usr/bin/env bash
#
# uplink-failover.sh — switch the default route between a main and a reserve
# uplink based on ICMP reachability of one or more probe hosts.
#
# How it works:
#   * A pinned /32 host route for every probe target is installed via the main
#     uplink (and via the reserve one while probing it), so the probe always
#     leaves through the link being tested, no matter where the default route
#     currently points.
#   * The main link must fail FAIL_THRESHOLD checks in a row before failover,
#     and succeed OK_THRESHOLD checks in a row before failback.
#   * Any switch is additionally rate-limited by MIN_SWITCH_INTERVAL, so no
#     more than one route change per that many seconds.
#
# Usage:
#   uplink-failover.sh [-c /etc/uplink-failover.conf] [--once] [--dry-run] [-v]
#
# Must run as root (it changes the routing table and pings from a fixed iface).

set -uo pipefail

##############################################################################
# Configuration — override in the config file, not here.
##############################################################################

# Main uplink.
MAIN_IF="eth0"
MAIN_GW="192.168.1.1"

# Reserve uplink.
BACKUP_IF="eth1"
BACKUP_GW="192.168.2.1"

# Probe targets (IP addresses, not names — DNS may itself be broken).
PROBE_HOSTS=(8.8.8.8 1.1.1.1)

# Require *all* probe hosts to answer for a link to count as up.
# 0 = any single answer is enough (recommended).
REQUIRE_ALL=0

# Ping tuning.
PING_COUNT=3          # echo requests per host
PING_TIMEOUT=2        # seconds to wait for a reply
PING_INTERVAL=0.3     # seconds between requests (needs root below 0.2)

# Check loop.
CHECK_INTERVAL=5      # seconds between health checks
FAIL_THRESHOLD=3      # consecutive failed checks before failing over
OK_THRESHOLD=3        # consecutive good checks before failing back

# Never switch more often than this (seconds). This is the flap damper.
MIN_SWITCH_INTERVAL=60

# Only fail over if the reserve link itself answers the probes.
# 0 = fail over blindly (useful if the reserve blocks ICMP).
REQUIRE_BACKUP_HEALTHY=1

# Drop conntrack entries after a switch so existing NAT sessions are not
# pinned to the dead uplink. Silently skipped if conntrack(8) is absent.
FLUSH_CONNTRACK=1

# Optional command run after every switch. Receives the new state as $1
# ("backup" after failover, "main" after failback) and the interface as $2.
ON_SWITCH=""

CONFIG_FILE="/etc/uplink-failover.conf"

##############################################################################
# Argument parsing
##############################################################################

RUN_ONCE=0
DRY_RUN=0
VERBOSE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--config)  CONFIG_FILE="$2"; shift 2 ;;
        --once)       RUN_ONCE=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -v|--verbose) VERBOSE=1; shift ;;
        -h|--help)    sed -n '2,20p' "$0"; exit 0 ;;
        *)            echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

if [[ -r "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

##############################################################################
# Logging
##############################################################################

log() {
    local level="$1"; shift
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" >&2
    command -v logger >/dev/null 2>&1 &&
        logger -t uplink-failover -p "daemon.${level}" -- "$*"
}
info()  { log info "$@"; }
warn()  { log warning "$@"; }
err()   { log err "$@"; }
debug() { (( VERBOSE )) && log debug "$@"; return 0; }

##############################################################################
# Sanity checks
##############################################################################

for cmd in ip ping; do
    command -v "$cmd" >/dev/null 2>&1 || { err "$cmd not found in PATH"; exit 1; }
done

if [[ $EUID -ne 0 && $DRY_RUN -eq 0 ]]; then
    err "must run as root"
    exit 1
fi

if [[ -z "$MAIN_IF" || -z "$MAIN_GW" || -z "$BACKUP_IF" || -z "$BACKUP_GW" ]]; then
    err "MAIN_IF/MAIN_GW/BACKUP_IF/BACKUP_GW must all be set"
    exit 1
fi

if [[ ${#PROBE_HOSTS[@]} -eq 0 ]]; then
    err "PROBE_HOSTS is empty"
    exit 1
fi

##############################################################################
# Route helpers
##############################################################################

run() {
    if (( DRY_RUN )); then
        info "[dry-run] $*"
        return 0
    fi
    "$@"
}

# Pin the probe targets to a specific uplink so the ICMP test really goes
# out over that link.
pin_probes() {
    local gw="$1" ifn="$2" host
    for host in "${PROBE_HOSTS[@]}"; do
        run ip route replace "$host" via "$gw" dev "$ifn" 2>/dev/null ||
            debug "could not pin $host via $gw dev $ifn"
    done
}

unpin_probes() {
    local host
    for host in "${PROBE_HOSTS[@]}"; do
        ip route del "$host" >/dev/null 2>&1
    done
}

link_is_up() {
    local ifn="$1" state
    state=$(cat "/sys/class/net/${ifn}/operstate" 2>/dev/null) || return 1
    [[ "$state" == "up" || "$state" == "unknown" ]]
}

# Which uplink does the current default route use?
current_default_if() {
    ip -4 route show default | awk '/^default/ {for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}'
}

set_default_route() {
    local gw="$1" ifn="$2" line out

    # Remove every other default route (static configs, DHCP clients, ...).
    # With several same-metric defaults 'ip route replace' fails with EEXIST
    # when the wanted route exists but is not the first one.
    while read -r line; do
        [[ -z "$line" || "$line" == "default via $gw dev $ifn"* ]] && continue
        # shellcheck disable=SC2086  # split the route spec into ip arguments
        out=$(run ip route del $line 2>&1) ||
            warn "failed to delete stale route '$line': $out"
    done < <(ip -4 route show default)

    out=$(run ip route replace default via "$gw" dev "$ifn" 2>&1) || {
        err "failed to set default route via $gw dev $ifn: $out"
        return 1
    }
    return 0
}

flush_conntrack() {
    (( FLUSH_CONNTRACK )) || return 0
    command -v conntrack >/dev/null 2>&1 || return 0
    run conntrack -F >/dev/null 2>&1 || true
}

##############################################################################
# Health check
##############################################################################

# probe_link <gw> <iface> -> 0 if the link reaches the probe hosts
probe_link() {
    local gw="$1" ifn="$2" host ok=0 bad=0

    link_is_up "$ifn" || { debug "$ifn is down (operstate)"; return 1; }

    pin_probes "$gw" "$ifn"

    for host in "${PROBE_HOSTS[@]}"; do
        if ping -n -q -I "$ifn" \
                -c "$PING_COUNT" -i "$PING_INTERVAL" \
                -W "$PING_TIMEOUT" -w "$((PING_TIMEOUT + 2))" \
                "$host" >/dev/null 2>&1; then
            ok=$((ok + 1))
        else
            bad=$((bad + 1))
        fi
    done

    debug "probe via $ifn: ok=$ok failed=$bad"

    if (( REQUIRE_ALL )); then
        (( bad == 0 ))
    else
        (( ok > 0 ))
    fi
}

##############################################################################
# Switching
##############################################################################

STATE=""            # "main" or "backup"
LAST_SWITCH=0
FAIL_COUNT=0
OK_COUNT=0

switch_to() {
    local target="$1" gw ifn
    if [[ "$target" == "main" ]]; then
        gw="$MAIN_GW"; ifn="$MAIN_IF"
    else
        gw="$BACKUP_GW"; ifn="$BACKUP_IF"
    fi

    set_default_route "$gw" "$ifn" || return 1

    STATE="$target"
    LAST_SWITCH=$(date +%s)
    FAIL_COUNT=0
    OK_COUNT=0

    flush_conntrack
    info "default route switched to ${target} uplink ($ifn via $gw)"

    if [[ -n "$ON_SWITCH" ]]; then
        run "$ON_SWITCH" "$target" "$ifn" ||
            warn "ON_SWITCH handler exited non-zero"
    fi
    return 0
}

# Make sure the default route really points at the uplink we think we are on.
# Nothing else installs it, and a DHCP renewal or a manual change can replace
# or drop it behind our back.
ensure_default_route() {
    local gw ifn cur count
    if [[ "$STATE" == "main" ]]; then
        gw="$MAIN_GW"; ifn="$MAIN_IF"
    else
        gw="$BACKUP_GW"; ifn="$BACKUP_IF"
    fi

    cur=$(current_default_if)
    count=$(ip -4 route show default | grep -c .)
    [[ "$cur" == "$ifn" ]] && (( count <= 1 )) && return 0

    if [[ -z "$cur" ]]; then
        info "no default route, installing ${STATE} uplink ($ifn via $gw)"
    elif [[ "$cur" == "$ifn" ]]; then
        info "$count default routes present, keeping only ${STATE} uplink ($ifn via $gw)"
    else
        info "default route points at $cur, restoring ${STATE} uplink ($ifn via $gw)"
    fi
    set_default_route "$gw" "$ifn"
}

switch_allowed() {
    local now elapsed
    now=$(date +%s)
    elapsed=$((now - LAST_SWITCH))
    if (( elapsed < MIN_SWITCH_INTERVAL )); then
        debug "switch suppressed, $((MIN_SWITCH_INTERVAL - elapsed))s left of the $MIN_SWITCH_INTERVAL s hold-down"
        return 1
    fi
    return 0
}

##############################################################################
# Main loop
##############################################################################

cleanup() {
    info "stopping, removing pinned probe routes"
    unpin_probes
    exit 0
}
trap cleanup INT TERM

# Determine the starting state from the live routing table.
case "$(current_default_if)" in
    "$MAIN_IF")   STATE="main" ;;
    "$BACKUP_IF") STATE="backup" ;;
    *)            # Nobody installed a default route (we own it now), so pick
                  # the uplink that actually answers.
                  if probe_link "$MAIN_GW" "$MAIN_IF"; then
                      STATE="main"
                  elif probe_link "$BACKUP_GW" "$BACKUP_IF"; then
                      STATE="backup"
                  else
                      STATE="main"
                  fi
                  warn "no default route on either uplink, starting on $STATE"
                  ;;
esac

ensure_default_route

info "started: main=$MAIN_IF via $MAIN_GW, reserve=$BACKUP_IF via $BACKUP_GW, current=$STATE, probes=${PROBE_HOSTS[*]}, hold-down=${MIN_SWITCH_INTERVAL}s"

while :; do
    if probe_link "$MAIN_GW" "$MAIN_IF"; then
        main_up=1
    else
        main_up=0
    fi

    if [[ "$STATE" == "main" ]]; then
        if (( main_up )); then
            FAIL_COUNT=0
        else
            FAIL_COUNT=$((FAIL_COUNT + 1))
            warn "main uplink check failed ($FAIL_COUNT/$FAIL_THRESHOLD)"
        fi

        if (( FAIL_COUNT >= FAIL_THRESHOLD )) && switch_allowed; then
            if (( REQUIRE_BACKUP_HEALTHY )) && ! probe_link "$BACKUP_GW" "$BACKUP_IF"; then
                warn "reserve uplink is also unreachable, staying on main"
            else
                switch_to backup
            fi
        fi
    else
        if (( main_up )); then
            OK_COUNT=$((OK_COUNT + 1))
            info "main uplink is back ($OK_COUNT/$OK_THRESHOLD)"
        else
            OK_COUNT=0
        fi

        if (( OK_COUNT >= OK_THRESHOLD )) && switch_allowed; then
            switch_to main
        fi
    fi

    # Re-assert the default route in case something else changed or dropped it.
    ensure_default_route

    # Keep the probes pinned to the main uplink between checks so the reserve
    # link is not the one being measured next round.
    pin_probes "$MAIN_GW" "$MAIN_IF"

    (( RUN_ONCE )) && break
    sleep "$CHECK_INTERVAL"
done

unpin_probes
