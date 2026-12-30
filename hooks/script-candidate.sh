#!/bin/bash
# PostToolUse — repetition detector.
#
# Normalises each Bash command into a "shape" (quoted values, variables, paths and
# numbers stripped), counts how often that shape has run on this machine, and nudges
# once when it crosses the threshold. Implements the script-first rule: if you have done it
# twice, script it. The twice-rule previously depended on someone noticing.
#
# Costs nothing in context until it fires, and fires at most twice per shape.
# Stores shapes, never commands: the normalisation that makes a shape is also what
# removes anything that could carry a credential.
#
# Tune with: COST_ROUTING_SHAPE_AT, COST_ROUTING_SHAPE_AGAIN, COST_ROUTING_SHAPE_LOG, COST_ROUTING_SHAPE_OFF
set -uo pipefail

[ -n "${COST_ROUTING_SHAPE_OFF:-}" ] && exit 0

AT=${COST_ROUTING_SHAPE_AT:-3}
AGAIN=${COST_ROUTING_SHAPE_AGAIN:-10}
DATA=${COST_ROUTING_DATA:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cost-routing}
LOG=${COST_ROUTING_SHAPE_LOG:-$DATA/telemetry/shapes.tsv}
MAXLINES=${COST_ROUTING_SHAPE_MAXLINES:-20000}

IN=$(cat)
TOOL=$(printf '%s' "$IN" | jq -r '.tool_name // empty' 2>/dev/null) || exit 0
[ "$TOOL" = "Bash" ] || exit 0
CMD=$(printf '%s' "$IN" | jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -z "$CMD" ] && exit 0

# Already scripted, or one of ours: there is nothing left to suggest.
case "$CMD" in
  *.claude/scripts/*|*ctx-usage*) exit 0 ;;
esac

# Normalise to a shape. Order matters: quoted strings go first, so a credential that
# was passed as a literal is gone before any later rule can preserve part of it.
# Word boundaries are written as (^|[^A-Za-z0-9_]) rather than \b, which BSD sed does
# not support — with \b the number and hex rules silently matched nothing on macOS.
# Each is applied twice because the trailing boundary is consumed, which would
# otherwise skip the second of two adjacent matches.
SHAPE=$(printf '%s' "$CMD" \
  | tr '\n' ';' \
  | sed -E \
      -e "s/'[^']*'/Q/g" \
      -e 's/"[^"]*"/Q/g' \
      -e 's/\$\{?[A-Za-z_][A-Za-z0-9_]*\}?/V/g' \
      -e 's/([A-Za-z_][A-Za-z0-9_]*)=[^ ;|&)]+/\1=Q/g' \
      -e 's#^\./([A-Za-z0-9_.-]+)#@EXE@\1#' \
      -e 's#(^| )[^ ;|&]*/[^ ;|&]*#\1P#g' \
      -e 's#@EXE@#./#' \
      -e 's/(^|[^A-Za-z0-9_])[0-9a-fA-F]{12,}([^A-Za-z0-9_]|$)/\1T\2/g' \
      -e 's/(^|[^A-Za-z0-9_])[0-9a-fA-F]{12,}([^A-Za-z0-9_]|$)/\1T\2/g' \
      -e 's/(^|[^A-Za-z0-9_])[0-9]+([^A-Za-z0-9_]|$)/\1N\2/g' \
      -e 's/(^|[^A-Za-z0-9_])[0-9]+([^A-Za-z0-9_]|$)/\1N\2/g' \
      -e 's/[[:space:]]+/ /g' \
      -e 's/^ +//' -e 's/ +$//')

[ -z "$SHAPE" ] && exit 0

# Not worth scripting: navigation, printing, and anything too small to have a body.
HEAD=${SHAPE%% *}
case "$HEAD" in
  cd|ls|pwd|echo|clear|which|command|true|false|exit|printf|wc|file|date|whoami) exit 0 ;;
esac
[ "${#SHAPE}" -lt 12 ] && exit 0
case "$SHAPE" in *' '*) ;; *) exit 0 ;; esac   # single token, nothing to script

HASH=$(printf '%s' "$SHAPE" | shasum -a 256 2>/dev/null | cut -c1-12)
[ -z "$HASH" ] && exit 0

mkdir -p "$(dirname "$LOG")" 2>/dev/null || exit 0
printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$HASH" "$SHAPE" >> "$LOG" 2>/dev/null || exit 0

N=$(cut -f2 "$LOG" 2>/dev/null | grep -cx -- "$HASH" 2>/dev/null) || N=0

# Keep the ledger bounded. Done after counting, so a rotation never inflates a count.
LINES=$(wc -l < "$LOG" 2>/dev/null || echo 0)
if [ "$LINES" -gt "$MAXLINES" ] 2>/dev/null; then
  tail -n "$((MAXLINES / 2))" "$LOG" > "$LOG.rot" 2>/dev/null && mv "$LOG.rot" "$LOG" 2>/dev/null
fi

if [ "$N" -eq "$AT" ] || [ "$N" -eq "$AGAIN" ]; then
  jq -cn --arg s "$SHAPE" --arg n "$N" \
    '{hookSpecificOutput:{hookEventName:"PostToolUse",
      additionalContext:("SCRIPT CANDIDATE — this command shape has now run " + $n
        + " times on this machine: " + $s
        + " — if it is deterministic and you are only plumbing (fetch, transform, filter, render), move it into the project .claude/scripts/, and have it write a file and print a path rather than a body. If the judgement differs every run, ignore this: it fires at most twice per shape.")}}'
fi

exit 0
