#!/usr/bin/env bash
set -uo pipefail

JQ_FILE="$(dirname "$0")/../codex_usage.jq"
FAILURES=0
# jq 1.7 keeps number literals as written (38.0); compare numbers by value.
NORMALIZE='walk(if type == "number" then . + 0 else . end)'

# Prints the normalized result, or JQ_ERROR when the input or the mapping is
# not valid JSON, so a broken case can never pass by comparing two empties.
run() {
  local out
  out=$(printf '%s' "$1" | jq -c --arg src "testhost" --argjson now 1800000000 -f "$JQ_FILE" 2>/dev/null \
    | jq -S -c "$NORMALIZE" 2>/dev/null) || out=""
  [ -n "$out" ] || out="JQ_ERROR"
  printf '%s' "$out"
}

expect() {
  local name="$1" actual="$2" expected
  expected=$(printf '%s' "$3" | jq -S -c "$NORMALIZE" 2>/dev/null) || expected=""
  if [ -z "$expected" ]; then
    echo "FAIL - $name (the expected value is not valid JSON)"
    FAILURES=$((FAILURES + 1))
  elif [ "$actual" = "$expected" ]; then
    echo "ok - $name"
  else
    echo "FAIL - $name"
    echo "  expected: $expected"
    echo "  actual:   $actual"
    FAILURES=$((FAILURES + 1))
  fi
}

FIVE='{"used_percent":38,"limit_window_seconds":18000,"reset_after_seconds":15733,"reset_at":1789574599}'
SEVEN='{"used_percent":54,"limit_window_seconds":604800,"reset_after_seconds":430270,"reset_at":1789989136}'
BOTH_EXPECTED='{"observedAt":1800000000,"provider":"codex","source":"testhost","windows":[{"id":"five_hour","resetsAt":1789574599,"usedPercentage":38},{"id":"seven_day","resetsAt":1789989136,"usedPercentage":54}]}'

# Inputs that embed the windows are built by jq, not by nested shell escaping.
REAL_RESPONSE=$(jq -n -c --argjson five "$FIVE" --argjson seven "$SEVEN" \
  '{plan_type: "plus", rate_limit: {allowed: true, primary_window: $five, secondary_window: $seven}, credits: {balance: "0"}}')
SWAPPED=$(jq -n -c --argjson five "$FIVE" --argjson seven "$SEVEN" \
  '{rate_limit: {primary_window: $seven, secondary_window: $five}}')
UNKNOWN_LENGTH=$(jq -n -c --argjson seven "$SEVEN" \
  '{rate_limit: {primary_window: {used_percent: 10, limit_window_seconds: 3600, reset_at: 1}, secondary_window: $seven}}')

expect "maps the real ChatGPT usage response" "$(run "$REAL_RESPONSE")" "$BOTH_EXPECTED"

expect "windows are matched by length, not by primary/secondary" "$(run "$SWAPPED")" "$BOTH_EXPECTED"

expect "unknown window length is dropped" \
  "$(run "$UNKNOWN_LENGTH")" \
  '{"observedAt":1800000000,"provider":"codex","source":"testhost","windows":[{"id":"seven_day","resetsAt":1789989136,"usedPercentage":54}]}'

expect "null percentage drops the window" \
  "$(run '{"rate_limit":{"primary_window":{"used_percent":null,"limit_window_seconds":18000,"reset_at":1},"secondary_window":null}}')" \
  '{"observedAt":1800000000,"provider":"codex","source":"testhost","windows":[]}'

expect "percentage is clamped to 0..100" \
  "$(run '{"rate_limit":{"primary_window":{"used_percent":130,"limit_window_seconds":18000,"reset_at":5}}}')" \
  '{"observedAt":1800000000,"provider":"codex","source":"testhost","windows":[{"id":"five_hour","resetsAt":5,"usedPercentage":100}]}'

expect "missing rate_limit yields an empty list" \
  "$(run '{"plan_type":"free","rate_limit":null}')" \
  '{"observedAt":1800000000,"provider":"codex","source":"testhost","windows":[]}'

# The harness itself: invalid JSON must fail, never compare equal.
if [ "$(run '{not json')" = "JQ_ERROR" ]; then
  echo "ok - invalid input is reported as an error"
else
  echo "FAIL - invalid input was not reported"
  FAILURES=$((FAILURES + 1))
fi

[ "$FAILURES" -eq 0 ] || exit 1
echo "all codex usage mapping tests passed"
