#!/bin/bash
# PostToolUse — repetition detector.
#
# Reduces each Bash command to a "shape", counts how often that shape has run on this
# machine, and adds a note once when it crosses the threshold. Implements the
# script-first rule: if you have done it twice, script it.
#
# What a shape keeps, and nothing else: the program name, one subcommand for a short
# list of well-known tools, and the NAMES of flags. Every other argument, quoted or
# not, becomes a placeholder. Only the first line of a command is looked at, and
# anything after a here-document marker is dropped. This is deliberately coarse: an
# argument can be a password, and a rule that tries to tell values apart will miss one.
#
# Costs nothing in context until it fires, and fires at most twice per shape.
#
# Tune with: COST_ROUTING_SHAPE_AT, COST_ROUTING_SHAPE_AGAIN, COST_ROUTING_SHAPE_LOG, COST_ROUTING_SHAPE_OFF
set -uo pipefail
umask 077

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

# 1. First logical line only (lines ending in a backslash are joined).
# 2. Drop everything from a here-document marker on.
# 3. Quoted strings become Q, redirections are removed, separators get spaces.
# 4. Tokens are then rebuilt one by one, keeping only what the header lists.
SHAPE=$(printf '%s\n' "$CMD" \
  | awk '{ buf = (buf == "" ? $0 : buf " " $0)
           if (buf ~ /\\$/) { sub(/\\$/, "", buf); next }
           print buf; done = 1; exit }
         END { if (!done && buf != "") print buf }' \
  | sed -E \
      -e 's/<<.*$//' \
      -e "s/'[^']*'/ Q /g" \
      -e 's/"[^"]*"/ Q /g' \
      -e 's/[0-9]*[<>]+&?[^ ;|&]*/ /g' \
      -e 's/[|;&]+/ & /g' \
  | awk '
      function emit(w) { if (w == "A" && last == "A") return
                         out = out (out == "" ? "" : " ") w; last = w }
      BEGIN { n = split("git gh npm npx yarn pnpm docker kubectl cargo go brew pip pip3 make terraform aws gcloud az claude bundle pod adb flutter dart swift mvn dotnet helm apt apt-get systemctl gradle gradlew", s, " ")
              for (i = 1; i <= n; i++) has_sub[s[i]] = 1 }
      { n = split($0, t, /[[:space:]]+/); pos = 0; prog = ""
        for (i = 1; i <= n; i++) {
          w = t[i]; if (w == "") continue
          if (w ~ /^[|;&]+$/) { emit(w); pos = 0; prog = ""; continue }
          if (w == "Q") { emit(w); continue }
          if (w ~ /^-/) {
            if (w ~ /^--[A-Za-z][A-Za-z0-9-]*=/) sub(/=.*/, "=A", w)
            else if (w ~ /^--[A-Za-z][A-Za-z0-9-]*$/) w = w
            else if (w ~ /^-[0-9]+$/) w = "-N"
            else if (w ~ /^-[A-Za-z][A-Za-z]?[A-Za-z]?[A-Za-z]?$/) w = w
            else if (w ~ /^-[A-Za-z]/) w = substr(w, 1, 2) "A"
            else w = "A"
            emit(w); continue
          }
          if (w ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { sub(/=.*/, "=A", w); emit(length(w) <= 42 ? w : "A"); continue }
          pos++
          if (pos == 1) {
            sub(/^.*\//, "", w)
            if (w ~ /^[A-Za-z0-9_.+-]+$/ && length(w) <= 30) { prog = w; emit(w) } else emit("A")
            continue
          }
          if (pos == 2 && (prog in has_sub) && w ~ /^[a-z][a-z-]+$/ && length(w) <= 20) { emit(w); continue }
          emit("A")
        }
        print out }')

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
chmod 600 "$LOG" 2>/dev/null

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
