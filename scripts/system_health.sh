#!/usr/bin/env bash
#
# system_health.sh - collect basic Linux host health metrics, log them, and
# return a monitoring-friendly exit code.
#
#   0 = OK        all metrics below their warning thresholds
#   1 = WARNING   at least one metric above its warning threshold
#   2 = CRITICAL  at least one metric above its critical threshold
#   3 = UNKNOWN   invalid arguments or metrics could not be collected
#
# The 0/1/2/3 convention matches Nagios/Icinga/Sensu plugins, so the script
# can be dropped into those tools as-is. Linux only (reads /proc).
#
# Run `system_health.sh --help` for options.

# -E: ERR trap is inherited by functions, so unexpected failures exit 3.
set -Eeuo pipefail
export LC_ALL=C # predictable number formatting and sorting

readonly SCRIPT_NAME="${0##*/}"
readonly VERSION="1.0.0"

readonly EXIT_OK=0
readonly EXIT_WARNING=1
readonly EXIT_CRITICAL=2
readonly EXIT_UNKNOWN=3

# ------------------------------------------------------------------ defaults
# Every default can be overridden by a flag or by the matching env variable.
CPU_WARN="${HEALTH_CPU_WARN:-90}"
CPU_CRIT="${HEALTH_CPU_CRIT:-95}"
MEM_WARN="${HEALTH_MEM_WARN:-85}"
MEM_CRIT="${HEALTH_MEM_CRIT:-95}"
DISK_WARN="${HEALTH_DISK_WARN:-80}"
DISK_CRIT="${HEALTH_DISK_CRIT:-90}"
LOAD_WARN="${HEALTH_LOAD_WARN:-1.5}" # 1-minute load average per CPU core
LOAD_CRIT="${HEALTH_LOAD_CRIT:-3.0}"
LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_LOG_BYTES="${HEALTH_MAX_LOG_BYTES:-1048576}" # rotate at 1 MiB
KEEP_LOGS="${HEALTH_KEEP_LOGS:-5}"
SAMPLE_SECONDS="${HEALTH_SAMPLE_SECONDS:-1}"
WEBHOOK_URL="${HEALTH_WEBHOOK_URL:-}" # Slack or Discord incoming webhook
OUTPUT_JSON=false
QUIET=false

# ------------------------------------------------------------------- helpers
usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Collect CPU, memory, disk, load average and top processes; append a
timestamped entry to a log file; exit 0 (OK), 1 (WARNING), 2 (CRITICAL)
or 3 (UNKNOWN).

Thresholds (percent unless noted; warning / critical):
  --cpu PCT              CPU usage warning threshold          (default ${CPU_WARN})
  --cpu-crit PCT         CPU usage critical threshold         (default ${CPU_CRIT})
  --mem PCT              Memory usage warning threshold       (default ${MEM_WARN})
  --mem-crit PCT         Memory usage critical threshold      (default ${MEM_CRIT})
  --disk PCT             Disk usage warning, per filesystem   (default ${DISK_WARN})
  --disk-crit PCT        Disk usage critical, per filesystem  (default ${DISK_CRIT})
  --load N               1-min load per CPU core, warning     (default ${LOAD_WARN})
  --load-crit N          1-min load per CPU core, critical    (default ${LOAD_CRIT})

Output and logging:
  --json                 Print a single JSON object (JSON Lines in the log file)
  --log-file PATH        Log file to append to               (default ${LOG_FILE})
  --max-log-size BYTES   Rotate the log when it exceeds this (default ${MAX_LOG_BYTES})
  --keep N               Rotated log files to keep           (default ${KEEP_LOGS})
  --sample SECONDS       CPU sampling window                 (default ${SAMPLE_SECONDS})
  -q, --quiet            No stdout output; log file and exit code only
  -V, --version          Print version and exit
  -h, --help             Show this help and exit

Environment:
  HEALTH_WEBHOOK_URL     Slack or Discord incoming-webhook URL. When set, a
                         message is posted whenever the overall status changes
                         (e.g. OK -> WARNING, CRITICAL -> OK), not on every run.
  HEALTH_*               Each option above has an env equivalent, e.g.
                         HEALTH_DISK_WARN=75 or HEALTH_LOG_FILE=/var/log/x.log.

Examples:
  ${SCRIPT_NAME}
  ${SCRIPT_NAME} --disk 80 --cpu 90 --mem 85
  ${SCRIPT_NAME} --json --log-file /var/log/system-health/health_log.txt | jq .
EOF
}

die() { # usage/config errors -> UNKNOWN
  printf '%s: %s\n' "${SCRIPT_NAME}" "$*" >&2
  printf "Try '%s --help' for more information.\n" "${SCRIPT_NAME}" >&2
  exit "${EXIT_UNKNOWN}"
}

on_error() { # unexpected command failure under `set -e` -> UNKNOWN
  local rc=$? line=$1
  printf '[UNKNOWN] %s: unexpected error (exit %d) at line %d\n' "${SCRIPT_NAME}" "${rc}" "${line}" >&2
  exit "${EXIT_UNKNOWN}"
}
trap 'on_error ${LINENO}' ERR

is_number() { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }
is_integer() { [[ $1 =~ ^[0-9]+$ ]]; }

# Float comparison without bc: gt 85.3 80 -> true
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

json_escape() { # minimal JSON string escaping for values we interpolate
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '%s' "${s}"
}

require_value() { # $1=flag, $2=value-or-empty
  [[ -n ${2:-} && ${2:0:1} != "-" ]] || die "option '$1' requires a value"
}

# ----------------------------------------------------------- argument parsing
parse_args() {
  while (($# > 0)); do
    case $1 in
      --cpu) require_value "$1" "${2:-}"; CPU_WARN=$2; shift 2 ;;
      --cpu-crit) require_value "$1" "${2:-}"; CPU_CRIT=$2; shift 2 ;;
      --mem) require_value "$1" "${2:-}"; MEM_WARN=$2; shift 2 ;;
      --mem-crit) require_value "$1" "${2:-}"; MEM_CRIT=$2; shift 2 ;;
      --disk) require_value "$1" "${2:-}"; DISK_WARN=$2; shift 2 ;;
      --disk-crit) require_value "$1" "${2:-}"; DISK_CRIT=$2; shift 2 ;;
      --load) require_value "$1" "${2:-}"; LOAD_WARN=$2; shift 2 ;;
      --load-crit) require_value "$1" "${2:-}"; LOAD_CRIT=$2; shift 2 ;;
      --log-file) require_value "$1" "${2:-}"; LOG_FILE=$2; shift 2 ;;
      --max-log-size) require_value "$1" "${2:-}"; MAX_LOG_BYTES=$2; shift 2 ;;
      --keep) require_value "$1" "${2:-}"; KEEP_LOGS=$2; shift 2 ;;
      --sample) require_value "$1" "${2:-}"; SAMPLE_SECONDS=$2; shift 2 ;;
      --json) OUTPUT_JSON=true; shift ;;
      -q | --quiet) QUIET=true; shift ;;
      -V | --version) printf '%s %s\n' "${SCRIPT_NAME}" "${VERSION}"; exit "${EXIT_OK}" ;;
      -h | --help) usage; exit "${EXIT_OK}" ;;
      *) die "unknown option: $1" ;;
    esac
  done

  local name value
  for name in CPU_WARN CPU_CRIT MEM_WARN MEM_CRIT DISK_WARN DISK_CRIT; do
    value=${!name}
    if ! is_number "${value}" || gt "${value}" 100; then
      die "${name} must be a number between 0 and 100 (got '${value}')"
    fi
  done
  for name in LOAD_WARN LOAD_CRIT SAMPLE_SECONDS; do
    is_number "${!name}" || die "${name} must be a non-negative number (got '${!name}')"
  done
  for name in MAX_LOG_BYTES KEEP_LOGS; do
    is_integer "${!name}" || die "${name} must be a non-negative integer (got '${!name}')"
  done
  # Normalise numbers (e.g. "080" -> "80") so they are valid JSON literals.
  for name in CPU_WARN CPU_CRIT MEM_WARN MEM_CRIT DISK_WARN DISK_CRIT LOAD_WARN LOAD_CRIT; do
    printf -v "${name}" '%s' "$(awk -v v="${!name}" 'BEGIN { print v + 0 }')"
  done
  gt "${CPU_WARN}" "${CPU_CRIT}" && die "--cpu must not exceed --cpu-crit"
  gt "${MEM_WARN}" "${MEM_CRIT}" && die "--mem must not exceed --mem-crit"
  gt "${DISK_WARN}" "${DISK_CRIT}" && die "--disk must not exceed --disk-crit"
  gt "${LOAD_WARN}" "${LOAD_CRIT}" && die "--load must not exceed --load-crit"
  return 0
}

check_dependencies() {
  [[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] || die "/proc is not readable (Linux only)"
  local cmd
  for cmd in awk df ps nproc date hostname; do
    command -v "${cmd}" >/dev/null 2>&1 || die "required command not found: ${cmd}"
  done
}

# -------------------------------------------------------------- collectors
# CPU usage over a short window: 100 * (1 - idle_delta / total_delta), where
# idle includes iowait. A single /proc/stat read would give the average
# since boot, which is useless for alerting.
collect_cpu() {
  local -a a b
  IFS=' ' read -r -a a < <(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $5+$6}' /proc/stat)
  sleep "${SAMPLE_SECONDS}"
  IFS=' ' read -r -a b < <(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $5+$6}' /proc/stat)
  CPU_PCT=$(awk -v t="$((b[0] - a[0]))" -v i="$((b[1] - a[1]))" \
    'BEGIN { printf "%.1f", (t > 0) ? 100 * (t - i) / t : 0 }')
}

# MemAvailable (kernel >= 3.14) accounts for reclaimable cache, so "used"
# reflects real memory pressure rather than page-cache usage.
collect_memory() {
  read -r MEM_TOTAL_KB MEM_AVAILABLE_KB < <(awk '
    /^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2}
    END {print t, a}' /proc/meminfo)
  MEM_USED_KB=$((MEM_TOTAL_KB - MEM_AVAILABLE_KB))
  MEM_PCT=$(awk -v u="${MEM_USED_KB}" -v t="${MEM_TOTAL_KB}" 'BEGIN { printf "%.1f", 100 * u / t }')
}

collect_load() {
  read -r LOAD1 LOAD5 LOAD15 _ < /proc/loadavg
  CPU_CORES=$(nproc)
  LOAD_PER_CORE=$(awk -v l="${LOAD1}" -v c="${CPU_CORES}" 'BEGIN { printf "%.2f", l / c }')
}

# All real mounted filesystems. Pseudo/ephemeral types are excluded, and df
# runs under `timeout` so a hung NFS mount cannot hang the whole script.
# Output lines: "<use%>\t<size_kb>\t<used_kb>\t<fstype>\t<mountpoint>"
collect_disks() {
  local df_out
  df_out=$(timeout 10 df -P -T -k \
    -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs -x proc -x sysfs \
    -x cgroup -x cgroup2 -x devpts -x mqueue -x nsfs -x tracefs -x fuse.portal 2>/dev/null) || true
  DISKS=$(awk 'NR > 1 && $3 > 0 {
      pct = $6; sub(/%/, "", pct)
      mp = $7; for (i = 8; i <= NF; i++) mp = mp " " $i   # mount points with spaces
      printf "%s\t%s\t%s\t%s\t%s\n", pct, $3, $4, $2, mp
    }' <<<"${df_out}" | sort -t $'\t' -k5,5 -u)
  [[ -n ${DISKS} ]] || die "could not read any filesystem usage from df"
}

# Top 5 processes by resident memory.
# Output lines: "<pid>\t<user>\t<%mem>\t<rss_kb>\t<command>"
collect_top_processes() {
  TOP_PROCS=$(ps -eo pid=,user:32=,pmem=,rss=,comm= --sort=-rss 2>/dev/null |
    awk 'NR <= 5 { cmd = $5; for (i = 6; i <= NF; i++) cmd = cmd " " $i
                   printf "%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, cmd }')
}

# ---------------------------------------------------------------- evaluation
STATUS_CODE=${EXIT_OK}
declare -a ALERTS=() # "LEVEL|message"

raise() { # $1=WARNING|CRITICAL, $2=message
  ALERTS+=("$1|$2")
  if [[ $1 == CRITICAL ]]; then
    STATUS_CODE=${EXIT_CRITICAL}
  elif ((STATUS_CODE < EXIT_WARNING)); then
    STATUS_CODE=${EXIT_WARNING}
  fi
}

check() { # $1=label, $2=value, $3=warn, $4=crit, $5=unit
  if gt "$2" "$4"; then
    raise CRITICAL "$1 is $2$5 (critical threshold $4$5)"
  elif gt "$2" "$3"; then
    raise WARNING "$1 is $2$5 (warning threshold $3$5)"
  fi
}

evaluate() {
  check "CPU usage" "${CPU_PCT}" "${CPU_WARN}" "${CPU_CRIT}" "%"
  check "Memory usage" "${MEM_PCT}" "${MEM_WARN}" "${MEM_CRIT}" "%"
  check "Load average (1m) per core" "${LOAD_PER_CORE}" "${LOAD_WARN}" "${LOAD_CRIT}" ""
  local pct size used fstype mount
  while IFS=$'\t' read -r pct size used fstype mount; do
    check "Disk usage on ${mount}" "${pct}" "${DISK_WARN}" "${DISK_CRIT}" "%"
  done <<<"${DISKS}"
}

status_name() {
  case $1 in
    "${EXIT_OK}") echo OK ;;
    "${EXIT_WARNING}") echo WARNING ;;
    "${EXIT_CRITICAL}") echo CRITICAL ;;
    *) echo UNKNOWN ;;
  esac
}

# ------------------------------------------------------------------ rendering
render_json() {
  local first pct size used fstype mount pid user pmem rss cmd level msg
  printf '{"timestamp":"%s","host":"%s","status":"%s","exit_code":%d,' \
    "${TIMESTAMP}" "$(json_escape "${HOST}")" "$(status_name "${STATUS_CODE}")" "${STATUS_CODE}"
  printf '"cpu":{"usage_pct":%s,"cores":%d,"warn":%s,"crit":%s},' \
    "${CPU_PCT}" "${CPU_CORES}" "${CPU_WARN}" "${CPU_CRIT}"
  printf '"memory":{"usage_pct":%s,"total_kb":%d,"used_kb":%d,"available_kb":%d,"warn":%s,"crit":%s},' \
    "${MEM_PCT}" "${MEM_TOTAL_KB}" "${MEM_USED_KB}" "${MEM_AVAILABLE_KB}" "${MEM_WARN}" "${MEM_CRIT}"
  printf '"load":{"1m":%s,"5m":%s,"15m":%s,"per_core_1m":%s,"warn":%s,"crit":%s},' \
    "${LOAD1}" "${LOAD5}" "${LOAD15}" "${LOAD_PER_CORE}" "${LOAD_WARN}" "${LOAD_CRIT}"

  printf '"disks":['
  first=true
  while IFS=$'\t' read -r pct size used fstype mount; do
    ${first} || printf ','
    first=false
    printf '{"mount":"%s","fstype":"%s","usage_pct":%s,"size_kb":%s,"used_kb":%s}' \
      "$(json_escape "${mount}")" "$(json_escape "${fstype}")" "${pct}" "${size}" "${used}"
  done <<<"${DISKS}"
  printf '],"disk_thresholds":{"warn":%s,"crit":%s},' "${DISK_WARN}" "${DISK_CRIT}"

  printf '"top_processes_by_memory":['
  first=true
  while IFS=$'\t' read -r pid user pmem rss cmd; do
    [[ -n ${pid} ]] || continue
    ${first} || printf ','
    first=false
    printf '{"pid":%s,"user":"%s","mem_pct":%s,"rss_kb":%s,"command":"%s"}' \
      "${pid}" "$(json_escape "${user}")" "${pmem}" "${rss}" "$(json_escape "${cmd}")"
  done <<<"${TOP_PROCS}"

  printf '],"alerts":['
  first=true
  for alert in "${ALERTS[@]}"; do
    level=${alert%%|*}
    msg=${alert#*|}
    ${first} || printf ','
    first=false
    printf '{"level":"%s","message":"%s"}' "${level}" "$(json_escape "${msg}")"
  done
  printf ']}\n'
}

render_text() {
  local pct size used fstype mount pid user pmem rss cmd
  printf '=== System health: %s @ %s - %s ===\n' "${HOST}" "${TIMESTAMP}" "$(status_name "${STATUS_CODE}")"
  printf 'CPU usage    : %s%% (%s cores, sampled over %ss)\n' "${CPU_PCT}" "${CPU_CORES}" "${SAMPLE_SECONDS}"
  printf 'Memory usage : %s%% (%d MiB used of %d MiB)\n' "${MEM_PCT}" \
    "$((MEM_USED_KB / 1024))" "$((MEM_TOTAL_KB / 1024))"
  printf 'Load average : %s %s %s (1m per core: %s)\n' "${LOAD1}" "${LOAD5}" "${LOAD15}" "${LOAD_PER_CORE}"
  printf 'Disk usage   :\n'
  while IFS=$'\t' read -r pct size used fstype mount; do
    printf '  %-28s %-6s %4s%%  (%d GiB of %d GiB)\n' "${mount}" "${fstype}" "${pct}" \
      "$((used / 1048576))" "$((size / 1048576))"
  done <<<"${DISKS}"
  printf 'Top 5 processes by memory:\n'
  printf '  %-8s %-12s %6s %10s  %s\n' PID USER '%MEM' 'RSS(MiB)' COMMAND
  while IFS=$'\t' read -r pid user pmem rss cmd; do
    [[ -n ${pid} ]] || continue
    printf '  %-8s %-12s %6s %10d  %s\n' "${pid}" "${user:0:12}" "${pmem}" "$((rss / 1024))" "${cmd}"
  done <<<"${TOP_PROCS}"
}

print_alerts() { # always human-readable; to stderr in JSON mode so stdout stays valid JSON
  local alert
  for alert in "${ALERTS[@]}"; do
    if ${OUTPUT_JSON}; then
      printf '[%s] %s\n' "${alert%%|*}" "${alert#*|}" >&2
    else
      printf '[%s] %s\n' "${alert%%|*}" "${alert#*|}"
    fi
  done
}

# Compact single-line summary for the text log (greppable, one line per run).
log_line() {
  local disks_summary
  disks_summary=$(awk -F '\t' '{printf "%s%s=%s%%", (NR > 1 ? "," : ""), $5, $1}' <<<"${DISKS}")
  printf '%s host=%s status=%s cpu=%s%% mem=%s%% load=%s/%s/%s cores=%s disks=%s top_mem=%s\n' \
    "${TIMESTAMP}" "${HOST}" "$(status_name "${STATUS_CODE}")" "${CPU_PCT}" "${MEM_PCT}" \
    "${LOAD1}" "${LOAD5}" "${LOAD15}" "${CPU_CORES}" "${disks_summary}" \
    "$(awk -F '\t' '{printf "%s%s(%s%%)", (NR > 1 ? "," : ""), $5, $3}' <<<"${TOP_PROCS}")"
  local alert
  for alert in "${ALERTS[@]}"; do
    printf '%s [%s] %s\n' "${TIMESTAMP}" "${alert%%|*}" "${alert#*|}"
  done
}

# ------------------------------------------------------ log file + rotation
# Size-based rotation: health_log.txt -> .1 -> .2 ... -> .KEEP (oldest is
# overwritten). Done by the script itself so it works without logrotate.
rotate_log() {
  [[ -f ${LOG_FILE} ]] || return 0
  local size
  size=$(wc -c <"${LOG_FILE}")
  ((size >= MAX_LOG_BYTES)) || return 0
  if ((KEEP_LOGS == 0)); then
    : >"${LOG_FILE}"
    return 0
  fi
  local i
  for ((i = KEEP_LOGS - 1; i >= 1; i--)); do
    [[ -f ${LOG_FILE}.${i} ]] && mv -f -- "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
  done
  mv -f -- "${LOG_FILE}" "${LOG_FILE}.1"
}

write_log() { # $1=content
  local dir
  dir=$(dirname -- "${LOG_FILE}")
  [[ -d ${dir} ]] || mkdir -p -- "${dir}"
  # Serialise concurrent runs (e.g. overlapping cron jobs) around rotation.
  if command -v flock >/dev/null 2>&1; then
    exec 9>>"${LOG_FILE}.lock"
    flock -w 10 9 || {
      printf '%s: could not lock %s.lock\n' "${SCRIPT_NAME}" "${LOG_FILE}" >&2
      return 0
    }
  fi
  rotate_log
  printf '%s' "$1" >>"${LOG_FILE}"
}

# ------------------------------------------------------------- notification
# Notify only on status transitions to avoid paging every 5 minutes for the
# same condition. Last status is kept next to the log file.
notify() {
  [[ -n ${WEBHOOK_URL} ]] || return 0
  local state_file="${LOG_FILE}.state" previous current text payload alert
  current=$(status_name "${STATUS_CODE}")
  previous=$(cat -- "${state_file}" 2>/dev/null || echo OK)
  printf '%s\n' "${current}" >"${state_file}"
  [[ ${current} != "${previous}" ]] || return 0
  command -v curl >/dev/null 2>&1 || {
    echo "${SCRIPT_NAME}: curl not found, skipping webhook" >&2
    return 0
  }

  # Discord wants "content" and **bold**; Slack wants "text" and *bold*.
  local field=text bold='*'
  if [[ ${WEBHOOK_URL} == *discord.com/api/webhooks* || ${WEBHOOK_URL} == *discordapp.com/api/webhooks* ]]; then
    field=content bold='**'
  fi
  text="${bold}${HOST}${bold} health changed ${previous} -> ${current}"
  for alert in "${ALERTS[@]}"; do
    text+=$'\n'"[${alert%%|*}] ${alert#*|}"
  done
  payload=$(printf '{"%s":"%s"}' "${field}" "$(json_escape "${text}")")
  # The URL goes in on stdin as curl config, so the webhook token never
  # shows up in `ps` output for other users on the host.
  curl -fsS --max-time 10 --retry 2 -H 'Content-Type: application/json' \
    -d "${payload}" --config - <<<"url = \"${WEBHOOK_URL}\"" >/dev/null ||
    echo "${SCRIPT_NAME}: webhook delivery failed (status unaffected)" >&2
}

# ---------------------------------------------------------------------- main
main() {
  parse_args "$@"
  check_dependencies

  TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  HOST=$(hostname)
  collect_cpu
  collect_memory
  collect_load
  collect_disks
  collect_top_processes
  evaluate

  local json=""
  if ${OUTPUT_JSON}; then
    json=$(render_json)
    write_log "${json}"$'\n'
    ${QUIET} || printf '%s\n' "${json}"
  else
    write_log "$(log_line)"$'\n'
    ${QUIET} || render_text
  fi
  ${QUIET} || print_alerts
  notify
  # `exit` (not `return`) so a non-zero health status is not mistaken for
  # a script failure by the ERR trap.
  exit "${STATUS_CODE}"
}

# Allow `source system_health.sh` (e.g. from tests) without running main.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
