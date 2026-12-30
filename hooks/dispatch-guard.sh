#!/bin/bash
# The one-writer rule, on the subagent dispatch tool.
#
# The rule: one writer per set of files, two agents never edit the same files
# concurrently. Two workers editing the same file is a lost edit, silently, with no
# error anywhere.
#
# So: a second CONCURRENT dispatch of an agent that can edit is denied, unless the
# session has recorded a file-ownership manifest saying who owns what. Writing that
# manifest is what the `orchestrate` skill does before it fans out.
#
# It never blocks a read-only worker (scout, architect, oracle), however many run at
# once, nor one that declares `concurrency: parallel` (digest).
#
# Events it handles:
#   PreToolUse          decide, and leave a marker for a worker that can edit
#   PostToolUse         the dispatch returned. A background worker has only been
#                       LAUNCHED at this point, so its marker is kept, under the
#                       worker's id, until that worker stops
#   SubagentStop        a worker finished: drop its marker
#   PostToolUseFailure  the dispatch failed: drop its marker
#
# FAILS OPEN on everything it cannot read: an unknown agent, an unreadable definition,
# a missing state dir, bad JSON, a lock it cannot get. A guard that cannot read its
# inputs must not be the reason a dispatch fails.
#
# Tune with: COST_ROUTING_DISPATCH_TTL, COST_ROUTING_DISPATCH_OFF
set -uo pipefail
umask 077

[ -n "${COST_ROUTING_DISPATCH_OFF:-}" ] && exit 0

# Markers older than this are assumed to belong to a dispatch that died without
# reporting back (a stopped turn, a crash, a declined permission prompt). Without a TTL
# the guard would wedge a session permanently on one lost event.
TTL=${COST_ROUTING_DISPATCH_TTL:-1800}
DATA=${COST_ROUTING_DATA:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cost-routing}
PLUGIN_NAME=${COST_ROUTING_PLUGIN_NAME:-cost-routing}
PLUGIN_ROOT=${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}

IN=$(cat)
EVENT=$(printf '%s' "$IN" | jq -r '.hook_event_name // ""' 2>/dev/null) || exit 0
SID=$(printf '%s' "$IN" | jq -r '.session_id // ""' 2>/dev/null) || exit 0
TUID=$(printf '%s' "$IN" | jq -r '.tool_use_id // ""' 2>/dev/null) || exit 0
TYPE=$(printf '%s' "$IN" | jq -r '.tool_input.subagent_type // ""' 2>/dev/null) || exit 0

# These values become file names. Anything but a plain id is refused, so an empty or
# crafted value can never point outside this session's own state.
safe_id() { case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac; return 0; }
safe_id "$SID" || exit 0
safe_id "$TUID" || TUID=""

DIR="$DATA/state/dispatch/$SID"
MANIFEST="$DATA/state/dispatch/$SID.manifest"
mkdir -p "$DIR" 2>/dev/null || exit 0

# A worker finished. Checked before the nested test below, because this event carries
# the id of the worker that stopped.
if [ "$EVENT" = "SubagentStop" ]; then
  AID=$(printf '%s' "$IN" | jq -r '.agent_id // ""' 2>/dev/null) || exit 0
  safe_id "$AID" && rm -f "$DIR/a-$AID" 2>/dev/null
  exit 0
fi

# A nested dispatch from inside a worker carries the parent's session id, so its
# marker would be counted against the parent's run. Out of scope; fail open.
NESTED=$(printf '%s' "$IN" | jq -r '.agent_id // empty' 2>/dev/null) || exit 0
[ -n "$NESTED" ] && exit 0

# Drop markers left behind by dispatches that never reported back.
if [ "$TTL" -gt 0 ] 2>/dev/null; then
  find "$DIR" -type f -mmin +$(( TTL / 60 )) -delete 2>/dev/null
fi

if [ "$EVENT" = "PostToolUse" ]; then
  [ -n "$TUID" ] || exit 0
  STATUS=$(printf '%s' "$IN" | jq -r '.tool_response.status? // ""' 2>/dev/null) || STATUS=""
  AID=$(printf '%s' "$IN" | jq -r '(.tool_response.agentId? // .tool_response.agent_id? // "")' 2>/dev/null) || AID=""
  if [ "$STATUS" = "async_launched" ] && safe_id "$AID" && [ -f "$DIR/$TUID" ]; then
    mv -f "$DIR/$TUID" "$DIR/a-$AID" 2>/dev/null   # still running: hold it until SubagentStop
  else
    rm -f "$DIR/$TUID" 2>/dev/null
  fi
  exit 0
fi

if [ "$EVENT" != "PreToolUse" ]; then          # PostToolUseFailure and anything else
  [ -n "$TUID" ] && rm -f "$DIR/$TUID" 2>/dev/null
  exit 0
fi

# ---- PreToolUse: is this agent a WRITER? -------------------------------------------
# Decided by the agent's own `tools:` frontmatter, not by a list here. A plugin agent
# is dispatched as <plugin>:<name>; a project or personal agent by its bare name.
# Another plugin's agents cannot be located from here, so they fail open.
case "$TYPE" in
  ''|*/*|*..*) exit 0 ;;   # unknown or unsafe name — fail open
esac
NAME=${TYPE##*:}
DEF=""
if [ -n "${COST_ROUTING_AGENT_DIR:-}" ]; then
  DEF="$COST_ROUTING_AGENT_DIR/$NAME.md"
else
  case "$TYPE" in
    "$PLUGIN_NAME":*) DEF="$PLUGIN_ROOT/agents/$NAME.md" ;;
    *:*) exit 0 ;;
    *) for d in "${CLAUDE_PROJECT_DIR:-$PWD}/.claude/agents" \
                "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/agents" \
                "$PLUGIN_ROOT/agents"; do
         [ -f "$d/$NAME.md" ] && { DEF="$d/$NAME.md"; break; }
       done ;;
  esac
fi

if [ -n "$DEF" ] && [ -f "$DEF" ]; then
  # Frontmatter only: stop at the closing delimiter so prose in the body cannot make a
  # read-only agent look like a writer.
  FM=$(awk 'NR==1 && $0!="---"{exit 1} NR>1 && $0=="---"{exit 0} {print}' "$DEF" 2>/dev/null) || exit 0
  # No `tools:` line means the agent inherits every tool, editing included.
  if printf '%s\n' "$FM" | grep -qiE '^tools:'; then
    printf '%s\n' "$FM" | grep -iE '^tools:' | grep -qE 'Edit|Write|\*' || exit 0
  fi
  # An agent whose Write is its OUTPUT rather than a change to someone else's files
  # says so itself: `concurrency: parallel`. `digest` is the case that matters.
  printf '%s\n' "$FM" | grep -qiE '^concurrency:[[:space:]]*parallel' && exit 0
else
  # No definition file. The built-in general-purpose agents can edit; anything else
  # unknown fails open.
  case "$TYPE" in
    general-purpose|claude) ;;
    *) exit 0 ;;
  esac
fi

[ -n "$TUID" ] || exit 0   # nothing to key a marker on

# ---- count and record under a lock --------------------------------------------------
# Two dispatches sent in one message can reach this point at the same moment. Without
# the lock both would count zero and both would pass. The lock is a file created by
# bash itself with noclobber, which is an exclusive create. `mkdir` is not used: on
# some systems it reports success to both of two racing callers.
LOCK="$DIR.lock"; GOT=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do
  if ( set -o noclobber; : > "$LOCK" ) 2>/dev/null; then GOT=1; break; fi
  sleep 0.05
done
if [ "$GOT" != 1 ]; then
  # Could not get it in two seconds. Clear it if it is stale, and carry on unlocked.
  find "$LOCK" -maxdepth 0 -type f -mmin +1 -delete 2>/dev/null
fi
finish() { [ "$GOT" = 1 ] && rm -f "$LOCK" 2>/dev/null; exit 0; }

# One line per task: the worker, then the files it owns. A file listed under two
# different lines is the very collision the manifest is meant to rule out, so such a
# manifest does not count. The guard cannot see which files a worker goes on to edit;
# it can only check that the declared ownership does not overlap.
OVERLAP=""
if [ -s "$MANIFEST" ]; then
  OVERLAP=$(awk '!/^[[:space:]]*(#|$)/ { for (i = 2; i <= NF; i++) {
                   if (($i in owner) && owner[$i] != NR) dup[$i] = 1; else owner[$i] = NR } }
                 END { for (f in dup) print f }' "$MANIFEST" 2>/dev/null \
            | sort | head -5 | tr '\n' ' ')
  OVERLAP=${OVERLAP% }
  [ -z "$OVERLAP" ] && { : > "$DIR/$TUID" 2>/dev/null; finish; }
fi

INFLIGHT=$(find "$DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
case "$INFLIGHT" in ''|*[!0-9]*) finish ;; esac

if [ "$INFLIGHT" -ge 1 ] && [ -n "$OVERLAP" ]; then
  jq -cn --arg a "$TYPE" --arg m "$MANIFEST" --arg f "$OVERLAP" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny",
      permissionDecisionReason:("One writer at a time: the ownership manifest lists the same file under more than one worker (" + $f + "), so it does not settle who edits what, and dispatching " + $a + " alongside a running editor risks a lost edit. Give each file to exactly one line in " + $m + " (merge the tasks, or sequence them), then dispatch again.")}}'
  finish
fi

if [ "$INFLIGHT" -ge 1 ]; then
  jq -cn --arg a "$TYPE" --arg m "$MANIFEST" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny",
      permissionDecisionReason:("One writer at a time: a worker that can Edit or Write is already in flight, and dispatching " + $a + " alongside it risks two agents editing the same file — a lost edit, with no error anywhere (the one-writer rule). Either wait for the first to return, or decide file ownership first and record it: write one line per task (agent, then the files it owns) to " + $m + " and dispatch again. The `orchestrate` skill produces exactly that table. Read-only workers (scout, architect, oracle) and digest are never blocked, so fan those out freely.")}}'
  finish
fi

: > "$DIR/$TUID" 2>/dev/null
finish
