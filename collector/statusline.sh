#!/usr/bin/env bash
# Claude Code statusline: prints the usage line and saves what it was given.
#
# Claude Code hands this script the account limits it got from the last API
# reply, so the numbers cost no request of our own and follow every reply. The
# macOS app reads the snapshot file; the backend push is for the ESP32 display.
set -uo pipefail

CONFIG_FILE="${TOKESP_CONFIG:-$HOME/.config/tokesp/config.sh}"
STATE_DIR="${TOKESP_STATE_DIR:-$HOME/.cache/tokesp}"
LAST_SENT_FILE="$STATE_DIR/last-sent"
SNAPSHOT_FILE="$STATE_DIR/claude-statusline.json"
SESSIONS_DIR="$STATE_DIR/claude-sessions"
# shellcheck source=/dev/null
[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

input=$(cat)
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

build_payload() {
  printf '%s' "$input" | jq -c \
    --arg src "$(hostname -s)" \
    --argjson now "$(date +%s)" \
    -f "$script_dir/payload.jq" 2>/dev/null
}

# No limits in this reply (no API response yet, or a client such as the VS Code
# extension that sends only the context): keep the data we already have. The
# backend replaces the whole snapshot, so a context-only push erases the limits.
has_data() {
  printf '%s' "$1" | jq -e '.windows | length > 0' >/dev/null
}

# What makes the data new: the values, or another reply in this session. The
# statusline also re-renders on its own, and those renders carry no new data.
fingerprint() {
  printf '%s %s' \
    "$(printf '%s' "$1" | jq -c 'del(.observedAt)')" \
    "$(printf '%s' "$input" | jq -c '[.session_id // "", .cost.total_api_duration_ms // 0]')"
}

# Each session re-renders the limits of its own last reply until it gets another
# one. Several sessions run at once, so an idle one would otherwise overwrite a
# newer reading with its older (often higher) value. A session's render is new
# data only when its API time changed, or when it is still the saved reading
# (so a failed push is retried).
session_file() {
  local id
  id=$(printf '%s' "$input" | jq -r '.session_id // "none"' | tr -c 'A-Za-z0-9_-' '_')
  printf '%s/%s' "$SESSIONS_DIR" "${id:0:128}"
}

api_time() {
  printf '%s' "$input" | jq -r '.cost.total_api_duration_ms // 0'
}

is_idle_rerender() {
  [ "$(api_time)" = "$(cat "$(session_file)" 2>/dev/null)" ] \
    && [ "$1" != "$(jq -r '.fingerprint // empty' "$SNAPSHOT_FILE" 2>/dev/null)" ]
}

record_reply() {
  mkdir -p "$SESSIONS_DIR"
  api_time > "$(session_file)"
  find "$SESSIONS_DIR" -type f -mtime +7 -delete 2>/dev/null || true
}

# The app reads this file, so it is written even with no backend configured.
save_snapshot() {
  [ "$2" = "$(jq -r '.fingerprint // empty' "$SNAPSHOT_FILE" 2>/dev/null)" ] && return 0
  mkdir -p "$STATE_DIR"
  printf '%s' "$1" | jq -c --arg fp "$2" '. + {fingerprint: $fp}' > "$SNAPSHOT_FILE.tmp" \
    && mv "$SNAPSHOT_FILE.tmp" "$SNAPSHOT_FILE"
}

push_if_changed() {
  [ "$2" = "$(cat "$LAST_SENT_FILE" 2>/dev/null)" ] && return 0
  mkdir -p "$STATE_DIR"
  # Detached twice: the statusline render must never wait on the network, and
  # Claude Code cancels in-flight executions when a new update arrives. The
  # fingerprint is saved only once the backend accepts, so a failure retries.
  ( curl -fsS -m 3 -X POST "$TOKESP_URL/ingest" \
      -H "Authorization: Bearer $TOKESP_TOKEN" \
      -H 'Content-Type: application/json' \
      -d "$1" >/dev/null 2>&1 \
    && printf '%s' "$2" > "$LAST_SENT_FILE" & ) &
}

payload=$(build_payload)
if [ -n "$payload" ] && has_data "$payload"; then
  mark=$(fingerprint "$payload")
fi
if [ -n "${mark:-}" ] && ! is_idle_rerender "$mark"; then
  record_reply
  save_snapshot "$payload" "$mark"
  if [ -n "${TOKESP_URL:-}" ] && [ -n "${TOKESP_TOKEN:-}" ]; then
    push_if_changed "$payload" "$mark"
  fi
fi

printf '%s' "$input" | jq -r '
  [ (.model.display_name // "?"),
    (if .rate_limits.five_hour then "5h \(.rate_limits.five_hour.used_percentage | round)%" else empty end),
    (if .rate_limits.seven_day then "7d \(.rate_limits.seven_day.used_percentage | round)%" else empty end)
  ] | join("  ")'
