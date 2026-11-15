#!/usr/bin/env bash
#
# uplink-failover.sh — switch the default route between a main and a reserve
# uplink based on ICMP reachability of one or more probe hosts.
#
# How it works:
#   * Each uplink gets its own routing table holding just its default route
#     (MAIN_TABLE, BACKUP_TABLE). The gateway comes from MAIN_GW/BACKUP_GW if
#     set, otherwise from GW_DIR/<iface>-default-route, which
#     /etc/udhcpc/no-default-route.script writes on every DHCP lease.
#     Point-to-point links without a gateway get "default dev <iface>".
#   * The main table is never modified; any default route there is hidden by
#     the first policy rule. Rules (RULE_PREF is the base preference):
#       RULE_PREF+0   lookup main suppress_prefixlength 0   (all but defaults)
#       RULE_PREF+10  lookup BACKUP_TABLE                    (only after failover)
#       RULE_PREF+20  lookup MAIN_TABLE
#       RULE_PREF+30  lookup BACKUP_TABLE
#     Failover and failback only add or remove the RULE_PREF+10 rule, which is
#     a single atomic change.
#   * Probes are sent with 'ping -I <iface>' (SO_BINDTODEVICE). The kernel then
#     skips routes via any other interface during lookup, so each probe leaves
#     through the link being tested, whichever uplink is currently preferred.
#   * The main link must fail FAIL_THRESHOLD checks in a row before failover,
#     and succeed OK_THRESHOLD checks in a row before failback.
#   * Any switch is additionally rate-limited by MIN_SWITCH_INTERVAL, so no
#     more than one route change per that many seconds.
#
# Usage:
#   uplink-failover.sh [-c /etc/uplink-failover.conf] [--once] [--dry-run] [-v]
#
# Must run as root (it changes routing tables and rules, and pings from a
# fixed iface). Tables and rules are left in place on exit, so a restart
# resumes on whichever uplink was active.

set -uo pipefail

##############################################################################
# Configuration — override in the config file, not here.
##############################################################################

# Main uplink. Leave MAIN_GW empty to use the gateway learned by DHCP.
MAIN_IF="eth0"
MAIN_GW=""

# Reserve uplink. Leave BACKUP_GW empty to use the gateway learned by DHCP.
BACKUP_IF="eth1"
BACKUP_GW=""

# Where the udhcpc script saves learned gateways (<iface>-default-route).
GW_DIR="/var/run/network"

# Routing tables holding each uplink's default route (numeric IDs).
MAIN_TABLE=101
BACKUP_TABLE=102

# Base preference of the policy rules; RULE_PREF..RULE_PREF+30 are used.
# Must be below 32766 (the stock "lookup main" rule).
RULE_PREF=1000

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
        -h|--help)    sed -n '2,33p' "$0"; exit 0 ;;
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

if [[ -z "$MAIN_IF" || -z "$BACKUP_IF" || "$MAIN_IF" == "$BACKUP_IF" ]]; then
    err "MAIN_IF and BACKUP_IF must be set and differ"
    exit 1
fi

if [[ ${#PROBE_HOSTS[@]} -eq 0 ]]; then
    err "PROBE_HOSTS is empty"
    exit 1
fi

if ! [[ "$MAIN_TABLE" =~ ^[0-9]+$ && "$BACKUP_TABLE" =~ ^[0-9]+$ &&
        "$RULE_PREF" =~ ^[0-9]+$ ]] ||
   (( MAIN_TABLE == BACKUP_TABLE || RULE_PREF + 30 >= 32766 )); then
    err "MAIN_TABLE/BACKUP_TABLE must be distinct numbers and RULE_PREF+30 < 32766"
    exit 1
fi

PREF_MAIN_ONLY=$RULE_PREF                # lookup main suppress_prefixlength 0
PREF_OVERRIDE=$((RULE_PREF + 10))        # lookup BACKUP_TABLE, backup state only
PREF_MAIN_UPLINK=$((RULE_PREF + 20))     # lookup MAIN_TABLE
PREF_BACKUP_UPLINK=$((RULE_PREF + 30))   # lookup BACKUP_TABLE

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

link_is_up() {
    local ifn="$1" state
    state=$(cat "/sys/class/net/${ifn}/operstate" 2>/dev/null) || return 1
    [[ "$state" == "up" || "$state" == "unknown" ]]
}

# IFF_POINTOPOINT (0x10): ppp, wireguard, some LTE modems — no gateway needed.
link_is_p2p() {
    local flags
    flags=$(cat "/sys/class/net/$1/flags" 2>/dev/null) || return 1
    (( flags & 0x10 ))
}

# Gateway learned by DHCP on <iface>, empty if there is no lease.
learned_gw() {
    local gw=""
    read -r gw < "$GW_DIR/$1-default-route" 2>/dev/null
    [[ "$gw" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && echo "$gw"
}

# Current default route of <table> as "default [via <gw>] dev <iface>".
table_route() {
    ip -4 route show table "$1" 2>/dev/null |
        awk '$1 == "default" {
                 out = "default"
                 for (i = 2; i < NF; i++)
                     if ($i == "via" || $i == "dev") out = out " " $i " " $(i + 1)
                 print out; exit
             }'
}

# Human-readable description of <table>'s uplink, for log messages.
describe_table() {
    local r
    r=$(table_route "$1")
    echo "${r:-no route}"
}

# ensure_table_route <iface> <configured gw> <table>
# Keep the uplink's default route in <table>. The kernel flushes it when the
# interface loses its address or goes admin-down, and a new DHCP lease can
# move the gateway, so this runs every round.
ensure_table_route() {
    local ifn="$1" gw="$2" table="$3" want have out
    local -a spec

    [[ -n "$gw" ]] || gw=$(learned_gw "$ifn")
    if [[ -n "$gw" ]]; then
        want="default via $gw dev $ifn"
        spec=(via "$gw" dev "$ifn")
    elif link_is_p2p "$ifn"; then
        want="default dev $ifn"
        spec=(dev "$ifn")
    else
        # No lease right now. Drop the stale route so a dead gateway is not
        # used; the probes will report the link as down.
        have=$(table_route "$table")
        if [[ -n "$have" ]]; then
            run ip -4 route flush table "$table" >/dev/null 2>&1
            info "table $table: $have -> no route ($ifn has no DHCP gateway)"
        fi
        return 0
    fi

    have=$(table_route "$table")
    [[ "$have" == "$want" ]] && return 0

    out=$(run ip -4 route replace default "${spec[@]}" table "$table" 2>&1) || {
        if link_is_up "$ifn"; then
            warn "failed to set '$want' in table $table: $out"
        else
            debug "$ifn is down, could not set '$want' in table $table"
        fi
        return 1
    }
    info "table $table: ${have:-no route} -> $want"
    return 0
}

# Rules at <pref>, normalised to "from all lookup <table> ...", one per line.
rules_at() {
    ip -4 rule show | awk -v p="$1:" '$1 == p {$1 = ""; sub(/^ +/, ""); sub(/ +$/, ""); print}'
}

# ensure_rule <pref> <lookup table> [extra args...]
# Make <pref> hold exactly this one rule.
ensure_rule() {
    local pref="$1" table="$2" want have out
    shift 2
    want="from all lookup $table${*:+ $*}"
    have=$(rules_at "$pref")
    [[ "$have" == "$want" ]] && return 0

    while [[ -n "$(rules_at "$pref")" ]] && (( ! DRY_RUN )); do
        ip -4 rule del pref "$pref" 2>/dev/null || break
    done
    out=$(run ip -4 rule add pref "$pref" lookup "$table" "$@" 2>&1) || {
        err "failed to add rule pref $pref lookup $table $*: $out"
        return 1
    }
    debug "rule $pref: $want"
    return 0
}

remove_rule() {
    local pref="$1" out
    [[ -z "$(rules_at "$pref")" ]] && return 0
    if (( DRY_RUN )); then
        info "[dry-run] ip -4 rule del pref $pref"
        return 0
    fi
    while [[ -n "$(rules_at "$pref")" ]]; do
        out=$(ip -4 rule del pref "$pref" 2>&1) || {
            err "failed to delete rule pref $pref: $out"
            return 1
        }
    done
    debug "rule $pref removed"
    return 0
}

# Point the override rule at the uplink for <state> ("main" or "backup").
apply_state_rule() {
    if [[ "$1" == "backup" ]]; then
        ensure_rule "$PREF_OVERRIDE" "$BACKUP_TABLE"
    else
        remove_rule "$PREF_OVERRIDE"
    fi
}

# Make sure both uplink tables and all policy rules match STATE. A DHCP
# renewal, an interface bounce or a manual change can drop parts of it.
ensure_routing() {
    ensure_table_route "$MAIN_IF" "$MAIN_GW" "$MAIN_TABLE"
    ensure_table_route "$BACKUP_IF" "$BACKUP_GW" "$BACKUP_TABLE"
    ensure_rule "$PREF_MAIN_ONLY" main suppress_prefixlength 0
    ensure_rule "$PREF_MAIN_UPLINK" "$MAIN_TABLE"
    ensure_rule "$PREF_BACKUP_UPLINK" "$BACKUP_TABLE"
    [[ -n "$STATE" ]] && apply_state_rule "$STATE"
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

# probe_link <iface> <table> -> 0 if the link reaches the probe hosts
probe_link() {
    local ifn="$1" table="$2" host ok=0 bad=0

    link_is_up "$ifn" || { debug "$ifn is down (operstate)"; return 1; }
    # Without a route the kernel would treat every probe host as on-link.
    [[ -n "$(table_route "$table")" ]] || { debug "$ifn has no route"; return 1; }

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
    local target="$1" ifn table
    if [[ "$target" == "main" ]]; then
        ifn="$MAIN_IF"; table="$MAIN_TABLE"
    else
        ifn="$BACKUP_IF"; table="$BACKUP_TABLE"
    fi

    apply_state_rule "$target" || return 1

    STATE="$target"
    LAST_SWITCH=$(date +%s)
    FAIL_COUNT=0
    OK_COUNT=0

    flush_conntrack
    info "default route switched to ${target} uplink ($(describe_table "$table"))"

    if [[ -n "$ON_SWITCH" ]]; then
        run "$ON_SWITCH" "$target" "$ifn" ||
            warn "ON_SWITCH handler exited non-zero"
    fi
    return 0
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
    info "stopping on ${STATE:-unknown} uplink, routing tables and rules left in place"
    exit 0
}
trap cleanup INT TERM

ensure_routing

# Resume the state left by a previous run; otherwise pick the uplink that
# actually answers, preferring main.
if [[ -n "$(rules_at "$PREF_OVERRIDE")" ]]; then
    STATE="backup"
elif probe_link "$MAIN_IF" "$MAIN_TABLE" || ! probe_link "$BACKUP_IF" "$BACKUP_TABLE"; then
    STATE="main"
else
    STATE="backup"
    warn "main uplink unreachable at start, starting on backup"
fi

apply_state_rule "$STATE"

info "started: main=$MAIN_IF ($(describe_table "$MAIN_TABLE")), reserve=$BACKUP_IF ($(describe_table "$BACKUP_TABLE")), current=$STATE, probes=${PROBE_HOSTS[*]}, hold-down=${MIN_SWITCH_INTERVAL}s"

while :; do
    # Refresh tables first so a gateway change from DHCP is probed right away.
    ensure_routing

    if probe_link "$MAIN_IF" "$MAIN_TABLE"; then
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
            if (( REQUIRE_BACKUP_HEALTHY )) && ! probe_link "$BACKUP_IF" "$BACKUP_TABLE"; then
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

    (( RUN_ONCE )) && break
    sleep "$CHECK_INTERVAL"
done
