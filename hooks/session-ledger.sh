#!/bin/bash
# SessionEnd — one light ledger line per session.
#
# Deliberately cheap: records the final context size from the tail of the transcript,
# and walks the whole transcript only when the tail holds no usage. Full accounting is `ctx-usage`, run on demand.
set -uo pipefail
umask 077

DATA=${COST_ROUTING_DATA:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cost-routing}

IN=$(cat)
# The id is checked inside jq, where an odd character is still visible. One that is
# not a plain id is recorded as "unknown" and cleans up nothing.
SID=$(printf '%s' "$IN" | jq -r '.session_id | if type == "string" and test("\\A[A-Za-z0-9_-]{1,200}\\z") then . else "" end' 2>/dev/null) || SID=""
TRANSCRIPT=$(printf '%s' "$IN" | jq -r '.transcript_path // empty' 2>/dev/null)
CWD=$(printf '%s' "$IN" | jq -r '.cwd // "unknown"' 2>/dev/null)

FINAL=0; SIZE=0
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  SIZE=$(wc -c < "$TRANSCRIPT" 2>/dev/null | tr -d ' ')
  # The last entry that carries real usage. Read line by line so that a cut-off or odd
  # line is skipped, not fatal; entries with no tokens (placeholders) are skipped too.
  last_usage() {
    jq -Rr 'def n: if type == "number" and . >= 0 and . < 1e12 then floor else 0 end; fromjson? | select(type == "object") | .message? | select(type == "object") | .usage?
              | select(type == "object")
              | ((.input_tokens | n) + (.cache_creation_input_tokens | n) + (.cache_read_input_tokens | n))
              | select(. > 0)' 2>/dev/null | tail -n 1
  }
  FINAL=$(tail -n 400 "$TRANSCRIPT" 2>/dev/null | last_usage) || FINAL=0
  # A long run of lines with no usage at the end: read the whole transcript instead.
  [ -n "$FINAL" ] || FINAL=$(last_usage < "$TRANSCRIPT") || FINAL=0
fi
case "$FINAL" in ''|*[!0-9]*) FINAL=0 ;; esac

LEDGER="$DATA/telemetry/budget.jsonl"
# COST_ROUTING_LEDGER_OFF stops the ledger line only; the clean-up below always runs.
[ -z "${COST_ROUTING_LEDGER_OFF:-}" ] && mkdir -p "$(dirname "$LEDGER")" 2>/dev/null &&
jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg sid "${SID:-unknown}" --arg cwd "$CWD" \
       --argjson final "${FINAL:-0}" --argjson size "${SIZE:-0}" \
  '{ts:$ts, event:"session_end", session:$sid, cwd:$cwd,
    final_context:$final, transcript_bytes:$size}' \
  >> "$LEDGER" 2>/dev/null

[ -f "$LEDGER" ] && chmod 600 "$LEDGER" 2>/dev/null

# The one-writer guard's state for this session is no longer needed. Only for a plain
# id: an empty or odd value must never widen what gets removed.
case "$SID" in
  ''|*[!A-Za-z0-9_-]*) ;;
  *) rm -rf "$DATA/state/dispatch/$SID" "$DATA/state/dispatch/$SID.manifest" \
            "$DATA/state/dispatch/$SID.lock" 2>/dev/null ;;
esac
exit 0
