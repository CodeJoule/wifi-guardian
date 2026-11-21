#!/bin/bash
# Auto-reconnects Wi-Fi to the strongest known access point when disconnected,
# and warns / hops when the current connection's signal is weak.
# No sudo required — uses `system_profiler SPAirPortDataType` for scan data
# (the `airport` binary is gone on modern macOS) and `networksetup` to join.

set -uo pipefail

IFACE="${WIFI_GUARDIAN_IFACE:-en0}"
FAST_INTERVAL="${WIFI_GUARDIAN_FAST_INTERVAL:-15}"   # poll cadence while disconnected/unsettled
SLOW_INTERVAL="${WIFI_GUARDIAN_SLOW_INTERVAL:-60}"   # poll cadence once solidly connected — saves battery
WEAK_DBM="${WIFI_GUARDIAN_WEAK_DBM:--75}"      # at/below this = "weak"
MIN_JOIN_DBM="${WIFI_GUARDIAN_MIN_JOIN_DBM:--78}"  # don't even attempt joins weaker than this — realistically out of range, just wastes radio power on a doomed handshake
HOP_MARGIN_DBM=10                              # only hop if candidate beats current by this much
COOLDOWN_SECS="${WIFI_GUARDIAN_COOLDOWN_SECS:-120}"  # skip a network this long after it fails to join
# Blind joins (below) sweep the whole preferred list, so a failure there says
# much less than a failure on a network we actually saw in a scan — most of
# the list is simply somewhere else entirely. Back those off far harder, or
# the sweep just runs back-to-back forever burning radio power.
BLIND_COOLDOWN_SECS="${WIFI_GUARDIAN_BLIND_COOLDOWN_SECS:-600}"
# `networksetup` distinguishes "I tried to associate and it failed" from
# "that SSID isn't on the air at all" ("Could not find network X"). The second
# is not a failure worth a long backoff — it is just a network that is
# somewhere else, and re-probing it costs one cheap scan. Treating the two
# alike is what put every known SSID into a 10-minute lockout at once.
NOTFOUND_COOLDOWN_SECS="${WIFI_GUARDIAN_NOTFOUND_COOLDOWN_SECS:-300}"
# A personal hotspot that is "not found" is the one case where the SSID is
# very likely to be right here and simply not broadcasting yet: an iPhone
# drops its AP when no client is attached and only brings it back when the
# phone is woken or Instant Hotspot pokes it. That network deserves a fast
# retry, not a backoff — retrying is precisely how we catch the phone the
# moment it starts advertising again.
HOTSPOT_NOTFOUND_COOLDOWN_SECS="${WIFI_GUARDIAN_HOTSPOT_NOTFOUND_COOLDOWN_SECS:-60}"
# `networksetup -setairportnetwork` has no timeout of its own and will sit on a
# doomed association attempt for as long as the Wi-Fi stack lets it — attempts
# blocking for 15-17 MINUTES against out-of-range SSIDs have been observed in
# the wild. Nothing here is async, so one such hang freezes the whole daemon:
# it cannot notice a dropped link, cannot retry, cannot do anything until the
# call returns. A join that is going to succeed completes in ~11s, so anything
# past this cap is a hang, not a slow success.
JOIN_TIMEOUT_SECS="${WIFI_GUARDIAN_JOIN_TIMEOUT_SECS:-45}"
# How long to keep watching for the link to come up AFTER networksetup returns.
# It returns before the association has settled, and a personal hotspot has to
# spin its AP up first: joins that genuinely succeeded have been observed
# taking more than 20 seconds to show a live link. The old fixed 3-second
# check raced that, recorded real successes as failures, and then cooled down
# the one network that was actually working.
VERIFY_TIMEOUT_SECS="${WIFI_GUARDIAN_VERIFY_TIMEOUT_SECS:-30}"
# Upper bound on how long one blind sweep may spend on non-hotspot networks
# before handing the hotspot tier its turn. Personal hotspots are deliberately
# tried last (it saves the phone's battery), but "last" still has to mean
# "within a few minutes". Unbounded, a long preferred list of out-of-range APs
# starves the one network that is actually reachable — which is exactly how
# this Mac spent a night disconnected with the hotspot sitting in range.
SWEEP_BUDGET_SECS="${WIFI_GUARDIAN_SWEEP_BUDGET_SECS:-180}"
# Backoff must never turn into a lockout. If this many full cycles go by with
# every known network either failing or cooling down, the cooldowns have
# stopped protecting anything and have become the reason we are still offline
# — so drop them and let everything be retried.
COOLDOWN_RESET_CYCLES="${WIFI_GUARDIAN_COOLDOWN_RESET_CYCLES:-3}"
LOG="${WIFI_GUARDIAN_LOG:-$HOME/.local/var/log/wifi-guardian.log}"
COOLDOWN_FILE="${WIFI_GUARDIAN_COOLDOWN_FILE:-$HOME/.local/var/log/wifi-guardian-cooldown.tsv}"
# Remembers the last network we actually got onto. Used to decide whether the
# hotspot tier should be swept first — see the blind-sweep block below.
LAST_SUCCESS_FILE="${WIFI_GUARDIAN_LAST_SUCCESS_FILE:-$HOME/.local/var/log/wifi-guardian-last-success}"
# Case-insensitive extended-regex match for SSIDs that are personal
# hotspots — kept as last-resort fallback so real Wi-Fi is always preferred
# (saves the phone's battery). Override with WIFI_GUARDIAN_HOTSPOT_PATTERN.
HOTSPOT_PATTERN="${WIFI_GUARDIAN_HOTSPOT_PATTERN:-iPhone|Hotspot}"
# Whether to leave dormant personal hotspots to macOS. A hotspot that is
# missing from the scan is not out of range, it is ASLEEP: an iPhone tears its
# AP down once no client is attached, and the only thing that can wake it is
# Instant Hotspot's BLE poke — which macOS exposes through no CLI, no public
# framework call, nothing this script can reach. `networksetup` is
# scan-then-join, so against a sleeping hotspot it can only ever return "Could
# not find network"; that is not a retry problem, there is nothing on the air
# to retry against. macOS itself CAN wake it, via the AutoHotspotMode
# preference. "auto" (the default) reads that preference and stands down
# whenever the OS is already set to Automatic, rather than duplicating a job
# we are strictly worse at. "always"/"never" force the decision.
DEFER_HOTSPOT="${WIFI_GUARDIAN_DEFER_HOTSPOT:-auto}"

# Fixed system paths, not PATH-dependent — launchd's default environment is
# minimal, and these three are the ones the whole script hinges on.
# Overridable only so the test harness can substitute stubs; every override
# defaults to the absolute system path, so real runs stay PATH-independent.
NETWORKSETUP="${WIFI_GUARDIAN_NETWORKSETUP:-/usr/sbin/networksetup}"
SYSTEM_PROFILER="${WIFI_GUARDIAN_SYSTEM_PROFILER:-/usr/sbin/system_profiler}"
IPCONFIG="${WIFI_GUARDIAN_IPCONFIG:-/usr/sbin/ipconfig}"
DEFAULTS="${WIFI_GUARDIAN_DEFAULTS:-/usr/bin/defaults}"
AIRPORT_PREFS="${WIFI_GUARDIAN_AIRPORT_PREFS:-/Library/Preferences/SystemConfiguration/com.apple.airport.preferences}"

mkdir -p "$(dirname "$LOG")"
# Carry still-valid cooldowns across restarts rather than truncating. launchd
# runs this with KeepAlive, and the process does get killed (SIGKILL on system
# events, among others); wiping backoff state on every respawn meant a restart
# loop re-attacked the same dead networks from the top of the list forever.
# Only expired rows are dropped.
if [[ -f "$COOLDOWN_FILE" ]]; then
    _now="$(date +%s)"
    _pruned="$(mktemp)"
    awk -F'\t' -v now="$_now" 'NF==2 && $2+0 > now' "$COOLDOWN_FILE" > "$_pruned" 2>/dev/null
    mv "$_pruned" "$COOLDOWN_FILE"
    unset _now _pruned
else
    : > "$COOLDOWN_FILE"
fi

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$LOG"
}

# Runs "$@", killing it if it exceeds $1 seconds. macOS ships no `timeout(1)`
# (that is GNU coreutils, which is deliberately not a dependency here), so the
# watchdog is a plain background subshell. Returns the command's own exit
# status, or 124 if it had to be killed — same convention as GNU timeout, so
# callers can tell "failed" from "hung" and treat them differently.
run_with_timeout() {
    local secs="$1"; shift
    local cmd_pid watchdog_pid rc marker

    # A marker file, not the watchdog's liveness, decides whether we timed out.
    # The watchdog stays alive between its TERM and its KILL, so probing it
    # would misreport a TERM-killed command (rc 143) as an ordinary failure.
    marker="$(mktemp)"

    "$@" &
    cmd_pid=$!

    ( sleep "$secs"
      kill -0 "$cmd_pid" 2>/dev/null || exit 0
      printf 'fired' > "$marker"
      # TERM first so the tool can unwind; KILL only if it ignores that.
      kill -TERM "$cmd_pid" 2>/dev/null
      sleep 3
      kill -KILL "$cmd_pid" 2>/dev/null ) >/dev/null 2>&1 &
    watchdog_pid=$!

    wait "$cmd_pid" 2>/dev/null
    rc=$?

    # Command is done either way; retire the watchdog before it can fire late.
    kill -TERM "$watchdog_pid" 2>/dev/null
    wait "$watchdog_pid" 2>/dev/null

    if [[ -s "$marker" ]]; then
        rm -f "$marker"
        return 124
    fi
    rm -f "$marker"
    return "$rc"
}

is_hotspot() {
    printf '%s' "$1" | grep -qiE "$HOTSPOT_PATTERN"
}

# macOS's own auto-join-hotspot setting. "Automatic" means the OS will wake a
# dormant Personal Hotspot over Instant Hotspot without being asked. Readable
# without sudo; prints nothing if the key is absent (older/reset systems).
auto_hotspot_mode() {
    "$DEFAULTS" read "$AIRPORT_PREFS" AutoHotspotMode 2>/dev/null
}

# True when the blind hotspot tier should be left to macOS. See DEFER_HOTSPOT.
# Note this governs the BLIND tier only: a hotspot that shows up in a scan is
# awake and advertising, and joining that is an ordinary join we can do
# perfectly well — it is the invisible ones we cannot touch.
should_defer_hotspot() {
    case "$DEFER_HOTSPOT" in
        always|1|true|yes) return 0 ;;
        never|0|false|no)  return 1 ;;
    esac
    [[ "$(auto_hotspot_mode)" == "Automatic" ]]
}

# Prints "SSID\tdBm" for every known-preferred network currently visible,
# one line per SSID (best/strongest reading if seen on multiple bands),
# plus a line "__CURRENT__\tSSID\tdBm" for the currently associated network.
#
# NOTE: macOS populates these scan results from the interface's association
# state, so while disassociated "Other Local Wi-Fi Networks" is routinely
# empty even with known APs in the room. That is exactly the moment we need
# candidates, which is why an empty result here is normal rather than fatal —
# see the blind-join fallback in the main loop.
scan() {
    local sp
    sp="$("$SYSTEM_PROFILER" SPAirPortDataType 2>/dev/null)"

    export KNOWN_LIST
    KNOWN_LIST="$(preferred_networks)"

    # Passed via ENVIRON, not -v: macOS's awk (nawk, not gawk) chokes on -v
    # values containing literal newlines.
    echo "$sp" | awk '
        BEGIN {
            n = split(ENVIRON["KNOWN_LIST"], arr, "\n")
            for (i = 1; i <= n; i++) {
                ssid = arr[i]
                gsub(/^[ \t]+|[ \t]+$/, "", ssid)
                if (ssid != "") known[ssid] = 1
            }
            section = ""
            ssid = ""
        }
        /^          Current Network Information:$/ { section = "current"; next }
        /^          Other Local Wi-Fi Networks:$/  { section = "other"; next }
        /^          [A-Za-z]/                       { section = "" }  # left the block (next top-level key)
        /^            [^ ].*:$/ {
            line = $0
            sub(/^ +/, "", line)
            sub(/:$/, "", line)
            ssid = line
            next
        }
        /Signal \/ Noise:/ {
            if (ssid == "") next
            dbm = $0
            match(dbm, /-?[0-9]+ dBm/)
            dbm = substr(dbm, RSTART, RLENGTH)
            gsub(/ dBm/, "", dbm)
            if (section == "current") {
                print "__CURRENT__\t" ssid "\t" dbm
            } else if (section == "other" && (ssid in known)) {
                if (!(ssid in best) || dbm+0 > best[ssid]+0) best[ssid] = dbm
            }
        }
        END {
            for (s in best) print s "\t" best[s]
        }
    '
}

# Every network this Mac knows, in macOS's own preferred order (which puts
# most-recently-used first — a good join order on its own).
preferred_networks() {
    "$NETWORKSETUP" -listpreferredwirelessnetworks "$IFACE" 2>/dev/null \
        | tail -n +2 | sed 's/^\t//'
}

# Bash 3.2 (macOS default) has no associative arrays, so cooldowns live in a
# plain TSV file instead: "ssid\tepoch_until".
is_cooling_down() {
    local ssid="$1" now until
    now="$(date +%s)"
    until="$(awk -F'\t' -v s="$ssid" '$1==s{print $2}' "$COOLDOWN_FILE" 2>/dev/null | tail -1)"
    [[ -n "$until" && "$now" -lt "$until" ]]
}

set_cooldown() {
    local ssid="$1" secs="${2:-$COOLDOWN_SECS}" until tmp
    until=$(( $(date +%s) + secs ))
    tmp="$(mktemp)"
    awk -F'\t' -v s="$ssid" '$1!=s' "$COOLDOWN_FILE" 2>/dev/null > "$tmp"
    printf '%s\t%s\n' "$ssid" "$until" >> "$tmp"
    mv "$tmp" "$COOLDOWN_FILE"
}

# Backing off a network we are successfully USING is self-defeating: it means
# that if the link drops we have already disqualified the one AP we know works.
clear_cooldown() {
    local ssid="$1" tmp
    [[ -z "$ssid" ]] && return 0
    tmp="$(mktemp)"
    awk -F'\t' -v s="$ssid" '$1!=s' "$COOLDOWN_FILE" 2>/dev/null > "$tmp"
    mv "$tmp" "$COOLDOWN_FILE"
}

record_last_success() {
    [[ -n "$1" ]] && printf '%s\n' "$1" > "$LAST_SUCCESS_FILE"
}

last_success() {
    cat "$LAST_SUCCESS_FILE" 2>/dev/null
}

# `networksetup -getairportnetwork en0` is unreliable on some Macs — it can
# report "not associated" even while `ipconfig getsummary en0` shows
# LinkStatusActive:TRUE and a working default route/ping. Link state from
# ipconfig is ground truth; it is also cheap, unlike system_profiler.
link_is_up() {
    "$IPCONFIG" getsummary "$IFACE" 2>/dev/null \
        | awk -F' : ' '/LinkStatusActive/{print $2; exit}' \
        | grep -q TRUE
}

# The SSID *name* has to come from system_profiler: as of macOS 27
# `ipconfig getsummary` returns a literal "<redacted>" for the SSID field
# unless the caller holds Location Services authorization, which a plain
# LaunchAgent has no way to obtain. Comparing that placeholder against a real
# SSID never matches, which silently turned every successful join into a
# recorded failure (and a needless cooldown).
sp_current_ssid() {
    "$SYSTEM_PROFILER" SPAirPortDataType 2>/dev/null | awk '
        /^          Current Network Information:$/ { section = "current"; next }
        /^          [A-Za-z]/ { section = "" }
        section == "current" && /^            [^ ].*:$/ {
            line = $0
            sub(/^ +/, "", line)
            sub(/:$/, "", line)
            print line
            exit
        }
    '
}

current_ssid() {
    link_is_up || return 0
    sp_current_ssid
}

# Attempts to join $1 and VERIFIES actual association afterward — networksetup's
# own exit code reports success even when the join fails (e.g. error -3900),
# so trusting it makes the caller think a failed join was a success. The
# converse is also true and matters more: -3900 has repeatedly been printed by
# joins that then succeeded, so the association check, not the exit code or
# the error text, is what decides.
# $2 optionally overrides how long to back this network off on failure.
connect() {
    local ssid="$1" cooldown="${2:-$COOLDOWN_SECS}" outfile join_rc assoc waited notfound_cooldown
    log "Attempting to join known network: $ssid"

    outfile="$(mktemp)"
    run_with_timeout "$JOIN_TIMEOUT_SECS" \
        "$NETWORKSETUP" -setairportnetwork "$IFACE" "$ssid" >"$outfile" 2>&1
    join_rc=$?
    # Indent it and guarantee a trailing newline — networksetup's messages end
    # without one, which used to weld its output onto the next log timestamp.
    if [[ -s "$outfile" ]]; then
        sed 's/^/    networksetup: /' "$outfile" >> "$LOG"
        printf '\n' >> "$LOG"
    fi

    if [[ "$join_rc" -eq 124 ]]; then
        # Out-of-range SSIDs are the usual cause. Back these off on the long
        # blind cooldown regardless of which list we came from: a network that
        # hangs the radio is the most expensive kind of failure to repeat.
        rm -f "$outfile"
        log "Join to '$ssid' timed out after ${JOIN_TIMEOUT_SECS}s (radio never settled). Cooling down for ${BLIND_COOLDOWN_SECS}s."
        set_cooldown "$ssid" "$BLIND_COOLDOWN_SECS"
        return 1
    fi

    # "Could not find network X" means the SSID was never on the air — the
    # radio never even attempted an association. That is a cheap, definitive
    # answer, so skip the verification wait entirely, and back it off gently:
    # nothing about it failed, it simply is not here right now.
    if grep -qi "could not find network" "$outfile"; then
        rm -f "$outfile"
        notfound_cooldown="$NOTFOUND_COOLDOWN_SECS"
        is_hotspot "$ssid" && notfound_cooldown="$HOTSPOT_NOTFOUND_COOLDOWN_SECS"
        log "'$ssid' is not on the air right now. Retrying in ${notfound_cooldown}s."
        set_cooldown "$ssid" "$notfound_cooldown"
        return 1
    fi
    rm -f "$outfile"

    # Watch for the link rather than sampling it once: networksetup returns
    # before the association settles, and a personal hotspot has to bring its
    # AP up first. `link_is_up` is a cheap ipconfig call, so polling it is far
    # better than one badly-timed check.
    waited=0
    while ! link_is_up; do
        [[ "$waited" -ge "$VERIFY_TIMEOUT_SECS" ]] && break
        sleep 2
        waited=$(( waited + 2 ))
    done

    if ! link_is_up; then
        log "Join to '$ssid' did not take (link still down after ${VERIFY_TIMEOUT_SECS}s). Cooling down for ${cooldown}s."
        set_cooldown "$ssid" "$cooldown"
        return 1
    fi

    # The link is up, so we are on SOMETHING — that is a success no matter
    # which SSID it turned out to be. Reporting it as a failure (and cooling
    # down the network we are sitting on) is what let a sweep keep firing
    # joins at dead SSIDs while a perfectly good connection was already live.
    assoc="$(sp_current_ssid)"
    if [[ "$assoc" == "$ssid" ]]; then
        log "Confirmed joined '$ssid' (after ${waited}s)."
    elif [[ -n "$assoc" ]]; then
        log "Asked for '$ssid' but the link came up on '$assoc' — that is a working connection, keeping it."
    else
        log "Link is up after joining '$ssid' but the SSID is unreadable — treating as connected."
        assoc="$ssid"
    fi
    clear_cooldown "$assoc"
    record_last_success "$assoc"
    return 0
}

# When set, the sweep loops abort the moment the link is up. Off only for the
# opt-in live-hop paths, which run *while* connected on purpose.
STOP_WHEN_LINK_UP=1

# True if we should stop sweeping because we already have a connection.
sweep_should_stop() {
    [[ "$STOP_WHEN_LINK_UP" -eq 1 ]] && link_is_up
}

# Tries each "ssid\tdbm" line from stdin in order (skipping cooldowns),
# stops at the first successful join. Returns 0 if something joined.
try_join_list() {
    local ssid dbm
    while IFS=$'\t' read -r ssid dbm; do
        [[ -z "$ssid" ]] && continue
        if sweep_should_stop; then
            log "Link is already up — ending the sweep instead of joining over it."
            return 0
        fi
        if is_cooling_down "$ssid"; then
            log "Skipping '$ssid' (${dbm} dBm) — recently failed, still cooling down."
            continue
        fi
        log "Trying known AP in range: '$ssid' (${dbm} dBm)"
        if connect "$ssid"; then
            return 0
        fi
    done
    return 1
}

# Same, but for bare SSIDs with no scan data behind them. `networksetup
# -setairportnetwork` runs its own scan and join internally, so a network does
# not have to appear in our scan for this to work — which is the whole point.
# $1 optionally caps total wall-clock time spent here (0 = uncapped). On
# hitting the cap this returns 2 rather than 1, so the caller can tell "the
# whole list genuinely failed" from "we ran out of budget and still have
# untried networks" — the latter must fall through to the hotspot tier instead
# of concluding nothing is joinable.
try_blind_list() {
    local budget="${1:-0}" ssid deadline=0
    [[ "$budget" -gt 0 ]] && deadline=$(( $(date +%s) + budget ))
    while IFS= read -r ssid; do
        [[ -z "$ssid" ]] && continue
        # Checked before the cooldown test, not after: the whole point is to
        # notice a link that came up underneath us — whether macOS brought it
        # up, or a previous attempt in this very sweep settled late.
        if sweep_should_stop; then
            log "Link is already up — ending the sweep instead of joining over it."
            return 0
        fi
        if is_cooling_down "$ssid"; then
            continue
        fi
        if [[ "$deadline" -gt 0 && "$(date +%s)" -ge "$deadline" ]]; then
            log "Preferred-network sweep hit its ${budget}s budget — moving on so the hotspot tier gets a turn."
            return 2
        fi
        log "Blind-trying preferred network: '$ssid'"
        if connect "$ssid" "$BLIND_COOLDOWN_SECS"; then
            return 0
        fi
    done
    return 1
}

log "wifi-guardian started (fast=${FAST_INTERVAL}s, slow=${SLOW_INTERVAL}s, weak<=${WEAK_DBM}dBm, min-join=${MIN_JOIN_DBM}dBm, verify=${VERIFY_TIMEOUT_SECS}s, iface=$IFACE, hotspot-pattern=${HOTSPOT_PATTERN}, defer-hotspot=${DEFER_HOTSPOT})"

FAILED_CYCLES=0
# Set once per outage so the "deferring to macOS" note is logged one time,
# not every FAST_INTERVAL seconds for the length of the outage.
DEFER_LOGGED=0

while true; do
    RESULTS="$(scan)"
    CURRENT_LINE="$(echo "$RESULTS" | awk -F'\t' '$1=="__CURRENT__"{print; exit}')"
    # Unfiltered: used for the disconnected->reconnect path, where trying a
    # weak-looking network costs nothing (nothing to break) and passive-scan
    # RSSI often reads meaningfully weaker than a live-join would achieve —
    # filtering here caused real "it never even tried" reconnect failures.
    ALL_CANDIDATES="$(echo "$RESULTS" | awk -F'\t' '$1!="__CURRENT__"{print}' | sort -t$'\t' -k2 -rn)"
    # MIN_JOIN_DBM-filtered: used only for the opt-in live-hop paths below,
    # where the point is specifically to avoid disrupting a working
    # connection for a marginal candidate.
    STRONG_CANDIDATES="$(echo "$ALL_CANDIDATES" | awk -F'\t' -v min="$MIN_JOIN_DBM" '$2+0>=min{print}')"
    PREFERRED_CANDIDATES="$(echo "$ALL_CANDIDATES" | grep -viE "$HOTSPOT_PATTERN")"
    HOTSPOT_CANDIDATES="$(echo "$ALL_CANDIDATES" | grep -iE "$HOTSPOT_PATTERN")"
    STRONG_PREFERRED_CANDIDATES="$(echo "$STRONG_CANDIDATES" | grep -viE "$HOTSPOT_PATTERN")"

    # Disconnected-ness is decided by LINK STATE alone, never by whether we
    # could name the current network: failing to resolve an SSID is not
    # evidence the link is down, and treating it as such would let the
    # reconnect path tear down a perfectly good connection.
    CUR_SSID_NOW=""
    IS_DISCONNECTED=0
    if link_is_up; then
        CUR_SSID_NOW="$(echo "$CURRENT_LINE" | cut -f2)"
    else
        IS_DISCONNECTED=1
    fi

    NEXT_INTERVAL="$SLOW_INTERVAL"

    if [[ "$IS_DISCONNECTED" -eq 1 ]]; then
        NEXT_INTERVAL="$FAST_INTERVAL"
        log "Disconnected from Wi-Fi."
        joined=0
        STOP_WHEN_LINK_UP=1

        if [[ -n "$ALL_CANDIDATES" ]]; then
            if [[ -n "$PREFERRED_CANDIDATES" ]] && try_join_list <<< "$PREFERRED_CANDIDATES"; then
                joined=1
            elif [[ -n "$HOTSPOT_CANDIDATES" ]]; then
                log "No known Wi-Fi joinable — falling back to personal hotspot."
                try_join_list <<< "$HOTSPOT_CANDIDATES" && joined=1
            fi
        fi

        # The scan is empty in exactly the state we care about (see scan()),
        # so an empty candidate list must not end the cycle. Sweep the
        # preferred list blind instead.
        if [[ "$joined" -eq 0 ]]; then
            BLIND_ALL="$(preferred_networks)"
            BLIND_PREFERRED="$(echo "$BLIND_ALL" | grep -viE "$HOTSPOT_PATTERN")"
            BLIND_HOTSPOT="$(echo "$BLIND_ALL" | grep -iE "$HOTSPOT_PATTERN")"

            # A hotspot absent from the scan is asleep, and waking it is the
            # one thing this script cannot do — see DEFER_HOTSPOT. When macOS
            # is set to do it for us, stand down from this tier entirely
            # rather than spending the sweep on joins that are guaranteed to
            # come back "Could not find network".
            if [[ -n "$BLIND_HOTSPOT" ]] && should_defer_hotspot; then
                if [[ "$DEFER_LOGGED" -eq 0 ]]; then
                    log "Hotspot tier deferred to macOS (AutoHotspotMode=$(auto_hotspot_mode), defer-hotspot=${DEFER_HOTSPOT}): a hotspot missing from the scan is dormant, and only Instant Hotspot can wake it."
                    DEFER_LOGGED=1
                fi
                BLIND_HOTSPOT=""
            fi

            # Hotspots are normally swept last, to spare the phone's battery.
            # But when the last network we actually got onto was a hotspot,
            # "last" is the wrong order: it means we are somewhere — a car, a
            # parking lot — where the hotspot is realistically the only thing
            # in range, and burying it behind ten out-of-range SSIDs is what
            # kept this Mac offline for an hour with the phone next to it.
            # Follow the evidence rather than the assumption.
            if [[ -n "$BLIND_HOTSPOT" ]] && is_hotspot "$(last_success)"; then
                log "Last network we got onto was a personal hotspot — sweeping the hotspot tier first."
                try_blind_list 0 <<< "$BLIND_HOTSPOT" && joined=1
                if [[ "$joined" -eq 0 && -n "$BLIND_PREFERRED" ]]; then
                    try_blind_list "$SWEEP_BUDGET_SECS" <<< "$BLIND_PREFERRED" && joined=1
                fi
            elif [[ -n "$BLIND_PREFERRED" ]] && try_blind_list "$SWEEP_BUDGET_SECS" <<< "$BLIND_PREFERRED"; then
                joined=1
            elif [[ -n "$BLIND_HOTSPOT" ]]; then
                try_blind_list 0 <<< "$BLIND_HOTSPOT" && joined=1
            fi
        fi

        if [[ "$joined" -eq 0 ]]; then
            FAILED_CYCLES=$(( FAILED_CYCLES + 1 ))
            log "Every known network failed to join or is cooling down."
            # Backoff exists to stop us re-attacking dead networks, not to put
            # us in a corner. Once it has held us offline for this many whole
            # cycles it is no longer protecting anything — it IS the outage.
            if [[ "$FAILED_CYCLES" -ge "$COOLDOWN_RESET_CYCLES" ]]; then
                log "Still offline after ${FAILED_CYCLES} full cycles — clearing all cooldowns so every network gets a fresh chance."
                : > "$COOLDOWN_FILE"
                FAILED_CYCLES=0
            fi
        else
            FAILED_CYCLES=0
            NEXT_INTERVAL="$SLOW_INTERVAL"
        fi
    else
        FAILED_CYCLES=0
        DEFER_LOGGED=0
        cur_ssid="$CUR_SSID_NOW"
        cur_dbm="$(echo "$CURRENT_LINE" | cut -f3)"
        cur_is_hotspot=0
        is_hotspot "$cur_ssid" && cur_is_hotspot=1

        # We are connected, so this network works here — remember it, and make
        # sure a stale cooldown from a mis-scored earlier attempt is not left
        # sitting on it ready to disqualify it the moment the link drops.
        if [[ -n "$cur_ssid" ]]; then
            clear_cooldown "$cur_ssid"
            record_last_success "$cur_ssid"
        fi

        # Hopping away from a network you're ALREADY associated to means
        # forcibly disassociating first — that can sever a live SSH/mosh
        # session for the ~5-15s it takes to fail over. Live hops are
        # opt-in only (WIFI_GUARDIAN_ALLOW_LIVE_HOP=1) and off by default.
        # Disconnected -> reconnect (the branch above) always prefers known
        # Wi-Fi over hotspot; that's the safe place this preference gets
        # enforced.
        if [[ "$cur_is_hotspot" -eq 1 && -n "$STRONG_PREFERRED_CANDIDATES" ]]; then
            if [[ "${WIFI_GUARDIAN_ALLOW_LIVE_HOP:-0}" == "1" ]]; then
                log "On hotspot '$cur_ssid' but real Wi-Fi is in range — switching (live hop enabled)."
                STOP_WHEN_LINK_UP=0
                try_join_list <<< "$STRONG_PREFERRED_CANDIDATES"
                STOP_WHEN_LINK_UP=1
            else
                log "On hotspot '$cur_ssid'; known Wi-Fi also in range. Not hopping live (would risk dropping your session) — will prefer it next time this Mac reconnects from scratch."
            fi
        elif [[ -n "$cur_dbm" && "$cur_dbm" -le "$WEAK_DBM" ]]; then
            log "Connected to '${cur_ssid:-unknown}' but signal is weak (${cur_dbm} dBm)."
            if [[ "${WIFI_GUARDIAN_ALLOW_LIVE_HOP:-0}" == "1" ]]; then
                # Only hop within the same tier as the current network — never
                # hop non-hotspot -> hotspot just because signal is weak.
                SAME_TIER_CANDIDATES="$PREFERRED_CANDIDATES"
                [[ "$cur_is_hotspot" -eq 1 ]] && SAME_TIER_CANDIDATES="$HOTSPOT_CANDIDATES"
                STOP_WHEN_LINK_UP=0
                while IFS=$'\t' read -r ssid dbm; do
                    [[ -z "$ssid" || "$ssid" == "$cur_ssid" ]] && continue
                    is_cooling_down "$ssid" && continue
                    if (( dbm > cur_dbm + HOP_MARGIN_DBM )); then
                        log "Hopping: '$ssid' (${dbm} dBm) is much stronger than current '$cur_ssid' (${cur_dbm} dBm)."
                        connect "$ssid" && break
                    fi
                done <<< "$SAME_TIER_CANDIDATES"
                STOP_WHEN_LINK_UP=1
            fi
        fi
    fi

    sleep "$NEXT_INTERVAL"
done
