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
LOG="${WIFI_GUARDIAN_LOG:-$HOME/.local/var/log/wifi-guardian.log}"
COOLDOWN_FILE="${WIFI_GUARDIAN_COOLDOWN_FILE:-$HOME/.local/var/log/wifi-guardian-cooldown.tsv}"
# Case-insensitive extended-regex match for SSIDs that are personal
# hotspots — kept as last-resort fallback so real Wi-Fi is always preferred
# (saves the phone's battery). Override with WIFI_GUARDIAN_HOTSPOT_PATTERN.
HOTSPOT_PATTERN="${WIFI_GUARDIAN_HOTSPOT_PATTERN:-iPhone|Hotspot}"

# Fixed system paths, not PATH-dependent — launchd's default environment is
# minimal, and these three are the ones the whole script hinges on.
NETWORKSETUP="/usr/sbin/networksetup"
SYSTEM_PROFILER="/usr/sbin/system_profiler"
IPCONFIG="/usr/sbin/ipconfig"

mkdir -p "$(dirname "$LOG")"
: > "$COOLDOWN_FILE"

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$LOG"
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
# so trusting it makes the caller think a failed join was a success.
# $2 optionally overrides how long to back this network off on failure.
connect() {
    local ssid="$1" cooldown="${2:-$COOLDOWN_SECS}" assoc
    log "Attempting to join known network: $ssid"
    "$NETWORKSETUP" -setairportnetwork "$IFACE" "$ssid" >>"$LOG" 2>&1
    sleep 3
    # Cheap check first: if the link never came up the join definitely failed,
    # and we can skip the ~7s system_profiler call entirely. That matters when
    # blind-sweeping a long preferred list of mostly out-of-range networks.
    if ! link_is_up; then
        log "Join to '$ssid' did not take (link still down). Cooling down for ${cooldown}s."
        set_cooldown "$ssid" "$cooldown"
        return 1
    fi
    assoc="$(sp_current_ssid)"
    if [[ "$assoc" == "$ssid" ]]; then
        log "Confirmed joined '$ssid'."
        return 0
    fi
    log "Join to '$ssid' did not take (currently: '${assoc:-none}'). Cooling down for ${cooldown}s."
    set_cooldown "$ssid" "$cooldown"
    return 1
}

# Tries each "ssid\tdbm" line from stdin in order (skipping cooldowns),
# stops at the first successful join. Returns 0 if something joined.
try_join_list() {
    local ssid dbm
    while IFS=$'\t' read -r ssid dbm; do
        [[ -z "$ssid" ]] && continue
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
try_blind_list() {
    local ssid
    while IFS= read -r ssid; do
        [[ -z "$ssid" ]] && continue
        if is_cooling_down "$ssid"; then
            continue
        fi
        log "Blind-trying preferred network: '$ssid'"
        if connect "$ssid" "$BLIND_COOLDOWN_SECS"; then
            return 0
        fi
    done
    return 1
}

log "wifi-guardian started (fast=${FAST_INTERVAL}s, slow=${SLOW_INTERVAL}s, weak<=${WEAK_DBM}dBm, min-join=${MIN_JOIN_DBM}dBm, iface=$IFACE, hotspot-pattern=${HOTSPOT_PATTERN})"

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
        # preferred list blind instead, hotspots last as always.
        if [[ "$joined" -eq 0 ]]; then
            BLIND_ALL="$(preferred_networks)"
            BLIND_PREFERRED="$(echo "$BLIND_ALL" | grep -viE "$HOTSPOT_PATTERN")"
            BLIND_HOTSPOT="$(echo "$BLIND_ALL" | grep -iE "$HOTSPOT_PATTERN")"
            if [[ -n "$BLIND_PREFERRED" ]] && try_blind_list <<< "$BLIND_PREFERRED"; then
                joined=1
            elif [[ -n "$BLIND_HOTSPOT" ]]; then
                try_blind_list <<< "$BLIND_HOTSPOT" && joined=1
            fi
        fi

        if [[ "$joined" -eq 0 ]]; then
            log "Every known network failed to join or is cooling down."
        else
            NEXT_INTERVAL="$SLOW_INTERVAL"
        fi
    else
        cur_ssid="$CUR_SSID_NOW"
        cur_dbm="$(echo "$CURRENT_LINE" | cut -f3)"
        cur_is_hotspot=0
        echo "$cur_ssid" | grep -qiE "$HOTSPOT_PATTERN" && cur_is_hotspot=1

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
                try_join_list <<< "$STRONG_PREFERRED_CANDIDATES"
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
                while IFS=$'\t' read -r ssid dbm; do
                    [[ -z "$ssid" || "$ssid" == "$cur_ssid" ]] && continue
                    is_cooling_down "$ssid" && continue
                    if (( dbm > cur_dbm + HOP_MARGIN_DBM )); then
                        log "Hopping: '$ssid' (${dbm} dBm) is much stronger than current '$cur_ssid' (${cur_dbm} dBm)."
                        connect "$ssid" && break
                    fi
                done <<< "$SAME_TIER_CANDIDATES"
            fi
        fi
    fi

    sleep "$NEXT_INTERVAL"
done
