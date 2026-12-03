#!/usr/bin/env bash
# Behavioural tests for system_health.sh. Requires bash, jq. Run from anywhere:
#   scripts/tests/test_system_health.sh
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/system_health.sh"
WORK=$(mktemp -d)
trap 'rm -rf -- "${WORK:?}"' EXIT
LOG="${WORK}/health_log.txt"
PASS=0
FAIL=0

run() { # run the script, capturing exit code without tripping set -e
  local rc=0
  "${SCRIPT}" --sample 0.1 --log-file "${LOG}" "$@" >"${WORK}/out" 2>"${WORK}/err" || rc=$?
  echo "${rc}"
}

assert_eq() { # $1=description $2=expected $3=actual
  if [[ $2 == "$3" ]]; then
    PASS=$((PASS + 1))
    printf 'ok   - %s\n' "$1"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL - %s (expected %q, got %q)\n' "$1" "$2" "$3"
  fi
}

assert_eq "--help exits 0" 0 "$(run --help)"
assert_eq "unknown flag exits 3 (UNKNOWN)" 3 "$(run --nope)"
assert_eq "non-numeric threshold exits 3" 3 "$(run --cpu abc)"
assert_eq "warn above crit exits 3" 3 "$(run --disk 95 --disk-crit 90)"
assert_eq "missing flag value exits 3" 3 "$(run --mem)"

# Thresholds at 100% can never be exceeded -> OK.
assert_eq "relaxed thresholds exit 0 (OK)" 0 \
  "$(run --cpu 100 --cpu-crit 100 --mem 100 --mem-crit 100 --disk 100 --disk-crit 100 --load 1000 --load-crit 1000)"

# Root filesystem usage is > 0%, so a 0% disk warning with 100% critical
# must produce WARNING and the [WARNING] marker.
assert_eq "disk warning exits 1 (WARNING)" 1 "$(run --disk 0 --disk-crit 100 --mem 100 --mem-crit 100 --cpu 100 --cpu-crit 100 --load 1000 --load-crit 1000)"
assert_eq "[WARNING] printed" 1 "$(grep -c '^\[WARNING\] Disk usage on / ' "${WORK}/out" || true)"

assert_eq "disk critical exits 2 (CRITICAL)" 2 "$(run --disk 0 --disk-crit 0)"

# JSON output must parse and contain every required section.
run --json --cpu 100 --cpu-crit 100 --mem 100 --mem-crit 100 --disk 100 --disk-crit 100 --load 1000 --load-crit 1000 >/dev/null
assert_eq "--json emits valid JSON with all sections" true \
  "$(jq -e 'has("cpu") and has("memory") and has("load") and (.disks|length>0) and (.top_processes_by_memory|length==5) and .status=="OK"' "${WORK}/out")"
assert_eq "--json appends a JSON line to the log" true "$(tail -n1 "${LOG}" | jq -e '.status == "OK"')"

# Rotation: tiny max size and keep=2 -> never more than 2 rotated files.
for _ in 1 2 3 4; do run --quiet --max-log-size 200 --keep 2 >/dev/null; done
rotated=()
for f in "${WORK}"/health_log.txt "${WORK}"/health_log.txt.[0-9]*; do
  [[ -e ${f} ]] && rotated+=("${f##*/}")
done
assert_eq "rotation keeps at most 2 old files" "health_log.txt health_log.txt.1 health_log.txt.2" "${rotated[*]}"

assert_eq "--quiet prints nothing" "" "$(run --quiet >/dev/null; cat "${WORK}/out")"

# Webhook: a fake curl records what it was given. Messages go out only when
# the overall status changes, and the URL never appears in curl's arguments.
mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/curl" <<'EOF'
#!/usr/bin/env bash
{ printf 'ARGS %s\n' "$*"; cat; } >>"${CURL_LOG}"
EOF
chmod +x "${WORK}/bin/curl"
export CURL_LOG="${WORK}/curl.log"
: >"${CURL_LOG}"
OK_ARGS=(--cpu 100 --cpu-crit 100 --mem 100 --mem-crit 100 --disk 100 --disk-crit 100 --load 1000 --load-crit 1000)
WARN_ARGS=(--disk 0 --disk-crit 100 --mem 100 --mem-crit 100 --cpu 100 --cpu-crit 100 --load 1000 --load-crit 1000)
hook() { PATH="${WORK}/bin:${PATH}" HEALTH_WEBHOOK_URL="$1" run --log-file "${WORK}/hook.log" "${@:2}" >/dev/null; }
payload() { grep '^ARGS' "${CURL_LOG}" | sed -n "${1}p" | sed 's/^ARGS .* -d //; s/ --config -$//'; }
DISCORD=https://discord.com/api/webhooks/123/secret-token
rm -f "${WORK}/hook.log.state"
hook "${DISCORD}" "${OK_ARGS[@]}"
assert_eq "no webhook call while status stays OK" 0 "$(grep -c '^ARGS' "${CURL_LOG}" || true)"
hook "${DISCORD}" "${WARN_ARGS[@]}"
hook "${DISCORD}" "${WARN_ARGS[@]}"
assert_eq "one webhook call for OK -> WARNING, none for the repeat" 1 "$(grep -c '^ARGS' "${CURL_LOG}")"
assert_eq "Discord payload uses content with bold host" true \
  "$(payload 1 | jq -e '.content | test("^\\*\\*.+\\*\\* health changed OK -> WARNING\n\\[WARNING\\] Disk")')"
assert_eq "webhook token is not in curl's arguments" 0 "$(grep -c 'secret-token' <(grep '^ARGS' "${CURL_LOG}") || true)"
assert_eq "webhook URL is passed on stdin" 1 "$(grep -c '^url = "https://discord.com/api/webhooks/123/secret-token"$' "${CURL_LOG}")"
hook "${DISCORD}" "${OK_ARGS[@]}"
assert_eq "recovery WARNING -> OK is reported" 2 "$(grep -c '^ARGS' "${CURL_LOG}")"
rm -f "${WORK}/hook.log.state" "${CURL_LOG}"
hook https://hooks.slack.com/services/T/B/x "${WARN_ARGS[@]}"
assert_eq "Slack payload uses text" true \
  "$(payload 1 | jq -e '.text | test("^\\*[^*].+\\* health changed OK -> WARNING")')"

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
((FAIL == 0))
