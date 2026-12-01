#!/bin/sh
# alscurve.sh - custom ambient-light -> frontlight curve for Kindles with a light sensor.
#
# The stock power daemon (powerd) maps ambient lux to a frontlight level through a
# 10-bucket table persisted in /var/local/system/cafl_als_conf.bin. This script
# rebuilds that table from curve.conf and restarts powerd so that the stock
# auto-brightness follows the new curve. No background process is involved.
#
# File layout (720 bytes, little-endian int32, no header): two tables of 10 records,
#   { lux_min, lux_max, f2_adjustable, f3_propagate, unused, unused, level, hyst_lo, hyst_hi }
# Table 0 is the active curve, table 1 only records the user's last manual level per bucket.
# powerd only checks the file length. With f2/f3 set, a manual adjustment is propagated to
# neighbouring buckets so that the curve stays non-decreasing; we clear both flags so a
# falling curve survives (a manual adjustment then only retunes the bucket it was made in).
#
# powerd writes its in-memory table back on SIGTERM, so the order must be:
#   stop powerd -> write file -> start powerd.

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
CONF=${ALSCURVE_CONF:-$HERE/curve.conf}
BIN=/var/local/system/cafl_als_conf.bin
BACKUP=$HERE/backup
STOCK=$BACKUP/stock.bin
APPLIED=$BACKUP/applied.conf
LOG=$HERE/alscurve.log
TMP=/tmp/alscurve.$$
POWERD=com.lab126.powerd
INT_MAX=2147483647
NB=10
MAX_LEVEL=24

say() { echo "$*"; }
note() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG" 2>/dev/null; }
die() { say "error: $*" >&2; note "error: $*"; rm -f "$TMP" "$TMP".*; exit 1; }

prop() { lipc-get-prop -i "$POWERD" "$1" 2>/dev/null; }
setprop() { lipc-set-prop -i "$POWERD" "$1" "$2" 2>/dev/null; }

# Emit one little-endian int32.
le32() {
    printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' \
        $(($1 & 255)) $((($1 >> 8) & 255)) $((($1 >> 16) & 255)) $((($1 >> 24) & 255)))"
}

# Parse curve.conf into MIN_i / MAX_i / LVL_i.
load_curve() {
    [ -r "$CONF" ] || die "cannot read $CONF"
    # Strip CRs and make sure the last line ends with a newline, or `read` would drop it.
    { tr -d '\r' < "$CONF"; echo; } > "$TMP.conf"
    n=0
    prev=0
    while read -r upper level _rest; do
        case "$upper" in '' | '#'*) continue ;; esac
        [ "$upper" = max ] && upper=$INT_MAX
        case "$upper" in '' | *[!0-9]*) die "bad lux bound '$upper' in $CONF" ;; esac
        case "$level" in '' | *[!0-9]*) die "bad level '$level' in $CONF" ;; esac
        # A leading zero would make the shell read the number as octal.
        case "$upper" in 0?*) die "leading zero in lux bound '$upper' in $CONF" ;; esac
        case "$level" in 0?*) die "leading zero in level '$level' in $CONF" ;; esac
        [ "$upper" -gt "$prev" ] || die "lux bounds must increase ($upper after $prev)"
        [ "$level" -le "$MAX_LEVEL" ] || die "level $level is above $MAX_LEVEL"
        eval "MIN_$n=$prev MAX_$n=$upper LVL_$n=$level"
        prev=$upper
        n=$((n + 1))
    done < "$TMP.conf"
    rm -f "$TMP.conf"
    [ "$n" -eq "$NB" ] || die "$CONF must define exactly $NB buckets (found $n)"
    [ "$prev" -eq "$INT_MAX" ] || die "the last lux bound in $CONF must be 'max'"
}

# Write the 720-byte table for the loaded curve to $1.
build_table() {
    : > "$1"
    for _table in 0 1; do
        i=0
        while [ "$i" -lt "$NB" ]; do
            eval "mn=\$MIN_$i mx=\$MAX_$i lv=\$LVL_$i"
            # Hysteresis: a neighbouring bucket is only entered once lux is this far inside it.
            if [ "$i" -eq $((NB - 1)) ]; then
                margin=$((mn / 10))
            else
                margin=$(((mx - mn) / 8))
            fi
            [ "$margin" -ge 1 ] || margin=1
            if [ "$i" -eq 0 ]; then lo=0; else lo=$((mn + margin)); fi
            if [ "$i" -eq $((NB - 1)) ]; then hi=$INT_MAX; else hi=$((mx - margin)); fi
            for v in "$mn" "$mx" 0 0 0 0 "$lv" "$lo" "$hi"; do le32 "$v"; done >> "$1"
            i=$((i + 1))
        done
    done
    [ "$(wc -c < "$1")" -eq 720 ] || die "built table has the wrong size"
}

# Print "lux_min lux_max level" for the 10 active buckets of table file $1.
dump_table() {
    hexdump -v -e '9/4 "%d " "\n"' "$1" | head -n "$NB" | while read -r mn mx _a _b _c _d lv _lo _hi; do
        echo "$mn $mx $lv"
    done
}

# Levels powerd currently holds in memory (it prints the active table when auto is on).
live_levels() {
    [ "$(prop flAuto)" = 1 ] || return 1
    prop alsPrintBuckets > /dev/null || return 1
    sleep 1
    levels=$(tail -n 400 /var/log/messages 2> /dev/null | grep 'ALS \[[0-9]\] Min:' | tail -n "$NB" |
        sed 's/.*Brightness:\([0-9]*\).*/\1/' | tr '\n' ' ')
    set -- $levels
    [ "$#" -eq "$NB" ] || return 1
    echo "$levels"
}

# True if table file $1 was built by this script (stock tables have the propagate flags set).
is_our_table() {
    [ "$(hexdump -v -s 8 -n 4 -e '"%d"' "$1" 2> /dev/null)" = 0 ]
}

wait_powerd() {
    i=0
    while [ "$i" -lt 30 ]; do
        [ -n "$(lipc-get-prop -s "$POWERD" state 2>/dev/null)" ] && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# Turn the stock auto-brightness on and make sure the light actually came up.
auto_on() {
    setprop flAuto 1
    sleep 2
    tries=0
    # flIntensity is unreadable while the frontlight is in a failed state; cycling auto mode re-opens it.
    while [ -z "$(prop flIntensity)" ] && [ "$tries" -lt 3 ]; do
        setprop flAuto 0
        sleep 1
        setprop flAuto 1
        sleep 2
        tries=$((tries + 1))
    done
    [ -n "$(prop flIntensity)" ]
}

# Replace the table with file $1 ("-" removes it, which makes powerd load its built-in default).
# $2 is the auto-brightness state to end up in (1 or 0).
swap_table() {
    new=$1
    want_auto=$2
    trap '' HUP INT TERM PIPE
    note "swap_table: $new auto=$want_auto"
    # A restarted powerd comes up with warmth 0 (the framework normally re-applies it at boot).
    amber=$(prop currentAmberLevel)
    # powerd must come back in manual mode: started with auto on, it applies the ALS level
    # before the frontlight is opened and the light stays off.
    setprop flAuto 0
    sleep 1
    stop powerd > /dev/null 2>&1
    mkdir -p "$BACKUP"
    if [ -f "$BIN" ]; then
        # Keep the first stock table we see; never mistake one of our own tables for it.
        [ -f "$STOCK" ] || is_our_table "$BIN" || cp "$BIN" "$STOCK"
        cp "$BIN" "$BACKUP/previous.bin"
    fi
    if [ "$new" = "-" ]; then
        rm -f "$BIN"
    else
        cat "$new" > "$BIN"
    fi
    sync
    start powerd > /dev/null 2>&1
    if ! wait_powerd; then
        start powerd > /dev/null 2>&1
        wait_powerd || die "powerd did not come back; reboot the Kindle (the table file is in place)"
    fi
    case "$amber" in '' | *[!0-9]*) ;; *) setprop currentAmberLevel "$amber" ;; esac
    if [ "$want_auto" = 1 ]; then
        auto_on || say "warning: frontlight did not come up; toggle auto-brightness or reboot"
    fi
    trap - HUP INT TERM PIPE
}

# Refuse to touch a device this was not written for.
require_supported() {
    [ -n "$(prop alsLux)" ] || die "powerd reports no ambient light sensor (no alsLux property)"
    if [ ! -f "$BIN" ] && [ -f /var/local/system/als_conf.bin ]; then
        die "this device keeps a raw PWM table in als_conf.bin, which this script does not handle"
    fi
}

cmd_apply() {
    load_curve
    require_supported
    build_table "$TMP"
    swap_table "$TMP" 1
    if cmp -s "$TMP" "$BIN"; then
        cp "$CONF" "$APPLIED"
        say "curve applied, auto-brightness is on"
        note "applied $(dump_table "$BIN" | tr '\n' ';')"
    else
        say "warning: table on disk differs from the one just written"
    fi
    rm -f "$TMP"
    cmd_status
}

cmd_restore() {
    require_supported
    was_auto=$(prop flAuto)
    rm -f "$APPLIED"
    if [ -f "$STOCK" ] && ! is_our_table "$STOCK"; then
        swap_table "$STOCK" "${was_auto:-0}"
        say "stock curve restored from $STOCK"
    else
        swap_table - "${was_auto:-0}"
        say "no stock backup: table removed, powerd is using its built-in default (the stock curve)"
    fi
    cmd_status
}

# Fold manual adjustments into the curve.
# Input: LVL_i (curve.conf) and LIVE_i (what powerd holds). A bucket whose live level differs
# was retuned by hand and keeps that level. A bucket without a correction of its own follows
# the nearest corrected neighbour part-way (half the change one bucket away, a quarter two
# buckets away), so that one adjustment reshapes the curve locally instead of leaving a step.
# The last bucket (daylight) only ever changes when adjusted directly.
# Output: NEW_i and KIND_i (yours | follows | same).
compute_learned() {
    j=0
    while [ "$j" -lt "$NB" ]; do
        eval "base=\$LVL_$j live=\$LIVE_$j"
        if [ "$live" != "$base" ]; then
            eval "NEW_$j=$live KIND_$j=yours"
            j=$((j + 1))
            continue
        fi
        delta=0
        if [ "$j" -lt $((NB - 1)) ]; then
            for dist in 1 2; do
                for a in $((j - dist)) $((j + dist)); do
                    [ "$a" -ge 0 ] && [ "$a" -lt "$NB" ] || continue
                    eval "d=\$((LIVE_$a - LVL_$a))"
                    [ "$d" -ne 0 ] || continue
                    if [ "$d" -lt 0 ]; then mag=$((-d)); else mag=$d; fi
                    if [ "$dist" -eq 1 ]; then part=$(((mag + 1) / 2)); else part=$(((mag + 2) / 4)); fi
                    if [ "$d" -lt 0 ]; then delta=$((delta - part)); else delta=$((delta + part)); fi
                done
                [ "$delta" -eq 0 ] || break
            done
        fi
        new=$((base + delta))
        [ "$new" -ge 0 ] || new=0
        [ "$new" -le "$MAX_LEVEL" ] || new=$MAX_LEVEL
        if [ "$new" = "$base" ]; then kind=same; else kind=follows; fi
        eval "NEW_$j=$new KIND_$j=$kind"
        j=$((j + 1))
    done
}

print_learned() {
    j=0
    while [ "$j" -lt "$NB" ]; do
        eval "mn=\$MIN_$j mx=\$MAX_$j base=\$LVL_$j new=\$NEW_$j kind=\$KIND_$j"
        if [ "$mx" -eq "$INT_MAX" ]; then range="$mn+"; else range="$mn-$mx"; fi
        case "$kind" in
            yours) printf '  %-12s %2s -> %-2s  (your adjustment)\n' "$range" "$base" "$new" ;;
            follows) printf '  %-12s %2s -> %-2s  (follows)\n' "$range" "$base" "$new" ;;
            *) printf '  %-12s %2s\n' "$range" "$base" ;;
        esac
        j=$((j + 1))
    done
}

# Rewrite the level column of curve.conf with NEW_i, keeping comments and layout.
write_levels() {
    levels=""
    j=0
    while [ "$j" -lt "$NB" ]; do
        eval "levels=\"\$levels \$NEW_$j\""
        j=$((j + 1))
    done
    cp "$CONF" "$CONF.bak"
    awk -v levels="$levels" '
        BEGIN { split(levels, L, " ") }
        /^[ \t]*(#|\r?$)/ { print; next }
        {
            n++
            match($0, /^[ \t]*[^ \t]+[ \t]+/)
            head = substr($0, 1, RLENGTH)
            rest = substr($0, RLENGTH + 1)
            match(rest, /^[0-9]+/)
            old = RLENGTH
            tail = substr(rest, old + 1)
            new = L[n]
            while (length(new) < old) new = new " "
            if (length(new) > old && substr(tail, 1, 2) == "  ") tail = substr(tail, 2)
            print head new tail
        }' "$CONF.bak" > "$CONF.new" && mv "$CONF.new" "$CONF"
}

cmd_learn() {
    load_curve
    [ -f "$BIN" ] || die "no table installed; run apply first"
    # Levels that differ from curve.conf count as manual adjustments, so curve.conf must be
    # exactly what is installed.
    cmp -s "$CONF" "$APPLIED" || die "curve.conf was changed since it was last applied; run apply first"
    # From here on auto-brightness is off until the new table is in: do not die half-way.
    trap '' HUP INT TERM PIPE
    was_auto=$(prop flAuto)
    # Leaving auto mode makes powerd write its in-memory table back to disk.
    setprop flAuto 0
    sleep 1
    dump_table "$BIN" > "$TMP.live"
    j=0
    mismatch=0
    while read -r _mn mx lv; do
        eval "wmax=\$MAX_$j"
        [ "$wmax" = "$mx" ] || mismatch=1
        eval "LIVE_$j=$lv"
        j=$((j + 1))
    done < "$TMP.live"
    rm -f "$TMP.live"
    if [ "$mismatch" = 1 ] || [ "$j" -ne "$NB" ]; then
        [ "$was_auto" = 1 ] && auto_on
        die "the installed table does not match the lux bounds in curve.conf; run apply first"
    fi
    compute_learned
    changed=0
    j=0
    while [ "$j" -lt "$NB" ]; do
        eval "kind=\$KIND_$j"
        [ "$kind" = same ] || changed=1
        j=$((j + 1))
    done
    if [ "$changed" = 0 ]; then
        [ "$was_auto" = 1 ] && auto_on
        say "nothing to learn: no bucket was adjusted by hand"
        return 0
    fi
    say "learned curve:"
    print_learned
    write_levels
    note "learned $(print_learned | tr -s ' ' | tr '\n' ';')"
    cmd_apply
}

cmd_reset() {
    [ -r "$HERE/curve.default.conf" ] || die "missing $HERE/curve.default.conf"
    cp "$CONF" "$CONF.bak" 2> /dev/null
    cp "$HERE/curve.default.conf" "$CONF"
    cmd_apply
}

cmd_status() {
    auto=$(prop flAuto)
    lux=$(prop alsLux)
    say "auto-brightness: $([ "$auto" = 1 ] && echo on || echo off)   nightlight: $([ "$(prop alsNightlightEn)" = 1 ] && echo on || echo off)"
    say "ambient: ${lux:-?} lux   frontlight: $(prop flIntensity)"
    [ -f "$BIN" ] || { say "no table file: powerd is using its built-in default"; return 0; }
    live=$(live_levels) || live=""
    curve_ok=0
    if [ -r "$CONF" ] && (load_curve) > /dev/null 2>&1; then
        load_curve
        curve_ok=1
    fi
    say ""
    say "bucket  lux range        level  curve.conf"
    i=0
    dump_table "$BIN" | while read -r mn mx lv; do
        if [ -n "$live" ]; then
            set -- $live
            eval "lv=\${$((i + 1)):-$lv}"
        fi
        if [ "$mx" -eq "$INT_MAX" ]; then range="$mn+"; else range="$mn-$mx"; fi
        want="-"
        mark=""
        if [ "$curve_ok" = 1 ]; then
            eval "want=\$LVL_$i wmax=\$MAX_$i"
            [ "$wmax" = "$mx" ] || want="-"
            [ "$want" = "$lv" ] || [ "$want" = "-" ] || mark="  (retuned)"
        fi
        here=" "
        [ -n "$lux" ] && [ "$lux" -ge "$mn" ] && [ "$lux" -lt "$mx" ] && here=">"
        printf '%s %-5s %-16s %-6s %s%s\n' "$here" "$i" "$range" "$lv" "$want" "$mark"
        i=$((i + 1))
    done
}

cmd_watch() {
    interval=${1:-2}
    say "time      lux  level   (ctrl-c to stop)"
    while :; do
        printf '%s  %4s  %s\n' "$(date +%H:%M:%S)" "$(prop alsLux)" "$(prop flIntensity)"
        sleep "$interval"
    done
}

usage() {
    cat << EOF
usage: $(basename "$0") <command>
  apply        build the table from curve.conf, install it and turn auto-brightness on
  learn        fold manual adjustments into curve.conf (neighbouring buckets follow) and apply
  reset        go back to the default curve.conf and apply
  restore      put back the stock table saved on first apply
  status       show the active table and the current reading
  on | off     turn the stock auto-brightness on or off
  nl-on | nl-off   nightlight: in the darkest bucket, fade ~25% lower over ~30 minutes
  watch [sec]  print lux and frontlight level periodically
EOF
}

case "${1:-}" in
    apply) cmd_apply ;;
    restore) cmd_restore ;;
    learn) cmd_learn ;;
    reset) cmd_reset ;;
    simulate) # dry run of learn: simulate "<10 live levels>"
        load_curve
        j=0
        for lv in ${2:-}; do
            eval "LIVE_$j=$lv"
            j=$((j + 1))
        done
        [ "$j" -eq "$NB" ] || die "usage: simulate \"<$NB levels>\""
        compute_learned
        print_learned
        ;;
    status) cmd_status ;;
    on) auto_on && say "auto-brightness on" ;;
    off) setprop flAuto 0 && say "auto-brightness off" ;;
    nl-on) setprop alsNightlightEn 1 && say "nightlight on" ;;
    nl-off) setprop alsNightlightEn 0 && say "nightlight off" ;;
    watch) cmd_watch "${2:-2}" ;;
    build) # dry run: write the table to a file without touching powerd
        [ -n "${2:-}" ] || die "usage: build <output file>"
        load_curve
        build_table "$2"
        dump_table "$2"
        ;;
    *) usage; exit 2 ;;
esac
