#!/bin/bash
# PreToolUse + PostToolUse on the subagent dispatch tool — the one-writer rule.
#
# The rule: one writer per set of files, two agents never edit the same files
# concurrently. That rule had no enforcement, and it is the one that produces damage
# rather than cost — two workers editing the same file is a lost edit, silently, with
# no error anywhere.
#
# So: a second CONCURRENT dispatch of an agent that can Edit or Write is denied,
# unless the session has recorded a file-ownership manifest saying who owns what.
# Writing that manifest is what the `orchestrate` skill does before it fans out; a
# session that has thought about ownership is not the session this guard is for.
#
# It never blocks a read-only worker (scout, digest, architect), however many run at
# once — that is the parallelism worth having, and their output never collides.
#
# FAILS OPEN on absolutely everything: an unknown agent, an unreadable definition, a
# missing state dir, bad JSON. A guard that cannot read its inputs must not be the
# reason a dispatch fails.
#
# Tune with: COST_ROUTING_DISPATCH_TTL, COST_ROUTING_DISPATCH_OFF
set -uo pipefail

[ -n "${COST_ROUTING_DISPATCH_OFF:-}" ] && exit 0

# Markers older than this are assumed to belong to a dispatch that died without a
# PostToolUse (a stopped turn, a crash). Without a TTL the guard would wedge a session
# permanently on one lost event, which is exactly the failure mode it must not have.
TTL=${COST_ROUTING_DISPATCH_TTL:-1800}
DATA=${COST_ROUTING_DATA:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cost-routing}
PLUGIN_NAME=${COST_ROUTING_PLUGIN_NAME:-cost-routing}
PLUGIN_ROOT=${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}

IN=$(cat)
EVENT=$(printf '%s' "$IN" | jq -r '.hook_event_name // ""' 2>/dev/null) || exit 0
SID=$(printf '%s' "$IN" | jq -r '.session_id // ""' 2>/dev/null) || exit 0
TUID=$(printf '%s' "$IN" | jq -r '.tool_use_id // ""' 2>/dev/null) || exit 0
TYPE=$(printf '%s' "$IN" | jq -r '.tool_input.subagent_type // ""' 2>/dev/null) || exit 0
[ -z "$SID" ] && exit 0

# A nested dispatch from inside a worker carries the parent's session id, so its
# marker would be counted against the parent's run. Out of scope; fail open.
NESTED=$(printf '%s' "$IN" | jq -r '.agent_id // empty' 2>/dev/null) || exit 0
[ -n "$NESTED" ] && exit 0

DIR="$DATA/state/dispatch/$SID"
mkdir -p "$DIR" 2>/dev/null || exit 0
MANIFEST="$DATA/state/dispatch/$SID.manifest"

# Drop markers left behind by dispatches that never reported back.
if [ "$TTL" -gt 0 ] 2>/dev/null; then
  find "$DIR" -type f -mmin +$(( TTL / 60 )) -delete 2>/dev/null
fi

# PostToolUse: the dispatch has returned, so it is no longer in flight.
if [ "$EVENT" = "PostToolUse" ]; then
  [ -n "$TUID" ] && rm -f "$DIR/$TUID" 2>/dev/null
  exit 0
fi

# Is this agent a WRITER? Decided by its own `tools:` frontmatter, not by a hardcoded
# list, so adding an agent needs no change here. Today: grunt and builder write;
# scout, digest and architect do not.
case "$TYPE" in
  ''|*/*|*..*) exit 0 ;;   # unknown or unsafe name — fail open
esac
# Where the definition lives depends on who ships the agent. A plugin agent is
# dispatched as <plugin>:<name>; a project or personal agent by its bare name.
# Another plugin's agents cannot be located from here, so they fail open.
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
[ -n "$DEF" ] && [ -f "$DEF" ] || exit 0

# Frontmatter only: stop at the closing delimiter so prose in the body cannot make a
# read-only agent look like a writer.
FM=$(awk 'NR==1 && $0!="---"{exit 1} NR>1 && $0=="---"{exit 0} {print}' "$DEF" 2>/dev/null) || exit 0
printf '%s' "$FM" | grep -qiE '^tools:.*(\bEdit\b|\bWrite\b|\*)' || exit 0

# An agent whose Write is its OUTPUT rather than a mutation of someone else's files
# says so itself: `concurrency: parallel`. `digest` is the case that matters — writing
# a digest file is the whole point of it, and the context rules ask for exactly that fanned
# out. Declared in the agent, where it is true, rather than as a name in this hook, so
# the guard stays conservative by default for any agent added later.
printf '%s' "$FM" | grep -qiE '^concurrency:[[:space:]]*parallel' && exit 0

# A recorded manifest means the session has assigned file ownership and is allowed to
# fan out. Must be non-empty: an empty file is not a decision.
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
  [ -z "$OVERLAP" ] && { [ -n "$TUID" ] && : > "$DIR/$TUID" 2>/dev/null; exit 0; }
fi

INFLIGHT=$(find "$DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
case "$INFLIGHT" in ''|*[!0-9]*) exit 0 ;; esac

if [ "$INFLIGHT" -ge 1 ] && [ -n "$OVERLAP" ]; then
  jq -cn --arg a "$TYPE" --arg m "$MANIFEST" --arg f "$OVERLAP" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny",
      permissionDecisionReason:("One writer at a time: the ownership manifest lists the same file under more than one worker (" + $f + "), so it does not settle who edits what, and dispatching " + $a + " alongside a running editor risks a lost edit. Give each file to exactly one line in " + $m + " (merge the tasks, or sequence them), then dispatch again.")}}'
  exit 0
fi

if [ "$INFLIGHT" -ge 1 ]; then
  jq -cn --arg a "$TYPE" --arg m "$MANIFEST" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny",
      permissionDecisionReason:("One writer at a time: a worker that can Edit or Write is already in flight, and dispatching " + $a + " alongside it risks two agents editing the same file — a lost edit, with no error anywhere (the one-writer rule). Either wait for the first to return, or decide file ownership first and record it: write one line per task (agent, then the files it owns) to " + $m + " and dispatch again. The `orchestrate` skill produces exactly that table. Read-only workers (scout, digest, architect) are never blocked, so fan those out freely.")}}'
  exit 0
fi

[ -n "$TUID" ] && : > "$DIR/$TUID" 2>/dev/null
exit 0
