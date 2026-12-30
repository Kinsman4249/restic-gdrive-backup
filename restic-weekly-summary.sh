#!/usr/bin/env bash
# restic-weekly-summary.sh - email a weekly summary of restic backup jobs.
#
# The summary covers the last SUMMARY_WINDOW_DAYS days (7 by default) and
# reports:
#   - recovery points available in the repository (snapshot count, newest
#     and oldest snapshot)
#   - backup and prune job counts, split into succeeded, failed, incomplete
#   - backup performance: total wall time, sampled CPU/disk/network time,
#     CPU time consumed (user+sys), and bytes uploaded
#
# Job details come from JOB_HISTORY_FILE, which restic-backup.sh appends to
# after every backup and prune run. For jobs that ran before that history
# file existed, counts are reconstructed from LOG_FILE (timing is not
# available for those older jobs). The --if-backfill mode is used by
# install.sh to send an immediate report when it finds such old log jobs.
#
# Modes:
#   no arguments   build and send the summary now
#   --dry-run      print the subject and body without sending
#   --if-backfill  send only when old jobs were reconstructed from LOG_FILE

set -uo pipefail

# The configuration file that install.sh generates.
CONFIG_FILE="/etc/restic/backup.conf"

MODE="send"
case "${1:-}" in
    --dry-run) MODE="dry-run" ;;
    --if-backfill) MODE="if-backfill" ;;
    "")
        ;;
    *)
        echo "Usage: $0 [--dry-run | --if-backfill]" >&2
        exit 2
        ;;
esac

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "Missing $CONFIG_FILE - run install.sh first." >&2
    exit 1
fi

# Load every VARIABLE="value" line from the config into this shell.
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# Defaults for settings that older config files do not have yet.
: "${JOB_HISTORY_FILE:=/var/lib/restic/job_history.log}"
: "${SUMMARY_WINDOW_DAYS:=7}"
: "${LOG_FILE:=/var/log/restic-backup.log}"
: "${SMTP2GO_API_URL:=https://api.smtp2go.com/v3/email/send}"

# Make sure the window is a positive whole number of days.
if [[ ! "$SUMMARY_WINDOW_DAYS" =~ ^[0-9]+$ ]] || (( 10#$SUMMARY_WINDOW_DAYS < 1 )); then
    SUMMARY_WINDOW_DAYS=7
else
    SUMMARY_WINDOW_DAYS=$((10#$SUMMARY_WINDOW_DAYS))
fi

json_escape() {
    # Turn an arbitrary string into a safe JSON string value.
    # JSON requires certain characters inside quoted strings to be escaped,
    # otherwise the request body would be malformed and rejected.
    local s="$1"
    s="${s//\\/\\\\}"    # backslash becomes \\  (must be done first)
    s="${s//\"/\\\"}"    # double quote becomes \"
    s="${s//$'\n'/\\n}"  # newline becomes \n
    s="${s//$'\r'/\\r}"  # carriage return becomes \r
    s="${s//$'\t'/\\t}"  # tab becomes \t
    printf '%s' "$s"
}

notify() {
    # Send an email through the smtp2go HTTP API.
    # Usage: notify "subject line" "message body"
    local subject="$1" body="$2"
    local api_key payload http_code

    if ! api_key="$(cat "$SMTP2GO_API_KEY_FILE" 2>/dev/null)"; then
        echo "WARNING: cannot read smtp2go API key from $SMTP2GO_API_KEY_FILE - summary not sent." >&2
        return 1
    fi

    payload=$(printf '{"api_key":"%s","sender":"%s","to":["%s"],"subject":"%s","text_body":"%s"}' \
        "$(json_escape "$api_key")" \
        "$(json_escape "$ALERT_FROM")" \
        "$(json_escape "$ALERT_TO")" \
        "$(json_escape "$subject")" \
        "$(json_escape "$body")")

    # Pipe the body in on stdin (--data @-) so the API key never appears
    # in the process list.
    http_code=$(printf '%s' "$payload" | curl --silent --show-error \
        --max-time 30 \
        --request POST "$SMTP2GO_API_URL" \
        --header "Content-Type: application/json" \
        --data @- \
        --output /dev/null \
        --write-out '%{http_code}')

    if [[ "$http_code" != "200" ]]; then
        echo "WARNING: smtp2go API returned HTTP ${http_code:-000} - summary email may not have been sent." >&2
        return 1
    fi
}

fmt_ms() {
    # Format milliseconds as a compact duration like "1h 02m 03s".
    local ms="${1:-0}"
    local s=$(( ms / 1000 ))
    local h=$(( s / 3600 ))
    local m=$(( (s % 3600) / 60 ))
    local sec=$(( s % 60 ))
    if (( ms > 0 && s == 0 )); then
        printf '<1s'
    elif (( h > 0 )); then
        printf '%dh %02dm %02ds' "$h" "$m" "$sec"
    elif (( m > 0 )); then
        printf '%dm %02ds' "$m" "$sec"
    else
        printf '%ds' "$sec"
    fi
}

avg_ms() {
    # Average of a total in milliseconds over a count of jobs.
    local total="${1:-0}" count="${2:-0}"
    if (( count > 0 )); then
        fmt_ms $(( total / count ))
    else
        printf '0s'
    fi
}

fmt_bytes() {
    # Format a byte count with a sensible unit.
    awk -v b="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB", unit, " ")
        i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%d %s", b, unit[i]
        else printf "%.2f %s", b, unit[i]
    }'
}

avg_bytes() {
    # Average byte count over a number of jobs that had byte data.
    local total="${1:-0}" count="${2:-0}"
    if (( count > 0 )); then
        fmt_bytes $(( total / count ))
    else
        printf '0 B'
    fi
}

format_snapshot_time() {
    # Show a restic RFC3339 timestamp in local time, or raw if date cannot
    # parse it.
    local raw="$1"
    if [[ -z "$raw" ]]; then
        printf 'none'
        return
    fi
    date -d "$raw" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || printf '%s' "$raw"
}

# --- Time window ---
NOW=$(date +%s)
WINDOW_START=$(( NOW - SUMMARY_WINDOW_DAYS * 86400 ))

# --- Read job history ---
# One line per completed backup or prune job, pipe-separated:
# epoch|iso|job|status|wall_ms|cpu_user_ms|cpu_sys_ms|cpu_run_ms|
# disk_ms|net_ms|snapshot_id|data_bytes
hist_backup_total=0
hist_backup_ok=0
hist_backup_failed=0
hist_prune_total=0
hist_prune_ok=0
hist_prune_failed=0

backup_metrics_count=0
backup_wall_sum=0
backup_wall_max=0
backup_cpu_run_sum=0
backup_disk_sum=0
backup_net_sum=0
backup_cpu_user_sum=0
backup_cpu_sys_sum=0
backup_bytes_sum=0
backup_bytes_count=0

prune_wall_sum=0
prune_wall_max=0

# Earliest timestamp in the history file. Jobs from the log before this
# point are backfilled; jobs at or after it are already in history.
tracking_start=""

if [[ -r "$JOB_HISTORY_FILE" ]]; then
    while IFS='|' read -r epoch iso job status wall_ms cpu_user_ms cpu_sys_ms \
            cpu_run_ms disk_ms net_ms snapshot_id data_bytes; do
        [[ "$epoch" =~ ^[0-9]+$ ]] || continue
        if [[ -z "$tracking_start" || "$epoch" -lt "$tracking_start" ]]; then
            tracking_start="$epoch"
        fi
        (( epoch >= WINDOW_START && epoch <= NOW )) || continue

        [[ "$wall_ms" =~ ^[0-9]+$ ]] || wall_ms=0
        [[ "$cpu_user_ms" =~ ^[0-9]+$ ]] || cpu_user_ms=0
        [[ "$cpu_sys_ms" =~ ^[0-9]+$ ]] || cpu_sys_ms=0
        [[ "$cpu_run_ms" =~ ^[0-9]+$ ]] || cpu_run_ms=0
        [[ "$disk_ms" =~ ^[0-9]+$ ]] || disk_ms=0
        [[ "$net_ms" =~ ^[0-9]+$ ]] || net_ms=0

        if [[ "$job" == "backup" ]]; then
            hist_backup_total=$(( hist_backup_total + 1 ))
            if [[ "$status" == "ok" ]]; then
                hist_backup_ok=$(( hist_backup_ok + 1 ))
                backup_metrics_count=$(( backup_metrics_count + 1 ))
                backup_wall_sum=$(( backup_wall_sum + wall_ms ))
                if (( wall_ms > backup_wall_max )); then
                    backup_wall_max=$wall_ms
                fi
                backup_cpu_run_sum=$(( backup_cpu_run_sum + cpu_run_ms ))
                backup_disk_sum=$(( backup_disk_sum + disk_ms ))
                backup_net_sum=$(( backup_net_sum + net_ms ))
                backup_cpu_user_sum=$(( backup_cpu_user_sum + cpu_user_ms ))
                backup_cpu_sys_sum=$(( backup_cpu_sys_sum + cpu_sys_ms ))
                if [[ "$data_bytes" =~ ^[0-9]+$ ]]; then
                    backup_bytes_sum=$(( backup_bytes_sum + data_bytes ))
                    backup_bytes_count=$(( backup_bytes_count + 1 ))
                fi
            elif [[ "$status" == "failed" ]]; then
                hist_backup_failed=$(( hist_backup_failed + 1 ))
            fi
        elif [[ "$job" == "prune" ]]; then
            hist_prune_total=$(( hist_prune_total + 1 ))
            if [[ "$status" == "ok" ]]; then
                hist_prune_ok=$(( hist_prune_ok + 1 ))
                prune_wall_sum=$(( prune_wall_sum + wall_ms ))
                if (( wall_ms > prune_wall_max )); then
                    prune_wall_max=$wall_ms
                fi
            elif [[ "$status" == "failed" ]]; then
                hist_prune_failed=$(( hist_prune_failed + 1 ))
            fi
        fi
    done < "$JOB_HISTORY_FILE"
fi

# --- Backfill counts from the log for jobs older than job history ---
# The backup script logs "Starting backup of:", "Backup OK"/"BACKUP FAILED",
# "Starting prune", and "Prune OK"/"PRUNE FAILED" with timestamps. Count
# only runs whose start marker falls in the window and before history
# tracking began, so the same job is never counted twice.
bf_backup_starts=0
bf_backup_ok=0
bf_backup_failed=0
bf_prune_starts=0
bf_prune_ok=0
bf_prune_failed=0
bf_backup_open=0
bf_prune_open=0

if [[ -r "$LOG_FILE" ]]; then
    while IFS= read -r line; do
        [[ "$line" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || continue
        ts="${line%% *}"
        msg="${line#* }"
        epoch=$(date -d "$ts" +%s 2>/dev/null) || continue
        (( epoch >= WINDOW_START && epoch <= NOW )) || continue
        if [[ -n "$tracking_start" ]] && (( epoch >= tracking_start )); then
            continue
        fi
        case "$msg" in
            "Starting backup of:"*)
                bf_backup_starts=$(( bf_backup_starts + 1 ))
                bf_backup_open=1
                ;;
            "Backup OK")
                if (( bf_backup_open )); then
                    bf_backup_ok=$(( bf_backup_ok + 1 ))
                    bf_backup_open=0
                fi
                ;;
            "BACKUP FAILED")
                if (( bf_backup_open )); then
                    bf_backup_failed=$(( bf_backup_failed + 1 ))
                    bf_backup_open=0
                fi
                ;;
            "Starting prune"*)
                bf_prune_starts=$(( bf_prune_starts + 1 ))
                bf_prune_open=1
                ;;
            "Prune OK")
                if (( bf_prune_open )); then
                    bf_prune_ok=$(( bf_prune_ok + 1 ))
                    bf_prune_open=0
                fi
                ;;
            "PRUNE FAILED")
                if (( bf_prune_open )); then
                    bf_prune_failed=$(( bf_prune_failed + 1 ))
                    bf_prune_open=0
                fi
                ;;
        esac
    done < "$LOG_FILE"
fi

bf_total=$(( bf_backup_starts + bf_prune_starts ))

# In installer mode, only send a report if old log jobs were found.
if [[ "$MODE" == "if-backfill" ]] && (( bf_total == 0 )); then
    echo "No jobs in the existing log need backfilling; no immediate summary sent."
    exit 0
fi

# --- Recovery points (snapshots currently in the repository) ---
SNAP_RC=0
SNAP_ERR=""
SNAP_JSON=""
SNAP_COUNT=0
OLDEST_TIME=""
NEWEST_TIME=""
OLDEST_ID=""
NEWEST_ID=""

if [[ -z "${RESTIC_REPOSITORY:-}" || -z "${RESTIC_PASSWORD_FILE:-}" ]] \
        || ! command -v restic >/dev/null 2>&1; then
    SNAP_RC=1
    SNAP_ERR="restic or repository settings missing"
else
    export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE
    snap_err_file=$(mktemp)
    if SNAP_JSON=$(restic snapshots --json 2>"$snap_err_file"); then
        SNAP_RC=0
    else
        SNAP_RC=$?
    fi
    SNAP_ERR=$(cat "$snap_err_file" 2>/dev/null)
    rm -f "$snap_err_file"
fi

if (( SNAP_RC == 0 )); then
    # Count snapshot IDs. restic prints snapshots oldest first, so the
    # first and last time/id pairs give the oldest and newest snapshots.
    SNAP_COUNT=$(printf '%s' "$SNAP_JSON" \
        | { grep -o '"id":"[^"]*"' || true; } | wc -l | tr -d ' ')
    snap_times=$(printf '%s' "$SNAP_JSON" \
        | { grep -o '"time":"[^"]*"' || true; } \
        | sed 's/^"time":"//; s/"$//')
    snap_ids=$(printf '%s' "$SNAP_JSON" \
        | { grep -o '"id":"[^"]*"' || true; } \
        | sed 's/^"id":"//; s/"$//')
    OLDEST_TIME=$(printf '%s\n' "$snap_times" | head -1)
    NEWEST_TIME=$(printf '%s\n' "$snap_times" | tail -1)
    OLDEST_ID=$(printf '%s\n' "$snap_ids" | head -1)
    NEWEST_ID=$(printf '%s\n' "$snap_ids" | tail -1)
fi

# --- Combine history and backfilled counts ---
backup_total=$(( hist_backup_total + bf_backup_starts ))
backup_ok_total=$(( hist_backup_ok + bf_backup_ok ))
backup_failed_total=$(( hist_backup_failed + bf_backup_failed ))
backup_incomplete=$(( backup_total - backup_ok_total - backup_failed_total ))

prune_total=$(( hist_prune_total + bf_prune_starts ))
prune_ok_total=$(( hist_prune_ok + bf_prune_ok ))
prune_failed_total=$(( hist_prune_failed + bf_prune_failed ))
prune_incomplete=$(( prune_total - prune_ok_total - prune_failed_total ))

# --- Build the email body ---
BODY=""
body_line() {
    BODY+="$1"$'\n'
}

body_line "Weekly restic backup summary for $(hostname)"
body_line "Generated: $(date -Is)"
body_line "Window: last $SUMMARY_WINDOW_DAYS days ($(date -d "@$WINDOW_START" -Is 2>/dev/null || printf '%s' "$WINDOW_START") to $(date -d "@$NOW" -Is 2>/dev/null || printf '%s' "$NOW"))"
body_line ""

body_line "RECOVERY POINTS"
if (( SNAP_RC == 0 )); then
    body_line "  Snapshots available: $SNAP_COUNT"
    if (( SNAP_COUNT > 0 )); then
        body_line "  Newest snapshot: $(format_snapshot_time "$NEWEST_TIME") (id ${NEWEST_ID:0:8})"
        body_line "  Oldest snapshot: $(format_snapshot_time "$OLDEST_TIME") (id ${OLDEST_ID:0:8})"
    else
        body_line "  No snapshots in the repository yet."
    fi
else
    snap_err_short=$(printf '%s' "$SNAP_ERR" | tr '\n' ' ' | cut -c1-300)
    body_line "  Could not read snapshots from the repository: ${snap_err_short:-unknown error}"
fi
body_line ""

body_line "JOBS"
if (( backup_incomplete > 0 )); then
    backup_detail="$backup_ok_total succeeded, $backup_failed_total failed, $backup_incomplete incomplete"
else
    backup_detail="$backup_ok_total succeeded, $backup_failed_total failed"
fi
body_line "  Backup runs: $backup_total ($backup_detail)"
if (( prune_incomplete > 0 )); then
    prune_detail="$prune_ok_total succeeded, $prune_failed_total failed, $prune_incomplete incomplete"
else
    prune_detail="$prune_ok_total succeeded, $prune_failed_total failed"
fi
body_line "  Prune runs: $prune_total ($prune_detail)"
if (( bf_total > 0 )); then
    if [[ -n "$tracking_start" ]]; then
        tracking_label=$(date -d "@$tracking_start" -Is 2>/dev/null || printf '%s' "$tracking_start")
        body_line "  Backfilled from log: $bf_backup_starts backup and $bf_prune_starts prune runs before $tracking_label (counts only)."
    else
        body_line "  Backfilled from log: $bf_backup_starts backup and $bf_prune_starts prune runs (counts only; no job history file yet)."
    fi
fi
body_line ""

body_line "BACKUP PERFORMANCE (successful backup runs with timing: $backup_metrics_count)"
if (( backup_metrics_count > 0 )); then
    backup_cpu_total=$(( backup_cpu_user_sum + backup_cpu_sys_sum ))
    body_line "  Total time: $(fmt_ms "$backup_wall_sum") (avg $(avg_ms "$backup_wall_sum" "$backup_metrics_count"), max $(fmt_ms "$backup_wall_max"))"
    body_line "  CPU time (sampled running): $(fmt_ms "$backup_cpu_run_sum") (avg $(avg_ms "$backup_cpu_run_sum" "$backup_metrics_count"))"
    body_line "  Disk time (sampled I/O wait): $(fmt_ms "$backup_disk_sum") (avg $(avg_ms "$backup_disk_sum" "$backup_metrics_count"))"
    body_line "  Network/other time (sampled sleep): $(fmt_ms "$backup_net_sum") (avg $(avg_ms "$backup_net_sum" "$backup_metrics_count"))"
    body_line "  CPU consumed (user+sys): $(fmt_ms "$backup_cpu_total") (avg $(avg_ms "$backup_cpu_total" "$backup_metrics_count"))"
    if (( backup_bytes_count > 0 )); then
        body_line "  Data uploaded: $(fmt_bytes "$backup_bytes_sum") (avg $(avg_bytes "$backup_bytes_sum" "$backup_bytes_count"))"
    fi
    body_line "  Only successful backup runs are included in these timings."
else
    body_line "  No successful backup runs with timing data in this window."
fi
body_line "  Note: disk, network, and CPU-running times are estimates from sampling"
body_line "  restic's process state once per second (running=CPU, I/O wait=disk,"
body_line "  sleep=network/other). The sampled breakdown may not add up exactly to"
body_line "  total wall time. CPU consumed (user+sys) can exceed wall time when"
body_line "  restic uses parallel workers."
body_line ""

if (( hist_prune_ok > 0 )); then
    body_line "PRUNE PERFORMANCE (successful prune runs with timing: $hist_prune_ok)"
    body_line "  Total time: $(fmt_ms "$prune_wall_sum") (avg $(avg_ms "$prune_wall_sum" "$hist_prune_ok"), max $(fmt_ms "$prune_wall_max"))"
else
    body_line "PRUNE PERFORMANCE"
    body_line "  No successful prune runs with timing data in this window."
fi
body_line ""

SUBJECT="[SUMMARY] Weekly restic backup summary on $(hostname)"

# Dry run: show exactly what would be sent.
if [[ "$MODE" == "dry-run" ]]; then
    printf 'Subject: %s\n\n%s\n' "$SUBJECT" "$BODY"
    exit 0
fi

if [[ -z "${ALERT_FROM:-}" || -z "${ALERT_TO:-}" || -z "${SMTP2GO_API_KEY_FILE:-}" ]]; then
    echo "Missing ALERT_FROM, ALERT_TO, or SMTP2GO_API_KEY_FILE in $CONFIG_FILE - summary not sent." >&2
    exit 1
fi

if notify "$SUBJECT" "$BODY"; then
    echo "Weekly summary sent to $ALERT_TO."
    printf '%s Weekly summary sent to %s\n' "$(date -Is)" "$ALERT_TO" >> "$LOG_FILE" 2>/dev/null || true
    exit 0
else
    echo "FAILED to send weekly summary to $ALERT_TO." >&2
    exit 1
fi
