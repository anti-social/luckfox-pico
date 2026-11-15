#!/usr/bin/env bash
#
# uplink-failover.sh — move default traffic off an uplink that is up but not
# reaching the Internet, onto the next working one, based on ICMP probes.
#
# How it works:
#   * /etc/udhcpc/uplink.script puts each uplink's DHCP default route into its
#     own routing table and installs the base rules:
#       1000             lookup main suppress_prefixlength 0
#       <uplink-pref>    lookup <uplink-table>     (one per uplink)
#     The uplink with the lowest preference that has a route carries the
#     traffic, so a lost lease already falls through to the next uplink.
#   * Each uplink is described by STATE_DIR/<iface> (written by uplink.script;
#     a static or PPP uplink can write it from a post-up hook):
#       NAME=<uplink name, defaults to the interface name>
#       TABLE=<routing table>
#       PREF=<rule preference, lower = preferred>
#       GATEWAY=<gateway, empty without a lease>
#     Uplinks are ranked by PREF; the first one is the main uplink.
#   * This script covers an uplink that has a route but no connectivity: it
#     adds "pref OVERRIDE_PREF lookup <table>" for the best working uplink,
#     which sits above all uplink rules, and removes it again once the main
#     uplink works. Each switch is one atomic rule change; no route is ever
#     added or deleted here.
#   * Probes are sent with 'ping -I <iface>' (SO_BINDTODEVICE). The kernel then
#     skips routes via any other interface during lookup, so each probe leaves
#     through the link being tested, whichever uplink is currently preferred.
#     Every round probes the active uplink and all better-ranked ones; worse
#     ones are probed only when looking for a failover target.
#   * The active uplink must fail FAIL_THRESHOLD checks in a row before
#     failover; a better-ranked one must succeed OK_THRESHOLD checks in a row
#     before failback to it.
#   * Any switch is additionally rate-limited by MIN_SWITCH_INTERVAL, so no
#     more than one route change per that many seconds.
#   * The name of the active uplink is kept in ACTIVE_FILE (one line).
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

# Uplinks to manage, by name or interface. Empty = every uplink that has a
# state file. Their order does not matter: uplinks are ranked by PREF.
UPLINKS=()

# Where /etc/udhcpc/uplink.script publishes each uplink's
# NAME/TABLE/PREF/GATEWAY.
STATE_DIR="/var/run/uplink"

# File holding the name of the active uplink. Must not be inside STATE_DIR.
ACTIVE_FILE="/var/run/uplink-active"

# Preference of the failover rule. Must be higher than 1000 and lower (higher
# priority) than every uplink-pref.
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

# Only fail over to an uplink that answers the probes itself.
# 0 = fail over blindly to the next uplink (if the backups block ICMP).
REQUIRE_BACKUP_HEALTHY=1

# Drop conntrack entries after a switch so existing NAT sessions are not
# pinned to the dead uplink. Silently skipped if conntrack(8) is absent.
FLUSH_CONNTRACK=1

# Optional command run after every switch. Receives "main" (the best-ranked
# uplink became active) or "backup" as $1, the active interface as $2 and
# the active uplink's name as $3.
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
        -h|--help)    sed -n '2,43p' "$0"; exit 0 ;;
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

# Log <message> only when it differs from the last one logged under <key>.
declare -A ONCE_LAST=()
once() {
    local key="$1" level="$2" msg="$3"
    [[ "${ONCE_LAST[$key]-}" == "$msg" ]] && return 0
    ONCE_LAST[$key]="$msg"
    [[ -n "$msg" ]] && "$level" "$msg"
    return 0
}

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

if [[ ${#PROBE_HOSTS[@]} -eq 0 ]]; then
    err "PROBE_HOSTS is empty"
    exit 1
fi

if ! [[ "$OVERRIDE_PREF" =~ ^[0-9]+$ ]] || (( OVERRIDE_PREF <= 1000 || OVERRIDE_PREF >= 32766 )); then
    err "OVERRIDE_PREF must be a number, 1000 < OVERRIDE_PREF < 32766"
    exit 1
fi

if [[ -z "$ACTIVE_FILE" || "$ACTIVE_FILE" == "${STATE_DIR%/}/"* ]]; then
    err "ACTIVE_FILE must be set and outside STATE_DIR"
    exit 1
fi

##############################################################################
# Uplinks
##############################################################################

# Ranked uplinks, refreshed every round: parallel arrays, best first.
U_IF=()
U_NAME=()
U_TABLE=()
U_PREF=()

# state_get <iface> <KEY> -> value from STATE_DIR/<iface>, empty if missing.
state_get() {
    local key val
    [[ -r "$STATE_DIR/$1" ]] || return 0
    while IFS='=' read -r key val; do
        [[ "$key" == "$2" ]] && { echo "$val"; return 0; }
    done < "$STATE_DIR/$1"
}

# wanted <iface> <name> -> 0 if UPLINKS is empty or lists either of them
wanted() {
    local u
    (( ${#UPLINKS[@]} )) || return 0
    for u in "${UPLINKS[@]}"; do
        [[ "$u" == "$1" || "$u" == "$2" ]] && return 0
    done
    return 1
}

load_uplinks() {
    local -a lines=()
    local f ifn name table pref seen_tables=" " seen_names=" " u found

    for f in "$STATE_DIR"/*; do
        [[ -f "$f" && "$f" != *.tmp ]] || continue
        ifn="${f##*/}"
        name=$(state_get "$ifn" NAME)
        name="${name:-$ifn}"
        wanted "$ifn" "$name" || continue
        table=$(state_get "$ifn" TABLE)
        pref=$(state_get "$ifn" PREF)
        if ! [[ "$table" =~ ^[0-9]+$ && "$pref" =~ ^[0-9]+$ ]]; then
            once "state:$ifn" warn "uplink $ifn: no valid TABLE/PREF in $f, ignored for now"
            continue
        fi
        if ! [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]]; then
            once "state:$ifn" warn "uplink $ifn: invalid NAME '$name' in $f, using '$ifn'"
            name="$ifn"
        else
            once "state:$ifn" info ""
        fi
        lines+=("$pref $table $ifn $name")
    done

    for u in "${UPLINKS[@]}"; do
        found=0
        for f in "${lines[@]}"; do
            read -r _ _ ifn name <<< "$f"
            [[ "$u" == "$ifn" || "$u" == "$name" ]] && { found=1; break; }
        done
        (( found )) && once "missing:$u" info "" ||
            once "missing:$u" warn "uplink $u from UPLINKS has no state in $STATE_DIR yet"
    done

    U_IF=(); U_NAME=(); U_TABLE=(); U_PREF=()
    while read -r pref table ifn name; do
        [[ -n "$ifn" ]] || continue
        if [[ "$seen_tables" == *" $table "* ]]; then
            once "dup:$ifn" err "uplink $name ($ifn): table $table already used by another uplink, ignored"
            continue
        fi
        if [[ "$seen_names" == *" $name "* ]]; then
            once "dup:$ifn" err "uplink $ifn: name $name already used by another uplink, ignored"
            continue
        fi
        once "dup:$ifn" info ""
        seen_tables+="$table "
        seen_names+="$name "
        U_IF+=("$ifn"); U_NAME+=("$name"); U_TABLE+=("$table"); U_PREF+=("$pref")
    done < <(printf '%s\n' "${lines[@]}" | sort -s -n -k1,1)

    local desc="" i
    for i in "${!U_IF[@]}"; do
        desc+="${desc:+, }${U_NAME[i]} (${U_IF[i]}, pref ${U_PREF[i]}, table ${U_TABLE[i]})"
    done
    once uplinks info "uplinks by rank: ${desc:-none}"
}

# Name of the uplink on <iface>, the interface name if it is not known.
name_of() {
    local i
    for i in "${!U_IF[@]}"; do
        [[ "${U_IF[i]}" == "$1" ]] && { echo "${U_NAME[i]}"; return 0; }
    done
    echo "$1"
}

# Index of <iface> in the ranked list, empty if not present.
uplink_index() {
    local i
    for i in "${!U_IF[@]}"; do
        [[ "${U_IF[i]}" == "$1" ]] && { echo "$i"; return 0; }
    done
}

# Index of the uplink using <table>, empty if none.
table_index() {
    local i
    for i in "${!U_TABLE[@]}"; do
        [[ "${U_TABLE[i]}" == "$1" ]] && { echo "$i"; return 0; }
    done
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
    local i="$1" r
    r=$(table_route "${U_TABLE[i]}")
    echo "${U_NAME[i]} (${U_IF[i]}, table ${U_TABLE[i]}, ${r:-no route})"
}

# Publish the active uplink's name in ACTIVE_FILE when it changes.
write_active() {
    local name="" have=""
    [[ -n "$ACTIVE" ]] && name=$(name_of "$ACTIVE")
    [[ -r "$ACTIVE_FILE" ]] && read -r have < "$ACTIVE_FILE"
    [[ "$have" == "$name" && -e "$ACTIVE_FILE" ]] && return 0
    if (( DRY_RUN )); then
        info "[dry-run] write '$name' to $ACTIVE_FILE"
        return 0
    fi
    mkdir -p "$(dirname "$ACTIVE_FILE")" &&
        printf '%s\n' "$name" > "$ACTIVE_FILE.tmp" &&
        mv -f "$ACTIVE_FILE.tmp" "$ACTIVE_FILE" ||
        err "failed to write $ACTIVE_FILE"
}

# Rules at <pref>, without the "<pref>:" prefix, one per line.
rules_at() {
    ip -4 rule show | awk -v p="$1:" '$1 == p {$1 = ""; sub(/^ +/, ""); sub(/ +$/, ""); print}'
}

# Table looked up by the failover rule, empty if there is none.
override_table() {
    rules_at "$OVERRIDE_PREF" | awk '{ for (i = 1; i < NF; i++) if ($i == "lookup") { print $(i + 1); exit } }'
}

# Make the failover rule match ACTIVE: absent for the best-ranked uplink,
# "lookup <table>" for any other.
apply_override() {
    local idx out have want=""
    idx=$(uplink_index "$ACTIVE")
    if [[ -z "$idx" ]]; then
        # Active uplink vanished from the list: leave routing alone until
        # the main loop picks another one.
        return 0
    fi
    (( idx > 0 )) && want="from all lookup ${U_TABLE[idx]}"
    have=$(rules_at "$OVERRIDE_PREF")
    [[ "$have" == "$want" ]] && return 0

    if (( DRY_RUN )); then
        [[ -n "$have" ]] && info "[dry-run] ip -4 rule del pref $OVERRIDE_PREF"
        [[ -n "$want" ]] && info "[dry-run] ip -4 rule add pref $OVERRIDE_PREF lookup ${U_TABLE[idx]}"
        return 0
    fi
    if [[ -n "$want" ]]; then
        # Add the new rule before removing the old one, so there is no
        # window without an override.
        out=$(ip -4 rule add pref "$OVERRIDE_PREF" lookup "${U_TABLE[idx]}" 2>&1) || {
            err "failed to add rule pref $OVERRIDE_PREF lookup ${U_TABLE[idx]}: $out"
            return 1
        }
    fi
    while [[ "$(rules_at "$OVERRIDE_PREF")" != "$want" ]]; do
        # 'ip rule del pref N' removes the first rule at N; the newest one
        # added sits after the old ones, so stale rules go first.
        out=$(ip -4 rule del pref "$OVERRIDE_PREF" 2>&1) || {
            err "failed to delete rule pref $OVERRIDE_PREF: $out"
            return 1
        }
    done
    return 0
}

# Warn (once per change) when the base rules do not look right.
check_base_rules() {
    local i msg="" have
    if (( ${#U_IF[@]} == 0 )); then
        msg="no uplinks with state in $STATE_DIR"
    elif [[ -z "$(rules_at 1000)" ]]; then
        msg="no 'lookup main suppress_prefixlength 0' rule at pref 1000"
    elif (( U_PREF[0] <= OVERRIDE_PREF )); then
        msg="uplink ${U_NAME[0]} pref ${U_PREF[0]} is not above OVERRIDE_PREF $OVERRIDE_PREF, failover would have no effect"
    else
        for i in "${!U_IF[@]}"; do
            have=$(rules_at "${U_PREF[i]}")
            if [[ "$have" != "from all lookup ${U_TABLE[i]}" ]]; then
                msg="uplink ${U_NAME[i]}: expected 'lookup ${U_TABLE[i]}' at pref ${U_PREF[i]}, found '${have:-nothing}'"
                break
            fi
        done
    fi
    if [[ -n "$msg" ]]; then
        once base warn "$msg; are the uplinks configured with /etc/udhcpc/uplink.script?"
    else
        once base info "base rules ok"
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

# probe_uplink <index> -> 0 if the uplink reaches the probe hosts
probe_uplink() {
    local ifn="${U_IF[$1]}" table="${U_TABLE[$1]}" host ok=0 bad=0

    link_is_up "$ifn" || { debug "$ifn is down (operstate)"; return 1; }
    # Without a route the kernel would treat every probe host as on-link.
    [[ -n "$(table_route "$table")" ]] || { debug "$ifn: no route in table $table"; return 1; }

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

ACTIVE=""               # interface currently carrying default traffic
LAST_SWITCH=0
declare -A FAILS=()     # consecutive failed checks, per interface
declare -A OKS=()       # consecutive good checks, per interface

# Probe uplink <index> and update its counters; returns the probe result.
check_uplink() {
    local ifn="${U_IF[$1]}"
    if probe_uplink "$1"; then
        FAILS[$ifn]=0
        OKS[$ifn]=$(( ${OKS[$ifn]:-0} + 1 ))
        return 0
    fi
    OKS[$ifn]=0
    FAILS[$ifn]=$(( ${FAILS[$ifn]:-0} + 1 ))
    return 1
}

switch_to() {
    local idx="$1" ifn="${U_IF[$1]}" prev="$ACTIVE" prev_name role
    prev_name=$(name_of "$prev")
    ACTIVE="$ifn"
    apply_override || { ACTIVE="$prev"; return 1; }
    write_active

    LAST_SWITCH=$(date +%s)
    FAILS=(); OKS=()

    flush_conntrack
    (( idx == 0 )) && role=main || role=backup
    info "switched from ${prev_name:-none} to $role uplink $(describe_uplink "$idx")"

    if [[ -n "$ON_SWITCH" ]]; then
        run "$ON_SWITCH" "$role" "$ifn" "${U_NAME[idx]}" ||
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

# One round of checks and, if needed, a switch.
step() {
    local active_idx i n=${#U_IF[@]}
    (( n )) || return 0

    active_idx=$(uplink_index "$ACTIVE")
    if [[ -z "$active_idx" ]]; then
        info "active uplink ${ACTIVE:-none} is gone, starting over from ${U_NAME[0]}"
        ACTIVE="${U_IF[0]}"
        active_idx=0
        FAILS=(); OKS=()
    fi

    # Failback: the best-ranked uplink above the active one that has been
    # healthy for OK_THRESHOLD checks in a row.
    for (( i = 0; i < active_idx; i++ )); do
        if check_uplink "$i"; then
            info "uplink ${U_NAME[i]} answers (${OKS[${U_IF[i]}]}/$OK_THRESHOLD)"
        fi
    done
    for (( i = 0; i < active_idx; i++ )); do
        if (( ${OKS[${U_IF[i]}]:-0} >= OK_THRESHOLD )) && switch_allowed; then
            switch_to "$i"
            return 0
        fi
    done

    # Failover: the active uplink failed FAIL_THRESHOLD checks in a row.
    if check_uplink "$active_idx"; then
        return 0
    fi
    warn "uplink ${U_NAME[active_idx]} check failed (${FAILS[$ACTIVE]}/$FAIL_THRESHOLD)"
    (( ${FAILS[$ACTIVE]} >= FAIL_THRESHOLD )) && switch_allowed || return 0

    for (( i = active_idx + 1; i < n; i++ )); do
        if (( ! REQUIRE_BACKUP_HEALTHY )) || probe_uplink "$i"; then
            switch_to "$i"
            return 0
        fi
        warn "uplink ${U_NAME[i]} is unreachable too"
    done
    warn "no working uplink below ${U_NAME[active_idx]}, staying on it"
}

##############################################################################
# Main loop
##############################################################################

cleanup() {
    info "stopping on uplink $(name_of "${ACTIVE:-none}"), failover rule left in place"
    exit 0
}
trap cleanup INT TERM

load_uplinks

# Resume the uplink chosen by a previous run; otherwise start on the best.
idx=$(table_index "$(override_table)")
if [[ -n "$idx" ]]; then
    ACTIVE="${U_IF[idx]}"
elif (( ${#U_IF[@]} )); then
    ACTIVE="${U_IF[0]}"
fi
apply_override
write_active
check_base_rules

info "started: active=$(name_of "${ACTIVE:-none}"), probes=${PROBE_HOSTS[*]}, hold-down=${MIN_SWITCH_INTERVAL}s"

while :; do
    load_uplinks
    step
    # Re-assert the failover rule and the active file in case they were
    # changed behind our back, and report missing base rules (e.g. after
    # 'ip rule flush').
    apply_override
    write_active
    check_base_rules

    (( RUN_ONCE )) && break
    sleep "$CHECK_INTERVAL"
done
