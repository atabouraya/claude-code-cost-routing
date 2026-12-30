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

# A marker for a dispatch that has not reported back is dropped after TTL seconds (a
# stopped turn, a crash, a declined permission prompt). A marker for a worker that is
# known to have started is kept for WORKER_TTL, since long work is normal and a marker
# dropped early would let a second editor in beside a live one. Without any limit the
# guard would wedge a session permanently on one lost event. 0 turns a limit off.
TTL=${COST_ROUTING_DISPATCH_TTL:-1800}
WORKER_TTL=${COST_ROUTING_WORKER_TTL:-14400}
case "$TTL" in ''|*[!0-9]*) TTL=1800 ;; esac
case "$WORKER_TTL" in ''|*[!0-9]*) WORKER_TTL=14400 ;; esac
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
  if safe_id "$AID"; then
    # If the launch report has not arrived yet, leave a note so that it does not
    # recreate the marker afterwards. Notes (d-*) are never counted.
    [ -f "$DIR/a-$AID" ] && rm -f "$DIR/a-$AID" 2>/dev/null || : > "$DIR/d-$AID" 2>/dev/null
  fi
  exit 0
fi

# A nested dispatch from inside a worker carries the parent's session id, so its
# marker would be counted against the parent's run. Out of scope; fail open.
NESTED=$(printf '%s' "$IN" | jq -r '.agent_id // empty' 2>/dev/null) || exit 0
[ -n "$NESTED" ] && exit 0

# Drop markers left behind by dispatches that never reported back. A limit under one
# minute is rounded up, because that is the smallest age `find` can test.
mins() { [ "$1" -lt 60 ] && echo 1 || echo $(( $1 / 60 )); }
[ "$TTL" -gt 0 ] && find "$DIR" -type f ! -name 'a-*' -mmin +"$(mins "$TTL")" -delete 2>/dev/null
[ "$WORKER_TTL" -gt 0 ] && find "$DIR" -type f -name 'a-*' -mmin +"$(mins "$WORKER_TTL")" -delete 2>/dev/null

if [ "$EVENT" = "PostToolUse" ]; then
  [ -n "$TUID" ] || exit 0
  STATUS=$(printf '%s' "$IN" | jq -r '.tool_response.status? // ""' 2>/dev/null) || STATUS=""
  AID=$(printf '%s' "$IN" | jq -r '(.tool_response.agentId? // .tool_response.agent_id? // "")' 2>/dev/null) || AID=""
  if [ "$STATUS" = "async_launched" ] && safe_id "$AID" && [ -f "$DIR/d-$AID" ]; then
    rm -f "$DIR/$TUID" "$DIR/d-$AID" 2>/dev/null   # it already stopped
  elif [ "$STATUS" = "async_launched" ] && safe_id "$AID" && [ -f "$DIR/$TUID" ]; then
    # Still running: hold it until SubagentStop. Its age counts from now.
    mv -f "$DIR/$TUID" "$DIR/a-$AID" 2>/dev/null && touch "$DIR/a-$AID" 2>/dev/null
  else
    rm -f "$DIR/$TUID" 2>/dev/null
  fi
  exit 0
fi

if [ "$EVENT" != "PreToolUse" ]; then          # PostToolUseFailure and anything else
  [ -n "$TUID" ] && rm -f "$DIR/$TUID" 2>/dev/null
  exit 0
fi

# ---- PreToolUse: can this agent edit? ------------------------------------------------
# The rule is strict and leans one way: an agent counts as an EDITOR unless its
# definition is found and proves otherwise. A definition that cannot be read exactly is
# an editor. Only two things are let through without a marker: an agent whose tools are
# listed and include no editing tool, and one that declares `concurrency: parallel`.
#
# A plugin agent is dispatched as <plugin>:<name>; a project or personal agent by its
# bare name. Another plugin's agents cannot be located from here, so they fail open,
# and so does a bare name with no definition that is not a known built-in.
[ -z "$TYPE" ] && TYPE=general-purpose   # no type given: Claude Code uses the general-purpose agent
NAME=${TYPE##*:}
case "$NAME" in ''|*[!A-Za-z0-9_.-]*) exit 0 ;; esac   # not a name an agent file could have

# A definition is matched by its `name:` line, in any subfolder, then by file name.
find_def() { # $1 = directory
  [ -d "$1" ] || return 1
  local f
  f=$(grep -rlE --include='*.md' "^name:[[:space:]]*[\"']?$NAME_RE[\"']?[[:space:]]*\$" "$1" 2>/dev/null | head -1)
  [ -n "$f" ] || f=$(find "$1" -name "$NAME.md" -type f 2>/dev/null | head -1)
  [ -n "$f" ] && printf '%s' "$f"
}
NAME_RE=$(printf '%s' "$NAME" | sed 's/[.]/[.]/g')
DEF=""
if [ -n "${COST_ROUTING_AGENT_DIR:-}" ]; then
  DEF=$(find_def "$COST_ROUTING_AGENT_DIR")
else
  case "$TYPE" in
    "$PLUGIN_NAME":*) DEF=$(find_def "$PLUGIN_ROOT/agents") ;;
    *:*) exit 0 ;;
    *) for d in "${CLAUDE_PROJECT_DIR:-$PWD}/.claude/agents" \
                "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/agents" \
                "$PLUGIN_ROOT/agents"; do
         DEF=$(find_def "$d") && [ -n "$DEF" ] && break
       done ;;
  esac
fi

if [ -n "$DEF" ] && [ -f "$DEF" ]; then
  KIND=$(awk '
    function trim(x) { gsub(/^[ \t]+|[ \t]+$/, "", x); return x }
    function unq(x) { x = trim(x); if (x ~ /^".*"$/ || x ~ /^\047.*\047$/) x = substr(x, 2, length(x) - 2); return trim(x) }
    function nocomment(x) { sub(/[ \t]+#.*$/, "", x); return x }
    # Adds the items of a comma list to the set for key k. Returns 0 if one is unreadable.
    function items(k, v,   n, i, it, nm, parts) {
      n = split(v, parts, ",")
      for (i = 1; i <= n; i++) {
        it = unq(parts[i]); if (it == "") continue
        if (it == "*") { star[k] = 1; cnt[k]++; continue }
        nm = it; sub(/[^A-Za-z0-9_].*$/, "", nm)
        if (nm == "") { if (it ~ /^[A-Za-z0-9_ *:.\/()=-]+$/) { cnt[k]++; continue }; return 0 }
        cnt[k]++; has[k, tolower(nm)] = 1
      }
      return 1
    }
    { sub(/\r$/, "") }
    NR == 1 { if ($0 !~ /^---[ \t]*$/) { bad = 1; exit }; next }
    /^---[ \t]*$/ { closed = 1; exit }
    {
      line = $0
      if (line ~ /^[ \t]*(#.*)?$/) next
      if (flow != "") {                         # inside a [ .. ] list that spans lines
        line = nocomment(line)
        if (index(line, "]")) { sub(/\].*$/, "", line); if (!items(flow, line)) bad = 1; flow = "" }
        else if (!items(flow, line)) bad = 1
        next
      }
      if (line ~ /^[A-Za-z_][A-Za-z0-9_-]*[ \t]*:/) {
        key = tolower(line); sub(/[ \t]*:.*$/, "", key)
        val = line; sub(/^[^:]*:/, "", val); val = trim(nocomment(val))
        cur = ""
        if (key == "tools" || key == "disallowedtools") {
          seen[key] = 1
          if (val == "") cur = key
          else if (val ~ /^\[/) {
            sub(/^\[/, "", val)
            if (index(val, "]")) { sub(/\].*$/, "", val); if (!items(key, val)) bad = 1 }
            else { if (!items(key, val)) bad = 1; flow = key }
          }
          else if (!items(key, val)) bad = 1
        }
        else if (key == "concurrency") { if (tolower(unq(val)) == "parallel") par = 1 }
        next
      }
      if (cur != "") {
        if (line ~ /^[ \t]*-[ \t]+/) { sub(/^[ \t]*-[ \t]+/, "", line); if (!items(cur, nocomment(line))) bad = 1 }
        else if (line ~ /^[ \t]/) bad = 1        # something under the key that is not an item
        else cur = ""
        next
      }
    }
    END {
      if (bad || !closed || flow != "") { print "editor"; exit }
      if (par) { print "parallel"; exit }
      split("edit write multiedit notebookedit", ed, " ")
      if (seen["tools"] && cnt["tools"] > 0) {
        if (star["tools"]) { print "editor"; exit }
        for (i = 1; i <= 4; i++) if ((("tools", ed[i]) in has) && !(("disallowedtools", ed[i]) in has)) { print "editor"; exit }
        print "readonly"; exit
      }
      # No tools listed: every tool is inherited, unless both are given up by name.
      if ((("disallowedtools", "edit") in has) && (("disallowedtools", "write") in has)) print "readonly"
      else print "editor"
    }' "$DEF" 2>/dev/null) || KIND=editor
  case "$KIND" in readonly|parallel) exit 0 ;; esac
else
  # No definition. These built-ins can edit; anything else unknown fails open.
  case "$TYPE" in
    general-purpose|claude|fork) ;;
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

# The manifest. One line per task: the worker, then the files or folders it owns,
# separated by spaces, as paths relative to the project. It is read strictly:
#   absent, or no line that names a file   -> it settles nothing; ignored
#   a path that is absolute, has "..", or is a pattern -> the manifest is refused
#   two lines owning the same path, or one owning a folder the other is in -> refused
# A refused manifest does not unlock the guard.
MSTATE=absent; MWHY=""
if [ -s "$MANIFEST" ]; then
  MOUT=$(awk '
    { sub(/\r$/, "") }
    /^[ \t]*(#|$)/ { next }
    {
      for (i = 2; i <= NF; i++) {
        f = $i; sub(/,+$/, "", f); if (f == "") continue
        if (f ~ /^[\/~]/) { print "bad absolute path " f; err = 1; exit }
        if (f ~ /(^|\/)\.\.(\/|$)/) { print "bad path with .. " f; err = 1; exit }
        if (f ~ /[*?\[\]{}]/) { print "bad pattern " f; err = 1; exit }
        gsub(/\/+/, "/", f)
        while (f ~ /^\.\//) f = substr(f, 3)
        while (f ~ /\/\.\//) sub(/\/\.\//, "/", f)
        sub(/\/\.$/, "", f); sub(/\/$/, "", f)
        if (f == "" || f == ".") { print "bad whole-project path"; err = 1; exit }
        n++; path[n] = f; line[n] = NR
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
    }' "$MANIFEST" 2>/dev/null) || MOUT="bad unreadable"
  MSTATE=${MOUT%% *}; MWHY=${MOUT#* }
  [ "$MSTATE" = ok ] && { : > "$DIR/$TUID" 2>/dev/null; finish; }
fi

# Markers of other dispatches. Notes (d-*) and this dispatch's own marker do not count.
INFLIGHT=$(find "$DIR" -type f ! -name 'd-*' ! -name "$TUID" 2>/dev/null | wc -l | tr -d ' ')
case "$INFLIGHT" in ''|*[!0-9]*) finish ;; esac

if [ "$INFLIGHT" -ge 1 ] && { [ "$MSTATE" = dup ] || [ "$MSTATE" = bad ]; }; then
  if [ "$MSTATE" = dup ]; then WHY="it gives the same file or folder to more than one worker ($MWHY)"
  else WHY="it could not be read exactly ($MWHY); list files or folders as paths relative to the project, separated by spaces"; fi
  jq -cn --arg a "$TYPE" --arg m "$MANIFEST" --arg w "$WHY" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny",
      permissionDecisionReason:("One writer at a time: the ownership manifest does not settle who edits what, because " + $w + ". Dispatching " + $a + " alongside a running editor risks a lost edit. Give each file to exactly one line in " + $m + " (merge the tasks, or sequence them), then dispatch again.")}}'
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
