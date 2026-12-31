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
#   - An agent is an EDITOR unless a definition is found for it and every definition
#     found proves otherwise, in one of the exact forms listed further down. Anything
#     else in a definition (an unknown tool, another spelling, another layout) makes it
#     an editor.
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
# is in flight, but cannot hold a slot itself. It does not fail open on a definition or
# a manifest it cannot read: those count as an editor and as no manifest.
#
# Tune with: COST_ROUTING_DISPATCH_TTL, COST_ROUTING_WORKER_TTL, COST_ROUTING_DISPATCH_OFF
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
PLUGIN_ROOT=${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}

IN=$(cat)
EVENT=$(printf '%s' "$IN" | jq -r '.hook_event_name // ""' 2>/dev/null) || exit 0
SID=$(printf '%s' "$IN" | jq -r '.session_id // ""' 2>/dev/null) || exit 0
TUID=$(printf '%s' "$IN" | jq -r '.tool_use_id // ""' 2>/dev/null) || exit 0
TYPE=$(printf '%s' "$IN" | jq -r '.tool_input.subagent_type? // ""' 2>/dev/null) || exit 0
ISOLATION=$(printf '%s' "$IN" | jq -r '.tool_input.isolation? // ""' 2>/dev/null) || ISOLATION=""

# These values become file names. Anything but a plain id is refused, so an empty or
# crafted value can never point outside this session's own state.
safe_id() { case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac; return 0; }
safe_id "$SID" || exit 0
safe_id "$TUID" || TUID=""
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
  AID=$(printf '%s' "$IN" | jq -r '.agent_id // ""' 2>/dev/null) || exit 0
  safe_id "$AID" || exit 0
  lock
  # If the launch report has not arrived yet, leave a note so that it does not recreate
  # the marker afterwards. Notes (d-*) are never counted.
  if [ -f "$DIR/a-$AID" ]; then rm -f "$DIR/a-$AID" 2>/dev/null; else : > "$DIR/d-$AID" 2>/dev/null; fi
  finish
fi

# A nested dispatch from inside a worker carries the parent's session id, so its
# marker would be counted against the parent's run. Out of scope; fail open.
NESTED=$(printf '%s' "$IN" | jq -r '.agent_id // empty' 2>/dev/null) || exit 0
[ -n "$NESTED" ] && exit 0

# Drop markers left behind by dispatches that never reported back. A limit under one
# limit is rounded up to whole minutes, because that is what `find` can test.
mins() { echo $(( ($1 + 59) / 60 )); }
# The marker of the dispatch this very event is about is never dropped here: a launch
# reported late must still be recorded.
[ "$TTL" -gt 0 ] && find "$DIR" -type f ! -name 'a-*' ${MARK:+! -name "$MARK"} -mmin +"$(mins "$TTL")" -delete 2>/dev/null
[ "$WORKER_TTL" -gt 0 ] && find "$DIR" -type f -name 'a-*' -mmin +"$(mins "$WORKER_TTL")" -delete 2>/dev/null

if [ "$EVENT" = "PostToolUse" ]; then
  [ -n "$TUID" ] || exit 0
  STATUS=$(printf '%s' "$IN" | jq -r '.tool_response.status? // ""' 2>/dev/null) || STATUS=""
  RTYPE=$(printf '%s' "$IN" | jq -r '.tool_response | type' 2>/dev/null) || RTYPE=""
  AID=$(printf '%s' "$IN" | jq -r '(.tool_response.agentId? // .tool_response.agent_id? // "") | tostring' 2>/dev/null) || AID=""
  safe_id "$AID" || AID=""
  lock
  # A stop note counts only while it is fresh: the stop and the launch report of one
  # worker arrive within moments of each other.
  NOTE=""; [ -n "$AID" ] && NOTE=$(find "$DIR/d-$AID" -maxdepth 0 -type f -mmin -2 2>/dev/null)
  if [ "$STATUS" = "async_launched" ] && [ -n "$NOTE" ]; then
    rm -f "$DIR/$MARK" "$DIR/d-$AID" 2>/dev/null   # launched, and it already stopped
  elif [ "$STATUS" = "async_launched" ] && [ -n "$AID" ] && [ -f "$DIR/$MARK" ]; then
    # Still running: hold it until SubagentStop. Its age counts from now.
    mv -f "$DIR/$MARK" "$DIR/a-$AID" 2>/dev/null && touch "$DIR/a-$AID" 2>/dev/null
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
[ "$ISOLATION" = "worktree" ] && exit 0

# ---- PreToolUse: can this agent edit? ------------------------------------------------
# A plugin agent is dispatched as <plugin>:<name>; a project or personal agent by its
# name. Another plugin's agents cannot be located from here, so they are let through,
# and so is a name with no definition that is not a known built-in.
#
# A definition proves an agent READ-ONLY only when its frontmatter is in this exact
# form, and nothing else is in it:
#   - it opens with a line that is exactly --- and closes with another
#   - every other line is blank, or `key: value` starting at the first column, where
#     the value sits on that one line and is plain text that starts with a letter or
#     digit and has no ": " and no " #", or is wrapped in one pair of quotes with no
#     quote or backslash inside. No comments, no continuation lines, no --- elsewhere.
#   - the tools are given as
#       tools: Read, Grep          one line, comma separated
#       tools: [Read, Grep]        one line, in brackets
#       tools:                     or one per line
#         - Read
#     and every tool is one from the list in the program below (none of which edits
#     files) or an MCP tool, optionally followed by (a pattern);
#   - or there is no `tools` key, and `disallowedTools`, in one of the same forms, names
#     Edit, Write and NotebookEdit, each with no pattern.
# The keys must be spelled exactly `tools` and `disallowedTools`. A definition is
# PARALLEL, and also let through, if it is in that form and says `concurrency: parallel`.
# Anything else is an editor.
[ -z "$TYPE" ] && TYPE=general-purpose   # no type given: Claude Code uses the general-purpose agent
lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
AGENTS_PROJECT="${CLAUDE_PROJECT_DIR:-$PWD}/.claude/agents"
AGENTS_PERSONAL="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/agents"
case "$(lower "$TYPE")" in
  "$(lower "$PLUGIN_NAME")":*) NAME=${TYPE#*:}; set -- "$PLUGIN_ROOT/agents" ;;
  *:*) NAME=$TYPE; set -- "$AGENTS_PROJECT" "$AGENTS_PERSONAL" ;;   # your own agent may have a colon in its name
  *) NAME=$TYPE; set -- "$AGENTS_PROJECT" "$AGENTS_PERSONAL" "$PLUGIN_ROOT/agents" ;;
esac
[ -n "${COST_ROUTING_AGENT_DIR:-}" ] && set -- "$COST_ROUTING_AGENT_DIR"
[ -n "$NAME" ] || exit 0

# Prints "editor", "readonly" or "parallel" for one definition file, or nothing if the
# file is not a definition of the agent named in `want`. Names are compared without
# regard to case, spaces, - and _. A file whose own name cannot be read for certain
# counts as a definition of every agent.
classify() {
  WANT="$NAME" BASE="$(basename "$1" .md)" awk '
    function trim(x) { gsub(/^[ \t]+|[ \t]+$/, "", x); return x }
    function norm(x) { x = tolower(x); gsub(/[ _-]/, "", x); return x }
    function unq(x) {
      if (x ~ /^"[^"\\]*"$/ || x ~ /^\047[^\047\\]*\047$/) return substr(x, 2, length(x) - 2)
      return x
    }
    # A value YAML reads as one scalar that ends on this line.
    function plain(v) {
      if (v ~ /^"[^"\\]*"$/ || v ~ /^\047[^\047\\]*\047$/) return 1
      if (v !~ /^[A-Za-z0-9]/) return 0
      if (v ~ /: / || v ~ / #/ || v ~ /:$/) return 0
      return 1
    }
    function item(k, x,   nm) {
      x = trim(x)
      if (x !~ /^[A-Za-z][A-Za-z0-9_-]*[*]?(\([^()]*\))?$/) return 0
      nm = x; sub(/\(.*$/, "", nm)
      cnt[k]++
      if (k == "tools") { if (!(nm in safe) && nm !~ /^mcp__[A-Za-z0-9_-]+[*]?$/) unsafe = 1 }
      else if (x == nm) dis[nm] = 1                    # given up whole, not for a pattern
      return 1
    }
    # A comma list, split outside parentheses. Returns 0 unless every piece is an item.
    function items(k, v,   i, ch, depth, cur) {
      depth = 0; cur = ""
      for (i = 1; i <= length(v); i++) {
        ch = substr(v, i, 1)
        if (ch == "(") depth++
        else if (ch == ")") { depth--; if (depth < 0) return 0 }
        if (ch == "," && depth == 0) { if (!item(k, cur)) return 0; cur = "" } else cur = cur ch
      }
      if (depth != 0) return 0
      return item(k, cur)
    }
    BEGIN {
      want = norm(ENVIRON["WANT"])
      n = split("Read Grep Glob Bash LSP WebFetch WebSearch TodoWrite Task Agent BashOutput KillShell KillBash NotebookRead Skill ToolSearch ListMcpResourcesTool ReadMcpResourceTool SlashCommand ExitPlanMode EnterPlanMode AskUserQuestion TaskOutput TaskStop Monitor", a, " ")
      for (i = 1; i <= n; i++) safe[a[i]] = 1
      if (norm(ENVIRON["BASE"]) == want) match_ = 1
    }
    { sub(/\r$/, "") }                                 # Windows line endings
    NR == 1 {
      if ($0 ~ /^---[ \t]*$/) fm = 1
      else { bad = 1; done = 1; if (index($0, "---")) fm = 1 }
      next
    }
    done {                                             # the body: a name line here still counts
      if ($0 ~ /^[ \t]*name[ \t]*:/) { v = $0; sub(/^[^:]*:/, "", v); if (norm(unq(trim(v))) == want) match_ = 1 }
      next
    }
    /^---[ \t]*$/ { closed = 1; done = 1; next }
    {
      line = $0
      # A line that may be a name, in any spelling.
      if (tolower(line) ~ /^[ \t"\047]*name[ \t"\047]*:/) {
        v = line; sub(/^[^:]*:/, "", v); v = trim(v)
        if (line ~ /^name:[ \t]/ && plain(v)) { clean = 1; if (norm(unq(v)) == want) match_ = 1 }
        else wild = 1
      }
      # Characters that some readers take as a line break, and other control characters.
      if (line ~ /[\001-\010\013-\037\177]/ || index(line, "\302\205") || index(line, "\342\200\250") || index(line, "\342\200\251")) { bad = 1; next }
      if (line ~ /^[ \t]*$/) next
      if (index(line, "---")) { bad = 1; next }
      if (line ~ /^[ \t]*-[ \t]+[^ \t]/) {             # a list item
        x = line; sub(/^[ \t]*-[ \t]+/, "", x)
        if (cur == "" || !item(cur, x)) bad = 1
        next
      }
      cur = ""
      if (line !~ /^[A-Za-z][A-Za-z0-9_-]*:([ \t]|$)/) { bad = 1; next }
      key = line; sub(/:.*$/, "", key)
      val = line; sub(/^[^:]*:/, "", val); val = trim(val)
      lk = tolower(key)
      if (lk == "tools" || lk == "disallowedtools" || lk == "concurrency") {
        wantkey = (lk == "disallowedtools") ? "disallowedTools" : lk
        if (key != wantkey || seen[lk]++) { bad = 1; next }        # another spelling, or given twice
      }
      if (lk == "tools" || lk == "disallowedtools") {
        if (val == "") cur = lk
        else if (val ~ /^\[.*\]$/) { if (!items(lk, substr(val, 2, length(val) - 2))) bad = 1 }
        else if (!items(lk, val)) bad = 1
      }
      else if (!plain(val)) bad = 1
      else if (lk == "concurrency" && unq(val) == "parallel") par = 1
    }
    END {
      if (fm && !clean) wild = 1                       # its name cannot be read for certain
      if (!match_ && !wild) exit
      if (bad || !closed) print "editor"
      else if (par) print "parallel"
      else if (seen["tools"]) print ((cnt["tools"] > 0 && !unsafe) ? "readonly" : "editor")
      else print ((("Edit" in dis) && ("Write" in dis) && ("NotebookEdit" in dis)) ? "readonly" : "editor")
    }' "$1" 2>/dev/null
}

# Every definition of this name, in every folder that applies, is checked. If any of
# them is an editor, the agent is an editor: the guard cannot tell which one Claude
# Code will load. A folder that cannot be listed in full, or holds more than 500
# definitions, counts as holding an editor.
KINDS=""
for d in "$@"; do
  [ -d "$d" ] || continue
  LIST=$(find -L "$d" -type f -name '*.md' 2>/dev/null) || KINDS="$KINDS editor"
  [ -n "$LIST" ] || continue
  [ "$(printf '%s\n' "$LIST" | wc -l | tr -d ' ')" -gt 500 ] && KINDS="$KINDS editor"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    k=$(classify "$f") || k=editor
    [ -n "$k" ] && KINDS="$KINDS $k"
  done <<EOF
$(printf '%s\n' "$LIST" | head -500)
EOF
done
case "$KINDS" in
  *editor*) ;;                                         # at least one definition can edit
  '') # No definition. These built-ins can edit; anything else unknown is let through.
      case "$(lower "$TYPE" | tr -d ' _-')" in
        generalpurpose|claude|fork) ;;
        *) exit 0 ;;
      esac ;;
  *) exit 0 ;;                                         # every definition is read-only or parallel
esac

# A dispatch with no usable id cannot hold a slot of its own, but it is still refused
# below when another editor is in flight.
lock

# ---- the manifest ----------------------------------------------------------------------
# One line per task, in exactly this form:
#   worker: path [path ...]
# The worker is a label ending in a colon (letters, digits, - _), which is what tells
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
      if ($1 !~ /^[A-Za-z][A-Za-z0-9_-]*:$/) refuse("line " NR " does not start with a worker name and a colon")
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
  MSTATE=${MOUT%% *}; MWHY=${MOUT#* }
  case "$MSTATE" in ok|dup|bad|absent) ;; *) MSTATE=bad; MWHY="it could not be read" ;; esac
  [ "$MSTATE" = ok ] && { [ -n "$MARK" ] && : > "$DIR/$MARK" 2>/dev/null; finish; }
fi

# Markers of other dispatches. Notes (d-*) and this dispatch's own marker do not count.
INFLIGHT=$(find "$DIR" -type f ! -name 'd-*' ${MARK:+! -name "$MARK"} 2>/dev/null | wc -l | tr -d ' ')
case "$INFLIGHT" in ''|*[!0-9]*) finish ;; esac

if [ "$INFLIGHT" -ge 1 ] && { [ "$MSTATE" = dup ] || [ "$MSTATE" = bad ]; }; then
  if [ "$MSTATE" = dup ]; then WHY="it gives the same file or folder to more than one worker ($MWHY)"
  else WHY="it is not in the exact form the guard reads ($MWHY). Write one line per task: the worker name and a colon, then files or folders as paths relative to the project, separated by spaces, for example \"builder: src/api lib/util.ts\""; fi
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
      permissionDecisionReason:("One writer at a time: a worker that can Edit or Write is already in flight, and dispatching " + $a + " alongside it risks two agents editing the same file — a lost edit, with no error anywhere (the one-writer rule). Either wait for the first to return, or decide file ownership first and record it: write one line per task (worker name and a colon, then the files or folders it owns, as paths relative to the project, for example \"builder: src/api lib/util.ts\") to " + $m + " and dispatch again. The `orchestrate` skill produces exactly that table. Workers whose listed tools cannot edit (scout, architect, oracle) and digest are never blocked, so fan those out freely.")}}'
  finish
fi

[ -n "$MARK" ] && : > "$DIR/$MARK" 2>/dev/null
finish
