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
# How it decides, in one sentence each:
#   - An agent is an EDITOR unless its name is on the read-only list further down.
#     The guard never reads an agent's definition.
#   - A manifest unlocks the guard only if every line is in the exact form listed
#     further down and no file or folder is owned twice. Anything else is refused.
#
# Events it handles:
#   PreToolUse          decide, and leave a marker for a worker that can edit
#   PostToolUse         the dispatch returned. A background worker has only been
#                       LAUNCHED at this point, so its marker is kept, under the
#                       worker's id, until that worker stops
#   SubagentStop        a worker finished: drop its marker
#   PostToolUseFailure  the dispatch failed: drop its marker
#
# It fails OPEN, saying nothing, when it cannot do its own bookkeeping: bad JSON, a
# missing state folder, a session id that is not a plain id, a lock it cannot get. A
# dispatch whose own id is missing or not plain is still refused while another editor
# is in flight, but cannot hold a slot itself. It does not fail open on a manifest
# it cannot read: that counts as no manifest.
#
# Tune with: COST_ROUTING_READONLY_AGENTS, COST_ROUTING_DISPATCH_TTL,
# COST_ROUTING_WORKER_TTL, COST_ROUTING_DISPATCH_OFF
set -uo pipefail
umask 077
export LC_ALL=C

[ -n "${COST_ROUTING_DISPATCH_OFF:-}" ] && exit 0

# A marker for a dispatch that has not reported back is dropped after TTL seconds (a
# stopped turn, a crash, a declined permission prompt), which also means a foreground
# worker that runs longer than TTL stops being counted. A marker for a worker that is
# known to have started is kept for WORKER_TTL, since long work is normal and a marker
# dropped early would let a second editor in beside a live one. Without any limit the
# guard would wedge a session permanently on one lost event. 0 turns a limit off.
TTL=${COST_ROUTING_DISPATCH_TTL:-1800}
WORKER_TTL=${COST_ROUTING_WORKER_TTL:-14400}
case "$TTL" in ''|*[!0-9]*) TTL=1800 ;; esac
case "$WORKER_TTL" in ''|*[!0-9]*) WORKER_TTL=14400 ;; esac
[ "${#TTL}" -gt 9 ] && TTL=1800; [ "${#WORKER_TTL}" -gt 9 ] && WORKER_TTL=14400
TTL=$((10#$TTL)); WORKER_TTL=$((10#$WORKER_TTL))          # a leading 0 is not octal
DATA=${COST_ROUTING_DATA:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cost-routing}
PLUGIN_NAME=${COST_ROUTING_PLUGIN_NAME:-cost-routing}

IN=$(cat)
# Every field is checked inside jq, where an escaped NUL, a line break or any other odd
# character in a value is still visible; the shell would silently drop some of them. A value
# that is not in its plain form is never cleaned up and compared: an id becomes
# "no id", and an agent name becomes "!", which is on no list.
#   ids (they become file names): letters, digits, _ and -, at most 200
#   agent name:                   letters, digits and : . _ -, at most 200
FIELDS=$(printf '%s' "$IN" | jq -r '
  def id: if type == "string" and test("\\A[A-Za-z0-9_-]{1,200}\\z") then . else "-" end;
  def name: if . == null or . == "" then "-" elif . == "-" then "!"
            elif type == "string" and test("\\A[A-Za-z0-9:._-]{1,200}\\z") then . else "!" end;
  def word: if type == "string" and test("\\A[A-Za-z_]{1,40}\\z") then . else "-" end;
  if type != "object" then error("not an object") else . end
  | ((.tool_input | objects) // {}) as $ti
  | ((.tool_response | objects) // {}) as $tr
  | [ (.hook_event_name | word), (.session_id | id), (.tool_use_id | id),
      ($ti.subagent_type | name),
      (if $ti.isolation == "worktree" then "w" else "-" end),
      (.agent_id | if . == null then "-" else (id | if . == "-" then "!" else . end) end),
      ($tr.status | word),
      (.tool_response | type),
      (($tr.agentId // $tr.agent_id) | id) ]
  | join(" ")' 2>/dev/null) || exit 0
read -r EVENT SID TUID TYPE ISO AGENT STATUS RTYPE AID <<EOF
$FIELDS
EOF
[ -n "${AID:-}" ] || exit 0                       # not the nine fields expected
[ "$SID" = "-" ] && exit 0
[ "$TUID" = "-" ] && TUID=""
[ "$AID" = "-" ] && AID=""
# A dispatch's marker is t-<tool use id>, so it can never be taken for a worker's
# marker (a-<id>) or a stop note (d-<id>).
MARK=""; [ -n "$TUID" ] && MARK="t-$TUID"

DIR="$DATA/state/dispatch/$SID"
MANIFEST="$DATA/state/dispatch/$SID.manifest"
mkdir -p "$DIR" 2>/dev/null || exit 0

# ---- the lock ------------------------------------------------------------------------
# Every decision that reads the markers and then writes one happens under it. Two dispatches sent in one
# message reach the count at the same moment, and a worker's stop can arrive while its
# launch report is being handled. The lock is a file created by bash itself with
# noclobber, which is an exclusive create. `mkdir` is not used: on some systems it
# reports success to both of two racing callers.
LOCK="$DIR.lock"; GOT=0
lock() {
  local _
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do
    if ( set -o noclobber; : > "$LOCK" ) 2>/dev/null; then GOT=1; return 0; fi
    sleep 0.05
  done
  # Could not get it in two seconds. Clear it if it is stale, and carry on unlocked.
  find "$LOCK" -maxdepth 0 -type f -mmin +1 -delete 2>/dev/null
  return 0
}
finish() { [ "$GOT" = 1 ] && rm -f "$LOCK" 2>/dev/null; exit 0; }

# A worker finished. Checked before the nested test below, because this event carries
# the id of the worker that stopped.
if [ "$EVENT" = "SubagentStop" ]; then
  case "$AGENT" in -|!) exit 0 ;; esac
  AID=$AGENT
  lock
  # Always leave a note, so that a launch report arriving late, or a second time, does
  # not record the worker again. Notes (d-*) are never counted.
  rm -f "$DIR/a-$AID" 2>/dev/null; : > "$DIR/d-$AID" 2>/dev/null
  finish
fi

# A nested dispatch from inside a worker carries the parent's session id, so its
# marker would be counted against the parent's run. Out of scope; fail open.
[ "$AGENT" != "-" ] && exit 0

# Drop markers left behind by dispatches that never reported back. A limit under one
# limit is rounded up to whole minutes, because that is what `find` can test.
mins() { echo $(( ($1 + 59) / 60 )); }
# The marker of the dispatch this very event is about is never dropped here: a launch
# reported late must still be recorded.
[ "$TTL" -gt 0 ] && find "$DIR" -type f ! -name 'a-*' ${MARK:+! -name "$MARK"} -mmin +"$(mins "$TTL")" -delete 2>/dev/null
[ "$WORKER_TTL" -gt 0 ] && find "$DIR" -type f -name 'a-*' -mmin +"$(mins "$WORKER_TTL")" -delete 2>/dev/null

# ---- can this agent edit? ------------------------------------------------------------
# The guard does not read agent definitions. An agent is READ-ONLY, and let through,
# only when its name is on a list; every other agent counts as an editor. On the list:
#   - this plugin's scout, architect, oracle and digest, by bare name or as
#     <plugin>:<name> (digest writes only its own digest file);
#   - the built-in Explore and Plan agents;
#   - names you add, in COST_ROUTING_READONLY_AGENTS or in the file
#     <data dir>/readonly-agents: separated by commas, spaces or line breaks, with
#     anything after a # ignored. Write a plugin's agent as <plugin>:<name>. A file
#     larger than 64 KB is not read at all.
# Names are compared whole, without regard to case. A name with anything but letters,
# digits and : . _ - in it is never on the list.
[ "$TYPE" = "-" ] && TYPE=general-purpose   # no type given: Claude Code uses the general-purpose agent
lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
NL='
'
readonly_agent() {
  local lt n added file size
  case "$TYPE" in *[!A-Za-z0-9:._-]*) return 1 ;; esac       # "!" and anything else odd
  lt=$(lower "$TYPE"); n=$lt
  case "$lt" in "$(lower "$PLUGIN_NAME")":*) n=${lt#*:} ;; esac
  case "$n" in scout|architect|oracle|digest|explore|plan) return 0 ;; esac
  file="$DATA/readonly-agents"; size=""
  [ -f "$file" ] && size=$(wc -c < "$file" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) size=999999 ;; esac
  added=$( { printf '%s\n' "${COST_ROUTING_READONLY_AGENTS:-}"
             [ -f "$file" ] && [ "$size" -le 65536 ] && cat "$file" 2>/dev/null
             :; } | tr '\r\000' '\n\n' | sed 's/#.*//' | tr ', \t' '\n\n\n' | tr 'A-Z' 'a-z' ) || added=""
  case "$NL$added$NL" in *"$NL$lt$NL"*) return 0 ;; esac
  return 1
}

if [ "$EVENT" = "PostToolUse" ]; then
  [ -n "$TUID" ] || exit 0
  lock
  # A stop note counts only while it is fresh: the stop and the launch report of one
  # worker arrive within moments of each other.
  NOTE=""; [ -n "$AID" ] && NOTE=$(find "$DIR/d-$AID" -maxdepth 0 -type f -mmin -2 2>/dev/null)
  if [ "$STATUS" = "async_launched" ] && [ -n "$NOTE" ]; then
    rm -f "$DIR/$MARK" 2>/dev/null                 # launched, and it already stopped
  elif [ "$STATUS" = "async_launched" ] && [ -n "$AID" ] && [ -f "$DIR/$MARK" ]; then
    # Still running: hold it until SubagentStop. Its age counts from now.
    { mv -f "$DIR/$MARK" "$DIR/a-$AID" 2>/dev/null && touch "$DIR/a-$AID" 2>/dev/null; } || : > "$DIR/a-$AID" 2>/dev/null
  elif [ "$STATUS" = "async_launched" ] && [ -n "$AID" ] && [ "$ISO" != w ] && ! readonly_agent; then
    # Its dispatch marker was already dropped for age (a prompt left open for a long
    # time), yet an editor has now started: record it.
    : > "$DIR/a-$AID" 2>/dev/null
  elif [ "$STATUS" = "completed" ] || [ "$RTYPE" = "null" ]; then
    rm -f "$DIR/$MARK" 2>/dev/null                 # it ran to the end in the foreground
    [ -n "$AID" ] && rm -f "$DIR/d-$AID" 2>/dev/null
  fi
  # Any other report (a status this hook does not know, a launch with no usable id)
  # does not show that the worker is done, so its marker stays until the time limit.
  finish
fi

if [ "$EVENT" != "PreToolUse" ]; then          # PostToolUseFailure and anything else
  [ -n "$TUID" ] || exit 0
  lock
  rm -f "$DIR/$MARK" 2>/dev/null
  finish
fi

# A worker given its own worktree edits its own copy of the files.
[ "$ISO" = w ] && exit 0
readonly_agent && exit 0
SHOWN=$TYPE; [ "$TYPE" = "!" ] && SHOWN="an agent whose name is not a plain name"

# Printed if the full refusal cannot be built, so that a failure there is never an allow.
PLAIN_DENY='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"One writer at a time: a worker that can edit is already in flight. Wait for it to return, or record file ownership in a manifest first."}}'

# A dispatch with no usable id cannot hold a slot of its own, but it is still refused
# below when another editor is in flight.
lock

# ---- the manifest ----------------------------------------------------------------------
# One line per task, in exactly this form:
#   worker: path [path ...]
# The worker is a label ending in a colon (letters, digits, - _ . :), which is what tells
# it apart from a path. A path is relative to the project and
# uses only letters, digits and . _ / @ + - ; one comma after it is ignored. Blank lines
# and lines starting with # are skipped. Any other line, an absolute path, a path with
# "..", or more than 500 paths makes the manifest REFUSED. It is also refused when two
# lines own the same path, or one owns a folder that the other's path is inside; paths
# are compared without regard to case. A refused manifest does not unlock the guard.
MSTATE=absent; MWHY=""
if [ -s "$MANIFEST" ] && ! { [ -f "$MANIFEST" ] && [ -r "$MANIFEST" ]; }; then
  MSTATE=bad; MWHY="it could not be read"
elif [ -s "$MANIFEST" ] && ! tr -d '\000' < "$MANIFEST" 2>/dev/null | cmp -s - "$MANIFEST"; then
  MSTATE=bad; MWHY="a NUL byte"
elif [ -s "$MANIFEST" ]; then
  MOUT=$(awk '
    function refuse(why) { print "bad " why; err = 1; exit }
    { sub(/\r$/, "") }
    /^[ \t]*(#|$)/ { next }
    {
      if ($0 !~ /^[\t -~]*$/) refuse("a character that is not plain text on line " NR)
      if ($1 !~ /^[A-Za-z][A-Za-z0-9_.:-]*:$/) refuse("line " NR " does not start with a worker name and a colon")
      if (NF < 2) refuse("line " NR " names no file")
      for (i = 2; i <= NF; i++) {
        f = $i; sub(/,$/, "", f)
        if (f !~ /^[A-Za-z0-9_.\/@+-]+$/) refuse("a path that is not plain on line " NR)
        if (f ~ /^\//) refuse("an absolute path: " f)
        if (f ~ /(^|\/)\.\.(\/|$)/) refuse("a path with ..: " f)
        gsub(/\/+/, "/", f)
        while (f ~ /^\.\//) f = substr(f, 3)
        while (f ~ /\/\.\//) sub(/\/\.\//, "/", f)
        sub(/\/\.$/, "", f); sub(/\/$/, "", f)
        if (f == "" || f == ".") refuse("a path that is the whole project")
        if (++n > 500) refuse("more than 500 paths")
        path[n] = tolower(f); line[n] = NR
      }
    }
    END {
      if (err) exit
      if (n == 0) { print "absent"; exit }
      for (a = 1; a <= n; a++) for (b = a + 1; b <= n; b++) {
        if (line[a] == line[b]) continue
        p = path[a]; q = path[b]
        if (p == q || index(q, p "/") == 1 || index(p, q "/") == 1) { print "dup " (length(p) <= length(q) ? p : q); exit }
      }
      print "ok"
    }' "$MANIFEST" 2>/dev/null) || MOUT="bad it could not be read"
  [ -n "$MOUT" ] || MOUT="bad it could not be read"
  MSTATE=${MOUT%% *}; MWHY=${MOUT#* }; MWHY=${MWHY:0:300}
  case "$MSTATE" in ok|dup|bad|absent) ;; *) MSTATE=bad; MWHY="it could not be read" ;; esac
  [ "$MSTATE" = ok ] && { [ -n "$MARK" ] && : > "$DIR/$MARK" 2>/dev/null; finish; }
fi

# Markers of other dispatches (t-*) and of started workers (a-*). Notes, this dispatch's
# own marker and any stray file do not count.
INFLIGHT=$(find "$DIR" -type f \( -name 't-*' -o -name 'a-*' \) ${MARK:+! -name "$MARK"} 2>/dev/null | wc -l | tr -d ' ')
case "$INFLIGHT" in ''|*[!0-9]*) finish ;; esac

if [ "$INFLIGHT" -ge 1 ] && { [ "$MSTATE" = dup ] || [ "$MSTATE" = bad ]; }; then
  if [ "$MSTATE" = dup ]; then WHY="it gives the same file or folder to more than one worker ($MWHY)"
  else WHY="it is not in the exact form the guard reads ($MWHY). Write one line per task: the worker name and a colon, then files or folders as paths relative to the project, separated by spaces, for example \"builder: src/api lib/util.ts\""; fi
  jq -cn --arg a "$SHOWN" --arg m "$MANIFEST" --arg w "$WHY" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny",
      permissionDecisionReason:("One writer at a time: the ownership manifest does not settle who edits what, because " + $w + ". Dispatching " + $a + " alongside a running editor risks a lost edit. Give each file to exactly one line in " + $m + " (merge the tasks, or sequence them), then dispatch again.")}}' 2>/dev/null || printf '%s\n' "$PLAIN_DENY"
  finish
fi

if [ "$INFLIGHT" -ge 1 ]; then
  jq -cn --arg a "$SHOWN" --arg m "$MANIFEST" --arg r "$DATA/readonly-agents" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny",
      permissionDecisionReason:("One writer at a time: a worker that can Edit or Write is already in flight, and dispatching " + $a + " alongside it risks two agents editing the same file — a lost edit, with no error anywhere (the one-writer rule). Either wait for the first to return, or decide file ownership first and record it: write one line per task (worker name and a colon, then the files or folders it owns, as paths relative to the project, for example \"builder: src/api lib/util.ts\") to " + $m + " and dispatch again. The `orchestrate` skill produces exactly that table. Agents on the read-only list (scout, architect, oracle, digest, Explore, Plan) are never blocked, so fan those out freely. If " + $a + " never edits files, add its name to COST_ROUTING_READONLY_AGENTS or to " + $r + ".")}}' 2>/dev/null || printf '%s\n' "$PLAIN_DENY"
  finish
fi

[ -n "$MARK" ] && : > "$DIR/$MARK" 2>/dev/null
finish
