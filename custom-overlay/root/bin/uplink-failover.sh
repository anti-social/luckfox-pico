#!/usr/bin/env bash
#
# uplink-failover.sh — prefer the reserve uplink while the main one is up but
# not reaching the Internet, based on ICMP reachability of probe hosts.
#
# How it works:
#   * /etc/udhcpc/uplink.script puts each uplink's DHCP default route into its
#     own routing table and installs the base rules:
#       1000             lookup main suppress_prefixlength 0
#       <main pref>      lookup <main table>       (e.g. 1020 -> 101)
#       <backup pref>    lookup <backup table>     (e.g. 1030 -> 102)
#     That alone fails over when the main uplink loses its lease. It also
#     publishes each uplink's table and gateway in STATE_DIR/<iface>, which is
#     where this script learns the tables from.
#   * This script covers a main uplink that has a lease but no connectivity:
#     failover adds "pref OVERRIDE_PREF lookup <backup table>", which sits above
#     the main uplink's rule; failback removes it. Each is one atomic change,
#     and no route is ever added or deleted here.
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
# Must run as root (it changes policy rules and pings from a fixed iface).
# The failover rule is left in place on exit, so a restart resumes on
# whichever uplink was active; stopping the service does not change routing.

set -uo pipefail

##############################################################################
# Configuration — override in the config file, not here.
##############################################################################

# Uplink interfaces.
MAIN_IF="eth0"
BACKUP_IF="eth1"

# Where /etc/udhcpc/uplink.script publishes each uplink's TABLE/PREF/GATEWAY.
STATE_DIR="/var/run/uplink"

# Routing tables, only needed for uplinks not managed by uplink.script
# (empty = read TABLE from STATE_DIR/<iface>).
MAIN_TABLE=""
BACKUP_TABLE=""

# Preference of the failover rule. Must be lower (higher priority) than the
# main uplink's uplink-pref and higher than 1000.
OVERRIDE_PREF=1010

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
        -h|--help)    sed -n '2,32p' "$0"; exit 0 ;;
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

if ! [[ "$MAIN_TABLE" =~ ^[0-9]*$ && "$BACKUP_TABLE" =~ ^[0-9]*$ &&
        "$OVERRIDE_PREF" =~ ^[0-9]+$ ]] ||
   (( OVERRIDE_PREF <= 1000 || OVERRIDE_PREF >= 32766 )); then
    err "MAIN_TABLE/BACKUP_TABLE must be empty or numbers, and 1000 < OVERRIDE_PREF < 32766"
    exit 1
fi

##############################################################################
# Uplink state
##############################################################################

# state_get <iface> <KEY> -> value from STATE_DIR/<iface>, empty if missing.
state_get() {
    local key val
    [[ -r "$STATE_DIR/$1" ]] || return 0
    while IFS='=' read -r key val; do
        [[ "$key" == "$2" ]] && { echo "$val"; return 0; }
    done < "$STATE_DIR/$1"
}

# Tables currently in use, refreshed every round.
M_TABLE=""
B_TABLE=""

refresh_tables() {
    local m b
    m=${MAIN_TABLE:-$(state_get "$MAIN_IF" TABLE)}
    b=${BACKUP_TABLE:-$(state_get "$BACKUP_IF" TABLE)}
    [[ "$m" =~ ^[0-9]+$ ]] || m=""
    [[ "$b" =~ ^[0-9]+$ ]] || b=""
    if [[ -n "$m" && "$m" == "$b" ]]; then
        err "$MAIN_IF and $BACKUP_IF both use table $m"
        b=""
    fi
    [[ "$m" != "$M_TABLE" ]] && info "main uplink $MAIN_IF: table ${m:-unknown}"
    [[ "$b" != "$B_TABLE" ]] && info "reserve uplink $BACKUP_IF: table ${b:-unknown}"
    M_TABLE="$m"
    B_TABLE="$b"
}

##############################################################################
# Routing helpers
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

# Default route of <table> as "default [via <gw>] dev <iface>", empty if none.
table_route() {
    [[ -n "$1" ]] || return 0
    ip -4 route show table "$1" 2>/dev/null |
        awk '$1 == "default" {
                 out = "default"
                 for (i = 2; i < NF; i++)
                     if ($i == "via" || $i == "dev") out = out " " $i " " $(i + 1)
                 print out; exit
             }'
}

describe_uplink() {
    local table="$1" r
    [[ -n "$table" ]] || { echo "table unknown"; return; }
    r=$(table_route "$table")
    echo "table $table, ${r:-no route}"
}

# Rules at <pref>, without the "<pref>:" prefix, one per line.
rules_at() {
    ip -4 rule show | awk -v p="$1:" '$1 == p {$1 = ""; sub(/^ +/, ""); sub(/ +$/, ""); print}'
}

# Preference of the base rule looking up <table> (not the failover rule),
# empty if there is none.
table_pref() {
    [[ -n "$1" ]] || return 0
    ip -4 rule show | awk -v t="$1" -v skip="$OVERRIDE_PREF:" '
        $1 != skip { for (i = 2; i < NF; i++) if ($i == "lookup" && $(i + 1) == t) { sub(/:$/, "", $1); print $1; exit } }'
}

# Add or remove the failover rule for <state> ("main" or "backup").
apply_state_rule() {
    local out have
    have=$(rules_at "$OVERRIDE_PREF")
    if [[ "$1" == "backup" ]]; then
        if [[ -z "$B_TABLE" ]]; then
            # Keep whatever rule is there until the reserve table is known.
            [[ -n "$have" ]] && return 0
            err "reserve uplink table unknown, cannot fail over"
            return 1
        fi
        [[ "$have" == "from all lookup $B_TABLE" ]] && return 0
        if (( ! DRY_RUN )); then
            while ip -4 rule del pref "$OVERRIDE_PREF" 2>/dev/null; do :; done
        fi
        out=$(run ip -4 rule add pref "$OVERRIDE_PREF" lookup "$B_TABLE" 2>&1) || {
            err "failed to add rule pref $OVERRIDE_PREF lookup $B_TABLE: $out"
            return 1
        }
    else
        [[ -z "$have" ]] && return 0
        if (( DRY_RUN )); then
            info "[dry-run] ip -4 rule del pref $OVERRIDE_PREF"
            return 0
        fi
        while [[ -n "$(rules_at "$OVERRIDE_PREF")" ]]; do
            out=$(ip -4 rule del pref "$OVERRIDE_PREF" 2>&1) || {
                err "failed to delete rule pref $OVERRIDE_PREF: $out"
                return 1
            }
        done
    fi
    return 0
}

# Warn (once per change) when the udhcpc script's rules do not look right.
CHECK_LAST=""
check_base_rules() {
    local main_pref backup_pref msg=""
    main_pref=$(table_pref "$M_TABLE")
    backup_pref=$(table_pref "$B_TABLE")

    if [[ -z "$M_TABLE" ]]; then
        msg="routing table of main uplink $MAIN_IF unknown (no $STATE_DIR/$MAIN_IF)"
    elif [[ -z "$B_TABLE" ]]; then
        msg="routing table of reserve uplink $BACKUP_IF unknown (no $STATE_DIR/$BACKUP_IF)"
    elif [[ -z "$(rules_at 1000)" ]]; then
        msg="no 'lookup main suppress_prefixlength 0' rule at pref 1000"
    elif [[ -z "$main_pref" ]]; then
        msg="no rule for main uplink table $M_TABLE"
    elif [[ -z "$backup_pref" ]]; then
        msg="no rule for reserve uplink table $B_TABLE"
    elif (( main_pref <= OVERRIDE_PREF )); then
        msg="main uplink rule pref $main_pref is not above OVERRIDE_PREF $OVERRIDE_PREF, failover would have no effect"
    fi
    [[ "$msg" == "$CHECK_LAST" ]] && return 0
    CHECK_LAST="$msg"
    if [[ -n "$msg" ]]; then
        warn "$msg; are the uplinks configured with /etc/udhcpc/uplink.script?"
    else
        info "base rules ok: main table $M_TABLE at pref $main_pref, reserve table $B_TABLE at pref $backup_pref"
    fi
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
    [[ -n "$(table_route "$table")" ]] || { debug "$ifn: no default route (${table:-table unknown})"; return 1; }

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
        ifn="$MAIN_IF"; table="$M_TABLE"
    else
        ifn="$BACKUP_IF"; table="$B_TABLE"
    fi

    apply_state_rule "$target" || return 1

    STATE="$target"
    LAST_SWITCH=$(date +%s)
    FAIL_COUNT=0
    OK_COUNT=0

    flush_conntrack
    info "switched to ${target} uplink $ifn ($(describe_uplink "$table"))"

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
    info "stopping on ${STATE:-unknown} uplink, failover rule left in place"
    exit 0
}
trap cleanup INT TERM

refresh_tables

# Resume the state left by a previous run; otherwise start on main.
if [[ -n "$(rules_at "$OVERRIDE_PREF")" ]]; then
    STATE="backup"
else
    STATE="main"
fi
apply_state_rule "$STATE"
check_base_rules

info "started: main=$MAIN_IF ($(describe_uplink "$M_TABLE")), reserve=$BACKUP_IF ($(describe_uplink "$B_TABLE")), current=$STATE, probes=${PROBE_HOSTS[*]}, hold-down=${MIN_SWITCH_INTERVAL}s"

while :; do
    refresh_tables

    if probe_link "$MAIN_IF" "$M_TABLE"; then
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
            if (( REQUIRE_BACKUP_HEALTHY )) && ! probe_link "$BACKUP_IF" "$B_TABLE"; then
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

    # Re-assert the failover rule in case it was removed behind our back,
    # and report missing base rules (e.g. after 'ip rule flush').
    apply_state_rule "$STATE"
    check_base_rules

    (( RUN_ONCE )) && break
    sleep "$CHECK_INTERVAL"
done
