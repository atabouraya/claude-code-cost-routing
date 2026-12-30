#!/bin/bash
# Exercises the plugin's hooks. Reads no secrets — only checks the guards' verdicts.
# Runs against this checkout and a throwaway data directory, never the installed plugin.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
H="$ROOT/hooks"
export COST_ROUTING_DATA=$(mktemp -d)
export CLAUDE_PLUGIN_ROOT="$ROOT"
export COST_ROUTING_AGENT_DIR="$ROOT/agents"
trap 'rm -rf "$COST_ROUTING_DATA"' EXIT
pass=0; fail=0

echo "=== dispatch-guard (one writer at a time) ==="
rm -rf "$COST_ROUTING_DATA/state/dispatch" 2>/dev/null
dg() { # $1 event, $2 sid, $3 subagent_type, $4 tool_use_id, $5 extra json
  printf '{"hook_event_name":"%s","session_id":"%s","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"%s"}%s}' \
    "$1" "$2" "$4" "$3" "${5:-}" | "$H/dispatch-guard.sh"
}

# Read-only workers are the parallelism worth having: never blocked, however many.
o=$(dg PreToolUse x1 scout t1); o=$(dg PreToolUse x1 scout t2)
o=$(dg PreToolUse x1 digest t3); o=$(dg PreToolUse x1 architect t4)
[ -z "$o" ] && { echo "  ok   read-only workers fan out freely"; pass=$((pass+1)); } || { echo "  FAIL blocked a non-writer: $o"; fail=$((fail+1)); }

# One writer is fine. A SECOND concurrent writer, with no ownership recorded, is not.
o=$(dg PreToolUse x2 builder w1)
[ -z "$o" ] && { echo "  ok   first writer dispatch allowed"; pass=$((pass+1)); } || { echo "  FAIL first writer blocked: $o"; fail=$((fail+1)); }
o=$(dg PreToolUse x2 grunt w2)
echo "$o" | grep -q '"deny"' && { echo "  ok   second CONCURRENT writer denied"; pass=$((pass+1)); } || { echo "  FAIL two writers allowed with no manifest: $o"; fail=$((fail+1)); }
echo "$o" | grep -q 'manifest' && { echo "  ok   denial says how to proceed"; pass=$((pass+1)); } || { echo "  FAIL denial gives no way out: $o"; fail=$((fail+1)); }

# A writer that has RETURNED is not concurrent. PostToolUse must clear it.
o=$(dg PostToolUse x2 builder w1)
[ -z "$o" ] && { echo "  ok   PostToolUse is silent"; pass=$((pass+1)); } || { echo "  FAIL PostToolUse spoke: $o"; fail=$((fail+1)); }
o=$(dg PreToolUse x2 grunt w3)
[ -z "$o" ] && { echo "  ok   a writer may follow one that returned (sequential is fine)"; pass=$((pass+1)); } || { echo "  FAIL sequential writers blocked: $o"; fail=$((fail+1)); }

# A recorded file-ownership manifest is the declaration that fan-out was thought about.
mkdir -p "$COST_ROUTING_DATA/state/dispatch"
printf 'builder\tsrc/a.ts\ngrunt\tsrc/b.ts\n' > "$COST_ROUTING_DATA/state/dispatch/x3.manifest"
o=$(dg PreToolUse x3 builder m1); o=$(dg PreToolUse x3 grunt m2)
[ -z "$o" ] && { echo "  ok   a manifest permits parallel writers"; pass=$((pass+1)); } || { echo "  FAIL manifest ignored: $o"; fail=$((fail+1)); }
: > "$COST_ROUTING_DATA/state/dispatch/x4.manifest"
o=$(dg PreToolUse x4 builder n1); o=$(dg PreToolUse x4 grunt n2)
echo "$o" | grep -q '"deny"' && { echo "  ok   an EMPTY manifest is not a decision"; pass=$((pass+1)); } || { echo "  FAIL empty manifest accepted: $o"; fail=$((fail+1)); }

# A manifest that gives one file to two workers has not settled ownership. It must not
# unlock the guard, and the denial must name the file.
printf 'builder\tsrc/a.ts src/shared.ts\ngrunt\tsrc/b.ts src/shared.ts\n' > "$COST_ROUTING_DATA/state/dispatch/xo.manifest"
o=$(dg PreToolUse xo builder v1); o=$(dg PreToolUse xo grunt v2)
echo "$o" | grep -q '"deny"' && echo "$o" | grep -q 'src/shared.ts' && { echo "  ok   an overlapping manifest does not unlock the guard"; pass=$((pass+1)); } || { echo "  FAIL overlapping manifest accepted: $o"; fail=$((fail+1)); }
# The same file repeated on ONE line is not an overlap, and comments are ignored.
printf '# plan\nbuilder\tsrc/a.ts src/a.ts\ngrunt\tsrc/b.ts\n' > "$COST_ROUTING_DATA/state/dispatch/xp.manifest"
o=$(dg PreToolUse xp builder y1); o=$(dg PreToolUse xp grunt y2)
[ -z "$o" ] && { echo "  ok   a disjoint manifest with comments still unlocks it"; pass=$((pass+1)); } || { echo "  FAIL disjoint manifest rejected: $o"; fail=$((fail+1)); }

# Fail OPEN on everything it cannot read.
o=$(dg PreToolUse x5 builder f1); o=$(dg PreToolUse x5 no-such-agent f2)
[ -z "$o" ] && { echo "  ok   unknown agent fails open"; pass=$((pass+1)); } || { echo "  FAIL blocked an unknown agent: $o"; fail=$((fail+1)); }
o=$(dg PreToolUse x6 builder g1); o=$(dg PreToolUse x6 "../../etc/passwd" g2)
[ -z "$o" ] && { echo "  ok   a path-shaped agent name fails open"; pass=$((pass+1)); } || { echo "  FAIL path traversal not failed open: $o"; fail=$((fail+1)); }
o=$(printf '{"hook_event_name":"PreToolUse","session_id":"x7"}' | "$H/dispatch-guard.sh")
[ -z "$o" ] && { echo "  ok   a payload with no agent fails open"; pass=$((pass+1)); } || { echo "  FAIL spoke on an empty payload: $o"; fail=$((fail+1)); }
o=$(dg PreToolUse x8 builder h1); o=$(COST_ROUTING_DISPATCH_OFF=1 dg PreToolUse x8 grunt h2)
[ -z "$o" ] && { echo "  ok   COST_ROUTING_DISPATCH_OFF disables it"; pass=$((pass+1)); } || { echo "  FAIL OFF ignored: $o"; fail=$((fail+1)); }

# A nested dispatch from inside a worker carries the PARENT's session id. Out of scope.
o=$(dg PreToolUse x9 builder j1); o=$(dg PreToolUse x9 grunt j2 ',"agent_id":"nested1"')
[ -z "$o" ] && { echo "  ok   a nested dispatch is not charged to the parent"; pass=$((pass+1)); } || { echo "  FAIL nested dispatch blocked: $o"; fail=$((fail+1)); }

# Writers are decided by `tools:` frontmatter, not a hardcoded list.
grep -qiE '^tools:.*(Edit|Write)' "$ROOT/agents/grunt.md" && grep -qiE '^tools:.*(Edit|Write)' "$ROOT/agents/builder.md" \
  && { echo "  ok   grunt and builder still declare Edit/Write"; pass=$((pass+1)); } || { echo "  FAIL writer agents no longer match the guard's test"; fail=$((fail+1)); }
for a in scout architect; do
  grep -qiE '^tools:.*(Edit|Write)' "$ROOT/agents/$a.md" && { echo "  FAIL $a now declares a write tool"; fail=$((fail+1)); } || { echo "  ok   $a is still read-only"; pass=$((pass+1)); }
done

# digest DOES declare Write — writing a digest file is its output, not a mutation. It
# opts out explicitly, and must fan out, because the context rules ask for exactly that.
grep -qiE '^concurrency:[[:space:]]*parallel' "$ROOT/agents/digest.md" \
  && { echo "  ok   digest declares concurrency: parallel"; pass=$((pass+1)); } || { echo "  FAIL digest lost its opt-out"; fail=$((fail+1)); }
o=$(dg PreToolUse xa digest p1); o=$(dg PreToolUse xa digest p2); o=$(dg PreToolUse xa digest p3)
[ -z "$o" ] && { echo "  ok   digest workers fan out despite declaring Write"; pass=$((pass+1)); } || { echo "  FAIL digest fan-out blocked: $o"; fail=$((fail+1)); }
o=$(dg PreToolUse xb builder q1); o=$(dg PreToolUse xb grunt q2)
echo "$o" | grep -q '"deny"' && { echo "  ok   the opt-out did not weaken the real rule"; pass=$((pass+1)); } || { echo "  FAIL guard no longer blocks two editors: $o"; fail=$((fail+1)); }

# Installed as a plugin, a worker is dispatched as <plugin>:<name>. The guard must
# resolve that to the plugin's own agents directory, and fail open on another plugin's.
o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xc cost-routing:builder r1); o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xc cost-routing:grunt r2)
echo "$o" | grep -q '"deny"' && { echo "  ok   plugin-prefixed writers are recognised"; pass=$((pass+1)); } || { echo "  FAIL plugin-prefixed writer not recognised: $o"; fail=$((fail+1)); }
o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xd cost-routing:scout s1); o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xd cost-routing:scout s2)
[ -z "$o" ] && { echo "  ok   plugin-prefixed read-only workers fan out"; pass=$((pass+1)); } || { echo "  FAIL plugin-prefixed reader blocked: $o"; fail=$((fail+1)); }
o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xe other-plugin:builder u1); o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xe other-plugin:builder u2)
[ -z "$o" ] && { echo "  ok   another plugin's agents fail open"; pass=$((pass+1)); } || { echo "  FAIL blocked another plugin's agent: $o"; fail=$((fail+1)); }

# The skill has to be loadable and must not fire on a single edit.
SK="$ROOT/skills/orchestrate/SKILL.md"
[ -f "$SK" ] && head -1 "$SK" | grep -q -- '---' && { echo "  ok   orchestrate skill exists with frontmatter"; pass=$((pass+1)); } || { echo "  FAIL skill missing or malformed"; fail=$((fail+1)); }
grep -q '^name: orchestrate' "$SK" && grep -q '^description: ' "$SK" && { echo "  ok   skill declares name and description"; pass=$((pass+1)); } || { echo "  FAIL skill frontmatter incomplete"; fail=$((fail+1)); }
grep -qi 'Do NOT use for a single edit' "$SK" && { echo "  ok   description excludes single edits"; pass=$((pass+1)); } || { echo "  FAIL description would over-trigger"; fail=$((fail+1)); }

# --- background workers: "returned" only means "launched" ---------------------------
# Claude Code reports a background worker's dispatch as finished the moment it starts.
# The marker must survive that, and go only when the worker itself stops.
o=$(dg PreToolUse xq builder b1)
o=$(dg PostToolUse xq builder b1 ',"tool_response":{"status":"async_launched","agentId":"ag1"}')
o=$(dg PreToolUse xq grunt b2)
echo "$o" | grep -q '"deny"' && { echo "  ok   a launched background writer still counts as running"; pass=$((pass+1)); } || { echo "  FAIL background writer forgotten at launch: $o"; fail=$((fail+1)); }
printf '{"hook_event_name":"SubagentStop","session_id":"xq","agent_id":"ag1","agent_type":"builder"}' | "$H/dispatch-guard.sh"
o=$(dg PreToolUse xq grunt b3)
[ -z "$o" ] && { echo "  ok   the marker goes when that worker stops"; pass=$((pass+1)); } || { echo "  FAIL marker survived SubagentStop: $o"; fail=$((fail+1)); }

# A dispatch that fails must not leave its marker behind.
o=$(dg PreToolUse xr builder f1); o=$(dg PostToolUseFailure xr builder f1); o=$(dg PreToolUse xr grunt f2)
[ -z "$o" ] && { echo "  ok   a failed dispatch frees the slot"; pass=$((pass+1)); } || { echo "  FAIL failed dispatch still blocks: $o"; fail=$((fail+1)); }

# Two dispatches arriving at the same moment: exactly one may pass.
races=0
for i in $(seq 1 40); do
  ( dg PreToolUse "xs$i" builder r1 > "$COST_ROUTING_DATA/r1.$i" ) &
  ( dg PreToolUse "xs$i" grunt r2 > "$COST_ROUTING_DATA/r2.$i" ) &
  wait
  n=$(cat "$COST_ROUTING_DATA/r1.$i" "$COST_ROUTING_DATA/r2.$i" | grep -c '"deny"')
  [ "$n" -eq 1 ] || { races=$((races+1)); echo "       run $i: denies=$n state=[$(ls "$COST_ROUTING_DATA/state/dispatch" | grep "^xs$i" | tr '\n' ' ')] markers=[$(ls "$COST_ROUTING_DATA/state/dispatch/xs$i" 2>&1 | tr '\n' ' ')]"; }
done
[ "$races" -eq 0 ] && { echo "  ok   simultaneous dispatches: exactly one passes, 40 of 40"; pass=$((pass+1)); } || { echo "  FAIL simultaneous dispatches both decided alike in $races of 40 runs"; fail=$((fail+1)); }

# An agent with no tools line inherits every tool, so it is a writer.
AD=$(mktemp -d); printf -- '---\nname: helper\ndescription: x\n---\nbody\n' > "$AD/helper.md"
o=$(COST_ROUTING_AGENT_DIR="$AD" dg PreToolUse xt helper h1); o=$(COST_ROUTING_AGENT_DIR="$AD" dg PreToolUse xt helper h2)
echo "$o" | grep -q '"deny"' && { echo "  ok   an agent with no tools line is treated as a writer"; pass=$((pass+1)); } || { echo "  FAIL toolless agent treated as read-only: $o"; fail=$((fail+1)); }
rm -rf "$AD"

# The built-in general-purpose agent can edit and has no definition file.
o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xu general-purpose g1); o=$(COST_ROUTING_AGENT_DIR= dg PreToolUse xu general-purpose g2)
echo "$o" | grep -q '"deny"' && { echo "  ok   two general-purpose agents are guarded"; pass=$((pass+1)); } || { echo "  FAIL general-purpose not guarded: $o"; fail=$((fail+1)); }

# Ids become file names. A crafted or empty one must touch nothing.
mkdir -p "$COST_ROUTING_DATA/state/dispatch/keep" && : > "$COST_ROUTING_DATA/state/dispatch/keep/m"
o=$(dg PreToolUse '../../escape' builder e1); o=$(dg PreToolUse '' builder e2)
[ -z "$o" ] && [ ! -e "$COST_ROUTING_DATA/escape" ] && [ ! -e "$COST_ROUTING_DATA/state/escape" ] && { echo "  ok   an unsafe session id is ignored"; pass=$((pass+1)); } || { echo "  FAIL unsafe session id was used"; fail=$((fail+1)); }
printf '{"session_id":"","cwd":"/tmp"}' | "$H/session-ledger.sh"
printf '{"session_id":"../keep","cwd":"/tmp"}' | "$H/session-ledger.sh"
[ -f "$COST_ROUTING_DATA/state/dispatch/keep/m" ] && { echo "  ok   session end with a bad id removes nothing"; pass=$((pass+1)); } || { echo "  FAIL session end removed another session's state"; fail=$((fail+1)); }
: > "$COST_ROUTING_DATA/state/dispatch/keep.manifest"
printf '{"session_id":"keep","cwd":"/tmp"}' | "$H/session-ledger.sh"
[ ! -e "$COST_ROUTING_DATA/state/dispatch/keep" ] && [ ! -e "$COST_ROUTING_DATA/state/dispatch/keep.manifest" ] && { echo "  ok   session end clears its own guard state"; pass=$((pass+1)); } || { echo "  FAIL own guard state left behind"; fail=$((fail+1)); }

# --- second review round ---------------------------------------------------------------
gok() { echo "  ok   $1"; pass=$((pass+1)); }
gbad() { echo "  FAIL $1"; fail=$((fail+1)); }
notype() { printf '{"hook_event_name":"PreToolUse","session_id":"%s","tool_name":"Agent","tool_use_id":"%s","tool_input":{}}' "$1" "$2" | "$H/dispatch-guard.sh"; }

# A dispatch that names no agent runs as the general-purpose agent, which can edit.
o=$(notype y1 n1); o=$(notype y1 n2)
echo "$o" | grep -q '"deny"' && gok "a dispatch with no agent type is guarded" || gbad "no agent type skipped the guard: $o"
o=$(dg PreToolUse y2 fork k1); o=$(dg PreToolUse y2 fork k2)
echo "$o" | grep -q '"deny"' && gok "two forks are guarded" || gbad "forks not guarded: $o"

# The tools line may be a list, and an agent may give up the editing tools by name.
AD=$(mktemp -d)
printf -- '---\nname: lister\ntools:\n  - Read\n  - Edit\n---\nbody\n' > "$AD/lister.md"
printf -- '---\nname: reader\ntools:\n  - Read\n  - Grep\n---\nbody\n' > "$AD/reader.md"
printf -- '---\nname: denied\ndisallowedTools: Edit, Write\n---\nbody\n' > "$AD/denied.md"
printf -- '---\nname: half\ndisallowedTools: Write\n---\nbody\n' > "$AD/half.md"
printf -- '---\nname: half2\ndisallowedTools: Edit\n---\nbody\n' > "$AD/half2.md"
printf -- '---\nname: blank\ntools:\ndescription: x\n---\nbody\n' > "$AD/blank.md"
printf -- '---\nname: todo\ntools: Read, TodoWrite\n---\nEdit Write in the body\n' > "$AD/todo.md"
two() { o=$(COST_ROUTING_AGENT_DIR="$AD" dg PreToolUse "$1" "$2" t1); COST_ROUTING_AGENT_DIR="$AD" dg PreToolUse "$1" "$2" t2; }
two y3 lister | grep -q '"deny"' && gok "a tools list that includes Edit is a writer" || gbad "list-form tools read as read-only"
[ -z "$(two y4 reader)" ] && gok "a tools list without editing tools is read-only" || gbad "read-only list blocked"
[ -z "$(two y5 denied)" ] && gok "an agent that gives up Edit and Write is read-only" || gbad "disallowedTools ignored"
two y6 half | grep -q '"deny"' && gok "giving up only Write still leaves a writer" || gbad "half-denied agent read as read-only"
two y6b half2 | grep -q '"deny"' && gok "giving up only Edit still leaves a writer" || gbad "Edit-only denial read as read-only"
two y6c blank | grep -q '"deny"' && gok "an empty tools entry inherits every tool" || gbad "empty tools read as read-only"
[ -z "$(two y7 todo)" ] && gok "TodoWrite is not an editing tool" || gbad "TodoWrite counted as Write"
rm -rf "$AD"

# Age limits. A started worker outlives the short limit; a small limit keeps fresh markers.
o=$(dg PreToolUse y8 builder w1)
o=$(dg PostToolUse y8 builder w1 ',"tool_response":{"status":"async_launched","agentId":"wk1"}')
touch -t "$(date -v-45M +%Y%m%d%H%M 2>/dev/null || date -d '45 minutes ago' +%Y%m%d%H%M)" "$COST_ROUTING_DATA/state/dispatch/y8/a-wk1"
o=$(dg PreToolUse y8 grunt w2)
echo "$o" | grep -q '"deny"' && gok "a worker running for 45 minutes still holds its slot" || gbad "long-running worker forgotten: $o"
touch -t "$(date -v-5H +%Y%m%d%H%M 2>/dev/null || date -d '5 hours ago' +%Y%m%d%H%M)" "$COST_ROUTING_DATA/state/dispatch/y8/a-wk1"
o=$(dg PreToolUse y8 grunt w3)
[ -z "$o" ] && gok "a worker marker older than the worker limit is dropped" || gbad "ancient worker marker kept: $o"
o=$(dg PreToolUse y9 builder q1)
touch -t "$(date -v-45M +%Y%m%d%H%M 2>/dev/null || date -d '45 minutes ago' +%Y%m%d%H%M)" "$COST_ROUTING_DATA/state/dispatch/y9/q1"
o=$(dg PreToolUse y9 grunt q2)
[ -z "$o" ] && gok "a dispatch that never reported back frees its slot after 30 minutes" || gbad "dead dispatch kept: $o"
o=$(COST_ROUTING_DISPATCH_TTL=59 dg PreToolUse y10 builder q1); o=$(COST_ROUTING_DISPATCH_TTL=59 dg PreToolUse y10 grunt q2)
echo "$o" | grep -q '"deny"' && gok "a limit under a minute keeps a fresh marker" || gbad "small limit dropped a fresh marker"
# A started worker's age counts from its launch, not from the dispatch.
o=$(dg PreToolUse y10b builder v1)
touch -t "$(date -v-20M +%Y%m%d%H%M 2>/dev/null || date -d '20 minutes ago' +%Y%m%d%H%M)" "$COST_ROUTING_DATA/state/dispatch/y10b/v1"
o=$(COST_ROUTING_WORKER_TTL=600 dg PostToolUse y10b builder v1 ',"tool_response":{"status":"async_launched","agentId":"wk2"}')
o=$(COST_ROUTING_WORKER_TTL=600 dg PreToolUse y10b grunt v2)
echo "$o" | grep -q '"deny"' && gok "a worker's age counts from its launch" || gbad "worker marker kept the dispatch's age: $o"
o=$(COST_ROUTING_DISPATCH_TTL=59 dg PreToolUse y10c builder u1)
touch -t "$(date -v-20S +%Y%m%d%H%M.%S 2>/dev/null || date -d '20 seconds ago' +%Y%m%d%H%M.%S)" "$COST_ROUTING_DATA/state/dispatch/y10c/u1"
o=$(COST_ROUTING_DISPATCH_TTL=59 dg PreToolUse y10c grunt u2)
echo "$o" | grep -q '"deny"' && gok "a limit under a minute keeps a 20-second-old marker" || gbad "small limit dropped a 20-second-old marker"
o=$(dg PreToolUse y11 builder z1)
o=$(dg PostToolUse y11 builder z1 ',"tool_response":{"status":"completed"}'); o=$(dg PreToolUse y11 grunt z2)
[ -z "$o" ] && gok "a foreground worker frees its slot when it returns" || gbad "foreground worker kept its slot: $o"

# Manifests that settle nothing.
mf() { printf "$2" > "$COST_ROUTING_DATA/state/dispatch/$1.manifest"; o=$(dg PreToolUse "$1" builder m1); dg PreToolUse "$1" grunt m2; }
mkdir -p "$COST_ROUTING_DATA/state/dispatch"
mf y12 '# plan to follow\n\n' | grep -q '"deny"' && gok "a manifest with only comments does not unlock" || gbad "comment-only manifest unlocked"
mf y13 'builder\ngrunt\n' | grep -q '"deny"' && gok "a manifest that names no file does not unlock" || gbad "file-less manifest unlocked"
mf y14 'builder ./src/a.ts\ngrunt src/a.ts\n' | grep -q 'src/a.ts' && gok "./file and file are the same file" || gbad "./ prefix hid an overlap"
[ -z "$(mf y15 'builder src/a.ts\ngrunt src/b.ts\n')" ] && gok "a disjoint manifest still unlocks" || gbad "disjoint manifest blocked"

# Turning the ledger off must not skip the clean-up.
LD=$(mktemp -d); mkdir -p "$LD/state/dispatch/zz"; : > "$LD/state/dispatch/zz/m"; : > "$LD/state/dispatch/zz.manifest"
printf '{"session_id":"zz","cwd":"/tmp"}' | COST_ROUTING_DATA="$LD" COST_ROUTING_LEDGER_OFF=1 "$H/session-ledger.sh"
[ ! -e "$LD/state/dispatch/zz" ] && [ ! -e "$LD/state/dispatch/zz.manifest" ] && gok "ledger off still clears guard state" || gbad "ledger off skipped the clean-up"
[ ! -e "$LD/telemetry/budget.jsonl" ] && gok "ledger off writes no ledger line" || gbad "ledger off still wrote"
printf '{"session_id":"zy","cwd":"/tmp"}' | COST_ROUTING_DATA="$LD" "$H/session-ledger.sh"
[ "$(ls -l "$LD/telemetry/budget.jsonl" 2>/dev/null | cut -c1-10)" = "-rw-------" ] && gok "the session ledger is owner-only" || gbad "session ledger permissions"
rm -rf "$LD"

# Every hook stays quiet and exits 0 on input it cannot use.
quiet=1
for hk in dispatch-guard.sh script-candidate.sh session-ledger.sh; do
  for payload in '' '[]' 'not json' '{"session_id":5,"tool_input":"x"}' '{"tool_name":"Bash","tool_input":{"command":["a"]}}'; do
    o=$(printf '%s' "$payload" | COST_ROUTING_DATA="$COST_ROUTING_DATA/junk" COST_ROUTING_SHAPE_LOG="$COST_ROUTING_DATA/junk.tsv" "$H/$hk" 2>&1); rc=$?
    [ -z "$o" ] && [ "$rc" -eq 0 ] || { quiet=0; echo "       $hk on [$payload]: rc=$rc out=$o"; }
  done
done
[ "$quiet" = 1 ] && gok "all hooks are silent and exit 0 on unusable input" || gbad "a hook complained about unusable input"

echo
echo "=== script-candidate ==="
# Builds hook JSON the same way t() does. $2 overrides the tool name.
mkjson() {
  printf '{"tool_name":"%s","tool_input":{"command":%s},"session_id":"test"}' \
    "${2:-Bash}" "$(jq -Rn --arg c "$1" '$c')"
}
SC_LOGS=""
newlog() { l=$(mktemp "${TMPDIR:-/tmp}/shapes.XXXXXX") ; : > "$l" ; SC_LOGS="$SC_LOGS $l" ; echo "$l" ; }
ok()   { echo "  ok   PASS  $1"; pass=$((pass+1)); }
bad()  { echo "  FAIL      $1"; fail=$((fail+1)); }

L=$(newlog)
sc() { # $1 = command, $2 = FIRE|QUIET, $3 = optional tool name
  out=$(mkjson "$1" "${3:-Bash}" | COST_ROUTING_SHAPE_LOG="$L" "$H/script-candidate.sh")
  if echo "$out" | grep -q 'SCRIPT CANDIDATE'; then got=FIRE; else got=QUIET; fi
  if [ "$got" = "$2" ]; then echo "  ok   $got  $1"; pass=$((pass+1))
  else echo "  FAIL got=$got want=$2  $1"; fail=$((fail+1)); fi
}

# silent on the first two runs, nudges on the third, silent again after
sc "./gradlew :android:app:testDebugUnitTest --console=plain"  QUIET
sc "./gradlew :android:app:testDebugUnitTest --console=plain"  QUIET
sc "./gradlew :android:app:testDebugUnitTest --console=plain"  FIRE
sc "./gradlew :android:app:testDebugUnitTest --console=plain"  QUIET

# navigation and printing are never script candidates
sc "ls -la --color=never /home/x/code/app/src"   QUIET
sc "ls -la --color=never /home/x/code/app/lib"   QUIET
sc "ls -la --color=never /home/x/code/app/test"  QUIET
sc "cd /home/x/code/app && pwd"    QUIET
sc "cd /home/x/code/lib && pwd"    QUIET
sc "cd /home/x/code/web && pwd"    QUIET

# already scripted, or one of ours: nothing left to suggest
sc "bash .claude/scripts/audit.sh --mode full --out report ABC-1"  QUIET
sc "bash .claude/scripts/audit.sh --mode full --out report ABC-2"  QUIET
sc "bash .claude/scripts/audit.sh --mode full --out report ABC-3"  QUIET
sc "ctx-usage --file /tmp/t101.jsonl"  QUIET
sc "ctx-usage --file /tmp/t102.jsonl"  QUIET
sc "ctx-usage --file /tmp/t103.jsonl"  QUIET

# a non-Bash tool is ignored outright
sc "grep -rn --include=x pattern src" QUIET Read
sc "grep -rn --include=x pattern src" QUIET Read
sc "grep -rn --include=x pattern src" QUIET Read

# differing literals, paths and numbers must collapse to ONE shape
LG=$(newlog)
scl() { mkjson "$1" | COST_ROUTING_SHAPE_LOG="$LG" "$H/script-candidate.sh"; }
g1=$(scl 'grep -rn "fooBar" src/main/java')
g2=$(scl 'grep -rn "bazQux" app/src/other')
g3=$(scl 'grep -rn "zapZip" lib/src/third')
if echo "$g3" | grep -q 'SCRIPT CANDIDATE' && ! echo "$g1$g2" | grep -q 'SCRIPT CANDIDATE'; then
  ok "three different greps collapse to one shape"
else
  bad "shape grouping: want quiet,quiet,fire across differing args"
fi

# distinct shapes must NOT be conflated
LD=$(newlog)
scd() { mkjson "$1" | COST_ROUTING_SHAPE_LOG="$LD" "$H/script-candidate.sh"; }
d1=$(scd 'grep -rn "x" src'); d2=$(scd './gradlew :app:lint'); d3=$(scd 'git log --oneline -20')
if echo "$d1$d2$d3" | grep -q 'SCRIPT CANDIDATE'; then
  bad "distinct shapes were conflated into one count"
else
  ok "three unlike commands stay three shapes"
fi

# fires at 3 and at 10, and at most twice per shape
LT=$(newlog); fires=""
for i in $(seq 1 12); do
  o=$(mkjson './gradlew :app:lintDebug --console=plain' | COST_ROUTING_SHAPE_LOG="$LT" "$H/script-candidate.sh")
  echo "$o" | grep -q 'SCRIPT CANDIDATE' && fires="${fires}${i},"
done
if [ "$fires" = "3,10," ]; then ok "fires at 3 and 10 only (got $fires)"
else bad "threshold pattern: got '$fires' want '3,10,'"; fi

# a literal credential must never reach the shape ledger
LS=$(newlog)
mkjson 'curl -H "Authorization: Bearer sk-live-9f3a2b7c1dee" https://api.example.com/v1/me' \
  | COST_ROUTING_SHAPE_LOG="$LS" "$H/script-candidate.sh" >/dev/null
if grep -q 'sk-live' "$LS"; then bad "quoted credential reached the shape ledger"
else ok "quoted credential stripped before the ledger"; fi

LS2=$(newlog)
mkjson 'FIGMA_TOKEN=9f3a2b7c1dee4455 node scripts/pull-tokens.js' \
  | COST_ROUTING_SHAPE_LOG="$LS2" "$H/script-candidate.sh" >/dev/null
if grep -q '9f3a2b7c1dee' "$LS2"; then bad "inline env credential reached the shape ledger"
else ok "inline env credential stripped before the ledger"; fi

# the kill switch
LO=$(newlog)
oo=$(mkjson './gradlew :app:assembleDebug' | COST_ROUTING_SHAPE_OFF=1 COST_ROUTING_SHAPE_LOG="$LO" "$H/script-candidate.sh")
if [ -s "$LO" ] || [ -n "$oo" ]; then bad "COST_ROUTING_SHAPE_OFF did not disable the hook"
else ok "COST_ROUTING_SHAPE_OFF disables the hook"; fi

# numbers must collapse, or a differing --limit makes every run a brand-new shape.
# Regression: written with \b this matched nothing under BSD sed and went unnoticed,
# because the credential tests above passed via the quoting and VAR= rules instead.
LN=$(newlog)
scn() { mkjson "$1" | COST_ROUTING_SHAPE_LOG="$LN" "$H/script-candidate.sh"; }
n1=$(scn 'git log --oneline -20')
n2=$(scn 'git log --oneline -50')
n3=$(scn 'git log --oneline -5')
if echo "$n3" | grep -q 'SCRIPT CANDIDATE' && ! echo "$n1$n2" | grep -q 'SCRIPT CANDIDATE'; then
  ok "differing numeric args collapse to one shape"
else
  bad "number normalisation: want quiet,quiet,fire across -20/-50/-5"
fi

# a BARE credential-shaped token — outside quotes, outside VAR= — must still be scrubbed
LS3=$(newlog)
mkjson 'node tool.js --api-key 9f3a2b7c1dee4455 --verbose' \
  | COST_ROUTING_SHAPE_LOG="$LS3" "$H/script-candidate.sh" >/dev/null
if grep -q '9f3a2b7c1dee' "$LS3"; then bad "bare credential token reached the shape ledger"
else ok "bare credential token stripped before the ledger"; fi

# Arguments are never stored, quoted or not: a value can be a password.
LV=$(newlog)
scv() { mkjson "$1" | COST_ROUTING_SHAPE_LOG="$LV" "$H/script-candidate.sh" >/dev/null; }
scv 'curl -H x --token ghp_FAKEtoken123XYZ https://example.test/api'
scv 'mysql -u bob -pFakeHunter2 mydb -e status'
scv 'curl -u bob:FakePass9 https://example.test/a'
scv "$(printf 'docker run --rm \\\n  -e API_KEY=FakeKey77 \\\n  ghp_FAKEbare image:tag')"
scv "$(printf 'python3 -m tool --verbose --out x\nghp_FAKEsecondline')"
scv "$(printf 'kubectl apply -f - <<EOF\napi_key: FakeKeyZZ\nEOF')"
scv 'TOKEN=FakeEnv1 npm run build -- --prod'
if [ ! -s "$LV" ]; then bad "value tests logged nothing, so they prove nothing"
elif grep -qiE 'fake|ghp_|bob' "$LV"; then bad "an argument value reached the shape ledger: $(grep -iE 'fake|ghp_|bob' "$LV" | head -1 | cut -f3)"
else ok "no argument value reaches the ledger ($(wc -l < "$LV" | tr -d ' ') shapes checked)"; fi
if grep -q 'curl -H A --token A' "$LV" && grep -q 'npm run A -- --prod' "$LV"; then ok "program, subcommand and flag names are kept"
else bad "shape lost its structure: $(cut -f3 "$LV" | head -3 | tr '\n' '|')"; fi
# The log must be owner-only even when the hook is the one that creates it.
PD=$(mktemp -d); chmod 755 "$PD"
mkjson 'gradle build --console=plain --offline' | ( umask 022; COST_ROUTING_SHAPE_LOG="$PD/new/shapes.tsv" "$H/script-candidate.sh" >/dev/null )
perm=$(ls -l "$PD/new/shapes.tsv" 2>/dev/null | cut -c1-10)
[ "$perm" = "-rw-------" ] && ok "a newly created ledger is readable by its owner only" || bad "new ledger permissions are [$perm]"
rm -rf "$PD"

# Exact shapes: what is skipped as a unit, and where scanning stops.
shape() { LX=$(newlog); mkjson "$1" | COST_ROUTING_SHAPE_LOG="$LX" "$H/script-candidate.sh" >/dev/null; cut -f3 "$LX"; }
eqs() { got=$(shape "$1"); [ "$got" = "$2" ] && ok "shape: $3" || bad "shape: $3: got [$got], want [$2]"; }
eqs "$(printf 'gradle build --offline\ngit status --short')" 'gradle build --offline' "only the first line is read"
eqs 'mytool --in x <<EOT --trailing' 'mytool --in A' "a here-document marker ends the scan"
eqs 'mytool --x $(git log --oneline) --y' 'mytool --x A --y' "a command substitution is one value"
eqs 'mytool --x `git log --oneline` --y' 'mytool --x A --y' "a backtick substitution is one value"
eqs 'mytool --aa > out.txt --bb 2>&1' 'mytool --aa --bb' "a redirection and its target are dropped"
eqs 'git commit -m "a b" --amend' 'git commit -m A --amend' "a listed subcommand is kept"
eqs 'git frobnicate-secret --amend' 'git A --amend' "an unlisted subcommand is not kept"
eqs 'A_B=1 ./bin/tool -v -xyz --name=val --flag' 'A_B=A tool -v -xA --name=A --flag' "names kept, values replaced"

# Generated attack: a marked value is planted in every argument position and quoting
# style this list can combine, and must never reach the ledger. Three things are kept
# by design and so are never the marker: the command word, the name in NAME=value, and
# the name of a --flag.
LF=$(newlog); S='Zq9MARKzq9=='; cases=0
fz() { cases=$((cases+1)); mkjson "$1" | COST_ROUTING_SHAPE_LOG="$LF" "$H/script-candidate.sh" >/dev/null 2>&1; }
NL='
'
SQ="'"
for v in "$S" "$S\"x\"" "${S}${SQ}x${SQ}" "$S\\ x" "$S\$(x)" "-p$S" "--token=$S" "--token $S" "x=$S" "$SQ$S$SQ" "\"$S\"" "\"a $S b\"" "${SQ}a; $S b$SQ" "\"a; $S b\"" \
         "\"a \\\"; $S b\\\" c\"" "\"don${SQ}t\" --pw ${SQ}x; $S y$SQ" "abc\\;$S" "abc\\ $S" "\$(echo $S)" "\"\$(curl \"a b\" $S \"c\")\"" \
         "\`echo $S\`" "<(echo $S)" "\"first line; $S${NL}second $S line\"" "${SQ}first; $S${NL}second $S$SQ" \
         "\${VAR:-$S}" "\$'a\\'; $S b'" "https://u:$S@h.test/p?k=$S" "a|x $S" "a;x $S;b" "a&&x $S" \
         "<<<$S" "<<< \"$S\"" "> $S" "2>$S" "&> $S" "-$S" "--=$S" "--a=b=$S" "{$S,x}" "~/$S" "*$S*" "!$S" "#$S" "x #$S"; do
  for t in "curl -H x %s https://h.test" "git %s" "git commit -m %s --amend" "docker run --rm -e K=%s img sh -c %s" "mytool sub %s --verbose" \
           "TOKEN=x npm run build -- %s" "cat f | xargs -I{} tool %s | tee out" "sudo -u root tool %s && other %s" "if tool %s; then tool2 %s; fi" \
           "(cd d && make %s)" "kubectl %s apply -f -" "env A=1 prog %s"; do
    fz "${t//%s/$v}"
  done
done
# Unclosed quotes, once per command: two of them in one command would close each other
# and leave the text between them genuinely unquoted.
for v in "\"unclosed; $S and more" "${SQ}unclosed; $S and more" "\$(unclosed $S" "\`unclosed $S" "\$'unclosed\\'; $S"; do
  for t in "curl -H x %s" "git commit -m %s" "mytool sub --flag %s" "a | b %s"; do fz "${t//%s/$v}"; done
done
fz "TOKEN=$S npm run build --prod"
fz "A=1 TOKEN=\"$S\" B='$S' npm run build --prod"
fz "export TOKEN=$S OTHER=\"$S\" && npm run build"
fz "$(printf 'kubectl apply -f - <<EOF\ntoken: %s\nEOF' "$S")"
fz "$(printf 'python3 tool.py --a 1\n%s --b' "$S")"
fz "$(printf 'docker run \\\n  -e K=%s \\\n  %s img' "$S" "$S")"
if [ ! -s "$LF" ]; then bad "generated attack logged nothing, so it proves nothing"
elif grep -q 'Zq9' "$LF"; then bad "generated attack: a value reached the ledger in $(grep -c 'Zq9' "$LF") of $cases cases, first: $(grep 'Zq9' "$LF" | head -1 | cut -f3)"
else ok "generated attack: no value reaches the ledger ($cases commands, $(wc -l < "$LF" | tr -d ' ') logged)"; fi
if cut -f3 "$LF" | grep -qE '[^A-Za-z0-9_ .+=|;&-]'; then bad "ledger holds a character outside the allowed set: $(cut -f3 "$LF" | grep -E '[^A-Za-z0-9_ .+=|;&-]' | head -1)"
else ok "ledger lines use only the allowed characters"; fi

rm -f $SC_LOGS 2>/dev/null

echo
echo "=== ctx-usage ==="
U="$ROOT/bin/ctx-usage"; TD=$(mktemp -d)
row() { printf '{"message":{"id":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":0,"cache_read_input_tokens":%s,"output_tokens":%s}}}\n' "$1" "$2" "$3" "$4"; }
{ row m1 10 100 1; row m1 10 100 5; row m2 10 200 5; row m2 10 200 5; row m2 10 200 5; } > "$TD/s.jsonl"
out=$("$U" --file "$TD/s.jsonl")
echo "$out" | grep -qE '^requests +: 2$' && ok "each response is counted once" || bad "responses double-counted: $(echo "$out" | grep requests)"
echo "$out" | grep -qE '^cache_read *: 300 ' && ok "usage is taken once per response" || bad "usage summed per line: $(echo "$out" | grep cache_read)"
mkdir -p "$TD/s/subagents"; { row w1 0 1000 0; row w1 0 1000 0; } > "$TD/s/subagents/agent-a.jsonl"
out=$("$U" --file "$TD/s.jsonl")
echo "$out" | grep -qE '^workers +: 1K +[(]1 worker' && ok "worker transcripts are counted" || bad "workers missing: $(echo "$out" | grep workers)"
echo "$out" | grep -qE '^TOTAL +: 1K$' && ok "the total includes workers" || bad "total wrong: $(echo "$out" | grep TOTAL)"
echo '{"type":"summary"}' > "$TD/empty.jsonl"
out=$("$U" --file "$TD/empty.jsonl" 2>&1)
echo "$out" | grep -q 'no usage recorded' && ! echo "$out" | grep -qiE 'unbound|division' && ok "a transcript with no usage is reported cleanly" || bad "empty transcript: $out"
# A transcript cut off mid-line must not hide the lines around it.
{ row b1 0 100 0; printf '{"message":{"id":"b2","usa'; echo; row b3 0 300 0; } > "$TD/broken.jsonl"
out=$("$U" --file "$TD/broken.jsonl" 2>&1)
echo "$out" | grep -qE '^requests +: 2$' && ok "a broken line does not hide later lines" || bad "broken line: $(echo "$out" | grep requests)"
mkdir -p "$TD/broken/subagents"
for k in 1 2 3; do { row "c$k" 0 100000 0; printf '{"message":{"id":"cut'; } > "$TD/broken/subagents/agent-$k.jsonl"; done
out=$("$U" --file "$TD/broken.jsonl" 2>&1)
echo "$out" | grep -qE '^workers +: 300K ' && ok "worker transcripts ending mid-line are all counted" || bad "worker undercount: $(echo "$out" | grep workers)"
row z1 0 0 0 > "$TD/zero.jsonl"
out=$("$U" --file "$TD/zero.jsonl" 2>&1)
echo "$out" | grep -qiE 'division|unbound|error' && bad "all-zero usage: $out" || ok "all-zero usage prints no error"
# The listing: OUT% is the main session's output over the main session's tokens.
mkdir -p "$TD/cfg/projects/-Users-someone-proj/aaaa/subagents"
row p1 0 900 100 > "$TD/cfg/projects/-Users-someone-proj/aaaa.jsonl"
row p2 0 9000 0 > "$TD/cfg/projects/-Users-someone-proj/aaaa/subagents/agent-x.jsonl"
out=$(CLAUDE_CONFIG_DIR="$TD/cfg" COST_ROUTING_DATA="$TD/data" "$U" 2>&1)
echo "$out" | grep -E '^10K ' | grep -q ' 10\.00%' && ok "the listing totals workers and keeps OUT% to the main session" || bad "listing: $(echo "$out" | sed -n '3p')"
out=$(CLAUDE_CONFIG_DIR="$TD/none" COST_ROUTING_DATA="$TD/data" "$U" 2>&1)
echo "$out" | grep -qiE 'no such|division|unbound' && bad "no transcripts: $out" || ok "no transcripts at all prints no error"
rm -rf "$TD"

echo "================================"
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
