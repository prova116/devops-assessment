#!/usr/bin/env bash
#
# system_health.sh - collect basic host health metrics, log them, and signal
# status through the exit code so cron, systemd or a monitoring agent can act.
#
# Exit codes (Nagios/Icinga compatible):
#   0  OK        all metrics below their warning thresholds
#   1  WARNING   at least one metric >= its warning threshold
#   2  CRITICAL  at least one metric >= the critical threshold
#   3  UNKNOWN   bad arguments or the script itself failed
#
# Requires: bash 4+, Linux /proc, GNU coreutils df, procps ps, awk.

set -euo pipefail

readonly VERSION="1.0.0"
readonly SCRIPT_NAME="${0##*/}"

# ---------------------------------------------------------------- defaults
CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
LOAD_WARN=2.0 # 1-minute load average per CPU core
CRIT=95       # any CPU/memory/disk metric at or above this is CRITICAL
LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_LOG_BYTES=$((1024 * 1024)) # rotate when the log exceeds 1 MiB
KEEP_LOGS=5                    # rotated files to keep (health_log.txt.1 .. .5)
OUTPUT_JSON=false
QUIET=false
WEBHOOK_URL="${HEALTH_WEBHOOK_URL:-}" # optional Slack/Discord incoming webhook

STATUS=0
declare -a WARNINGS=()

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options]

Collect CPU, memory, disk (all mounted filesystems), load average and the top 5
processes by memory. Appends a timestamped entry to the log file and exits with
0 (OK), 1 (WARNING), 2 (CRITICAL) or 3 (UNKNOWN).

Options:
  --cpu N          CPU usage warning threshold in % (default: $CPU_WARN)
  --mem N          Memory usage warning threshold in % (default: $MEM_WARN)
  --disk N         Disk usage warning threshold in %, per filesystem (default: $DISK_WARN)
  --load N         1-min load average per core warning threshold (default: $LOAD_WARN)
  --crit N         Critical threshold in % for CPU/memory/disk (default: $CRIT)
  --json           Print the report as JSON and log it as one JSON line
  --log-file PATH  Log file to append to (default: $LOG_FILE, env HEALTH_LOG_FILE)
  --max-size BYTES Rotate the log when it exceeds this size (default: $MAX_LOG_BYTES)
  --keep N         Number of rotated logs to keep (default: $KEEP_LOGS)
  -q, --quiet      Do not print the report, only warnings
  -h, --help       Show this help
  -V, --version    Show version

Environment:
  HEALTH_LOG_FILE     Default log file path
  HEALTH_WEBHOOK_URL  If set, POST a message to this Slack/Discord webhook on WARNING/CRITICAL

Examples:
  $SCRIPT_NAME --disk 80 --cpu 90 --mem 85
  $SCRIPT_NAME --json --log-file /var/log/system-health/health_log.txt
EOF
}

die() {
  echo "[ERROR] $*" >&2
  exit 3
}

# Report unexpected failures as UNKNOWN rather than a misleading exit code.
trap 'echo "[ERROR] unexpected failure at line $LINENO" >&2; exit 3' ERR

is_number() { [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; }

# Floating-point "a >= b" using awk (bash only does integers).
ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 >= b + 0) }'; }

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cpu | --mem | --disk | --load | --crit | --max-size | --keep)
        [[ $# -ge 2 ]] || die "$1 requires a value"
        is_number "$2" || die "$1 expects a number, got '$2'"
        case "$1" in
          --cpu) CPU_WARN=$2 ;;
          --mem) MEM_WARN=$2 ;;
          --disk) DISK_WARN=$2 ;;
          --load) LOAD_WARN=$2 ;;
          --crit) CRIT=$2 ;;
          --max-size) MAX_LOG_BYTES=${2%.*} ;;
          --keep) KEEP_LOGS=${2%.*} ;;
        esac
        shift 2
        ;;
      --log-file)
        [[ $# -ge 2 && -n "$2" ]] || die "--log-file requires a path"
        LOG_FILE=$2
        shift 2
        ;;
      --json) OUTPUT_JSON=true; shift ;;
      -q | --quiet) QUIET=true; shift ;;
      -h | --help) usage; exit 0 ;;
      -V | --version) echo "$SCRIPT_NAME $VERSION"; exit 0 ;;
      *) usage >&2; die "unknown option: $1" ;;
    esac
  done
  for v in "$CPU_WARN" "$MEM_WARN" "$DISK_WARN" "$CRIT"; do
    ge 100 "$v" || die "percentage thresholds must be between 0 and 100"
  done
}

check_prereqs() {
  [[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] ||
    die "this script needs Linux /proc (not available on $(uname -s))"
  local cmd
  for cmd in awk df ps; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
  done
}

# Record a threshold breach: level is WARNING or CRITICAL.
flag() {
  local level=$1 msg=$2
  WARNINGS+=("[$level] $msg")
  if [[ $level == CRITICAL ]]; then
    STATUS=2
  elif [[ $STATUS -lt 1 ]]; then
    STATUS=1
  fi
}

evaluate() {
  local name=$1 value=$2 warn=$3
  if ge "$value" "$CRIT"; then
    flag CRITICAL "$name usage ${value}% >= critical ${CRIT}%"
  elif ge "$value" "$warn"; then
    flag WARNING "$name usage ${value}% >= threshold ${warn}%"
  fi
}

# ---------------------------------------------------------------- collectors
# CPU usage = non-idle share of jiffies between two /proc/stat samples 1s apart.
collect_cpu() {
  local a b
  a=$(awk '/^cpu / { idle = $5 + $6; total = 0; for (i = 2; i <= 9; i++) total += $i; print idle, total }' /proc/stat)
  sleep 1
  b=$(awk '/^cpu / { idle = $5 + $6; total = 0; for (i = 2; i <= 9; i++) total += $i; print idle, total }' /proc/stat)
  awk -v a="$a" -v b="$b" 'BEGIN {
    split(a, x, " "); split(b, y, " ")
    dt = y[2] - x[2]; di = y[1] - x[1]
    printf "%.1f", (dt > 0) ? (1 - di / dt) * 100 : 0
  }'
}

collect_mem() {
  awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 }
       END { printf "%.1f %d %d", (t - a) / t * 100, (t - a) / 1024, t / 1024 }' /proc/meminfo
}

# One line per real filesystem: "<use%> <mount> <size_kb> <used_kb>".
collect_disks() {
  df -P -k -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null |
    awk 'NR > 1 && $2 > 0 { gsub("%", "", $5); print $5, $6, $2, $3 }'
}

collect_top_procs() {
  # pid user %mem rss_kb command (top 5 by memory)
  ps -eo pid=,user=,pmem=,rss=,comm= --sort=-pmem | head -n 5
}

# ---------------------------------------------------------------- logging
rotate_log() {
  [[ -f "$LOG_FILE" ]] || return 0
  local size
  size=$(wc -c <"$LOG_FILE")
  ((size > MAX_LOG_BYTES)) || return 0
  local i
  rm -f "${LOG_FILE}.${KEEP_LOGS}"
  for ((i = KEEP_LOGS - 1; i >= 1; i--)); do
    if [[ -f "${LOG_FILE}.${i}" ]]; then mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"; fi
  done
  mv -f "$LOG_FILE" "${LOG_FILE}.1"
}

notify_webhook() {
  [[ -n "$WEBHOOK_URL" && $STATUS -gt 0 ]] || return 0
  command -v curl >/dev/null 2>&1 || { echo "[ERROR] curl not found, webhook skipped" >&2; return 0; }
  local text
  text="$(hostname) health $1: $(printf '%s; ' "${WARNINGS[@]}")"
  text=$(json_escape "$text")
  # "text" is read by Slack, "content" by Discord; each ignores the other.
  curl -fsS --max-time 10 -H 'Content-Type: application/json' \
    -d "{\"text\":\"$text\",\"content\":\"$text\"}" "$WEBHOOK_URL" >/dev/null ||
    echo "[ERROR] webhook delivery failed" >&2
}

main() {
  parse_args "$@"
  check_prereqs

  local log_dir
  log_dir=$(dirname "$LOG_FILE")
  mkdir -p "$log_dir" || die "cannot create log directory $log_dir"

  # Prevent overlapping runs (e.g. a slow run when the next timer fires).
  if command -v flock >/dev/null 2>&1; then
    exec 9>"${LOG_FILE}.lock"
    flock -n 9 || die "another instance is already running"
  fi

  local ts host cpu mem_pct mem_used mem_total load1 load5 load15 cores load_per_core
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  host=$(hostname)
  cpu=$(collect_cpu)
  read -r mem_pct mem_used mem_total <<<"$(collect_mem)"
  read -r load1 load5 load15 _ </proc/loadavg
  cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)
  load_per_core=$(awk -v l="$load1" -v c="$cores" 'BEGIN { printf "%.2f", l / c }')

  local -a disks procs
  mapfile -t disks < <(collect_disks)
  mapfile -t procs < <(collect_top_procs)

  # ------------------------------------------------------------ evaluate
  evaluate CPU "$cpu" "$CPU_WARN"
  evaluate Memory "$mem_pct" "$MEM_WARN"
  local line pct mount size used
  for line in "${disks[@]}"; do
    read -r pct mount size used <<<"$line"
    evaluate "Disk $mount" "$pct" "$DISK_WARN"
  done
  if ge "$load_per_core" "$LOAD_WARN"; then
    flag WARNING "Load average ${load1} (${load_per_core}/core) >= threshold ${LOAD_WARN}/core"
  fi

  local status_text
  case $STATUS in 0) status_text=OK ;; 1) status_text=WARNING ;; *) status_text=CRITICAL ;; esac

  # ------------------------------------------------------------ render
  local report
  if [[ $OUTPUT_JSON == true ]]; then
    local disks_json="" procs_json="" warns_json="" sep="" pid user pmem rss comm w
    for line in "${disks[@]}"; do
      read -r pct mount size used <<<"$line"
      disks_json+="${sep}{\"mount\":\"$(json_escape "$mount")\",\"used_percent\":$pct,\"size_kb\":$size,\"used_kb\":$used}"
      sep=","
    done
    sep=""
    for line in "${procs[@]}"; do
      read -r pid user pmem rss comm <<<"$line"
      procs_json+="${sep}{\"pid\":$pid,\"user\":\"$(json_escape "$user")\",\"mem_percent\":$pmem,\"rss_kb\":$rss,\"command\":\"$(json_escape "$comm")\"}"
      sep=","
    done
    sep=""
    for w in "${WARNINGS[@]}"; do
      warns_json+="${sep}\"$(json_escape "$w")\""
      sep=","
    done
    report="{\"timestamp\":\"$ts\",\"host\":\"$(json_escape "$host")\",\"status\":\"$status_text\",\"exit_code\":$STATUS,"
    report+="\"cpu\":{\"used_percent\":$cpu,\"cores\":$cores},"
    report+="\"memory\":{\"used_percent\":$mem_pct,\"used_mb\":$mem_used,\"total_mb\":$mem_total},"
    report+="\"load_average\":{\"1m\":$load1,\"5m\":$load5,\"15m\":$load15,\"per_core_1m\":$load_per_core},"
    report+="\"disks\":[${disks_json}],\"top_processes\":[${procs_json}],\"warnings\":[${warns_json}]}"
  else
    report=$(
      echo "===== $ts  $host  status=$status_text ====="
      printf 'CPU:     %s%% (%s cores)\n' "$cpu" "$cores"
      printf 'Memory:  %s%% (%s / %s MiB)\n' "$mem_pct" "$mem_used" "$mem_total"
      printf 'Load:    %s %s %s (%s per core)\n' "$load1" "$load5" "$load15" "$load_per_core"
      echo "Disks:"
      for line in "${disks[@]}"; do
        read -r pct mount size used <<<"$line"
        printf '  %-30s %3s%%\n' "$mount" "$pct"
      done
      echo "Top 5 processes by memory:"
      printf '  %-8s %-12s %6s %10s  %s\n' PID USER %MEM RSS_KB COMMAND
      for line in "${procs[@]}"; do
        # shellcheck disable=SC2086 # intentional word splitting of ps columns
        printf '  %-8s %-12s %6s %10s  %s\n' $line
      done
    )
  fi

  rotate_log
  printf '%s\n' "$report" >>"$LOG_FILE"
  if ((${#WARNINGS[@]} > 0)) && [[ $OUTPUT_JSON == false ]]; then
    printf '%s\n' "${WARNINGS[@]}" >>"$LOG_FILE"
  fi

  [[ $QUIET == true ]] || printf '%s\n' "$report"
  if ((${#WARNINGS[@]} > 0)); then
    # Warnings go to stderr in JSON mode so stdout stays machine-parseable.
    if [[ $OUTPUT_JSON == true ]]; then
      printf '%s\n' "${WARNINGS[@]}" >&2
    else
      printf '%s\n' "${WARNINGS[@]}"
    fi
  fi

  notify_webhook "$status_text"
  # exit (not return) so a non-zero status is not mistaken for a failure by the ERR trap.
  exit "$STATUS"
}

main "$@"
