#!/bin/bash
# Exercises the plugin's hooks. Reads no secrets — only checks the guards' verdicts.
# Runs against this checkout and a throwaway data directory, never the installed plugin.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
H="$ROOT/hooks"
export COST_ROUTING_DATA=$(mktemp -d)
export CLAUDE_PLUGIN_ROOT="$ROOT"
export COST_ROUTING_AGENT_DIR="$ROOT/agents"
# Never the developer's own agents, projects or settings.
export CLAUDE_CONFIG_DIR=$(mktemp -d) CLAUDE_PROJECT_DIR=$(mktemp -d)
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
printf 'builder:\tsrc/a.ts\ngrunt:\tsrc/b.ts\n' > "$COST_ROUTING_DATA/state/dispatch/x3.manifest"
o=$(dg PreToolUse x3 builder m1); o=$(dg PreToolUse x3 grunt m2)
[ -z "$o" ] && { echo "  ok   a manifest permits parallel writers"; pass=$((pass+1)); } || { echo "  FAIL manifest ignored: $o"; fail=$((fail+1)); }
: > "$COST_ROUTING_DATA/state/dispatch/x4.manifest"
o=$(dg PreToolUse x4 builder n1); o=$(dg PreToolUse x4 grunt n2)
echo "$o" | grep -q '"deny"' && { echo "  ok   an EMPTY manifest is not a decision"; pass=$((pass+1)); } || { echo "  FAIL empty manifest accepted: $o"; fail=$((fail+1)); }

# A manifest that gives one file to two workers has not settled ownership. It must not
# unlock the guard, and the denial must name the file.
printf 'builder:\tsrc/a.ts src/shared.ts\ngrunt:\tsrc/b.ts src/shared.ts\n' > "$COST_ROUTING_DATA/state/dispatch/xo.manifest"
o=$(dg PreToolUse xo builder v1); o=$(dg PreToolUse xo grunt v2)
echo "$o" | grep -q '"deny"' && echo "$o" | grep -q 'src/shared.ts' && { echo "  ok   an overlapping manifest does not unlock the guard"; pass=$((pass+1)); } || { echo "  FAIL overlapping manifest accepted: $o"; fail=$((fail+1)); }
# The same file repeated on ONE line is not an overlap, and comments are ignored.
printf '# plan\nbuilder:\tsrc/a.ts src/a.ts\ngrunt:\tsrc/b.ts\n' > "$COST_ROUTING_DATA/state/dispatch/xp.manifest"
o=$(dg PreToolUse xp builder y1); o=$(dg PreToolUse xp grunt y2)
[ -z "$o" ] && { echo "  ok   a disjoint manifest with comments still unlocks it"; pass=$((pass+1)); } || { echo "  FAIL disjoint manifest rejected: $o"; fail=$((fail+1)); }

# Fail OPEN on everything it cannot read.
o=$(dg PreToolUse x5 builder f1); o=$(dg PreToolUse x5 no-such-agent f2)
[ -z "$o" ] && { echo "  ok   unknown agent fails open"; pass=$((pass+1)); } || { echo "  FAIL blocked an unknown agent: $o"; fail=$((fail+1)); }
# A name is matched literally. One that is a path or a pattern matches no agent.
o=$(dg PreToolUse x6 "[a-z]+" g1); o=$(dg PreToolUse x6 "[a-z]+" g2)
[ -z "$o" ] && { echo "  ok   a pattern-shaped agent name matches no agent"; pass=$((pass+1)); } || { echo "  FAIL pattern-shaped name matched an agent: $o"; fail=$((fail+1)); }
o=$(dg PreToolUse x6b "../agents/builder" g1); o=$(dg PreToolUse x6b "../agents/builder" g2)
[ -z "$o" ] && { echo "  ok   a path-shaped agent name matches no agent"; pass=$((pass+1)); } || { echo "  FAIL path-shaped name matched an agent: $o"; fail=$((fail+1)); }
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
mkdir -p "$COST_ROUTING_DATA/state/victim" && : > "$COST_ROUTING_DATA/state/victim/m"
printf '{"session_id":"../victim","cwd":"/tmp"}' | "$H/session-ledger.sh"
printf '{"session_id":"keep/../keep","cwd":"/tmp"}' | "$H/session-ledger.sh"
[ -f "$COST_ROUTING_DATA/state/victim/m" ] && [ -f "$COST_ROUTING_DATA/state/dispatch/keep/m" ] && { echo "  ok   session end with a bad id removes nothing"; pass=$((pass+1)); } || { echo "  FAIL session end removed another session's state"; fail=$((fail+1)); }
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
printf -- '---\nname: denied\ndisallowedTools: Edit, Write, NotebookEdit\n---\nbody\n' > "$AD/denied.md"
printf -- '---\nname: half\ndisallowedTools: Write\n---\nbody\n' > "$AD/half.md"
printf -- '---\nname: half2\ndisallowedTools: Edit\n---\nbody\n' > "$AD/half2.md"
printf -- '---\nname: blank\ntools:\ndescription: x\n---\nbody\n' > "$AD/blank.md"
printf -- '---\nname: todo\ntools: Read, TodoWrite\n---\nEdit Write in the body\n' > "$AD/todo.md"
two() { o=$(COST_ROUTING_AGENT_DIR="$AD" dg PreToolUse "$1" "$2" t1); COST_ROUTING_AGENT_DIR="$AD" dg PreToolUse "$1" "$2" t2; }
two y3 lister | grep -q '"deny"' && gok "a tools list that includes Edit is a writer" || gbad "list-form tools read as read-only"
[ -z "$(two y4 reader)" ] && gok "a tools list without editing tools is read-only" || gbad "read-only list blocked"
[ -z "$(two y5 denied)" ] && gok "an agent that gives up Edit, Write and NotebookEdit is read-only" || gbad "disallowedTools ignored"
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
touch -t "$(date -v-45M +%Y%m%d%H%M 2>/dev/null || date -d '45 minutes ago' +%Y%m%d%H%M)" "$COST_ROUTING_DATA/state/dispatch/y9/t-q1"
o=$(dg PreToolUse y9 grunt q2)
[ -z "$o" ] && gok "a dispatch that never reported back frees its slot after 30 minutes" || gbad "dead dispatch kept: $o"
o=$(COST_ROUTING_DISPATCH_TTL=59 dg PreToolUse y10 builder q1); o=$(COST_ROUTING_DISPATCH_TTL=59 dg PreToolUse y10 grunt q2)
echo "$o" | grep -q '"deny"' && gok "a limit under a minute keeps a fresh marker" || gbad "small limit dropped a fresh marker"
# A started worker's age counts from its launch, not from the dispatch.
o=$(dg PreToolUse y10b builder v1)
touch -t "$(date -v-20M +%Y%m%d%H%M 2>/dev/null || date -d '20 minutes ago' +%Y%m%d%H%M)" "$COST_ROUTING_DATA/state/dispatch/y10b/t-v1"
o=$(COST_ROUTING_WORKER_TTL=600 dg PostToolUse y10b builder v1 ',"tool_response":{"status":"async_launched","agentId":"wk2"}')
o=$(COST_ROUTING_WORKER_TTL=600 dg PreToolUse y10b grunt v2)
echo "$o" | grep -q '"deny"' && gok "a worker's age counts from its launch" || gbad "worker marker kept the dispatch's age: $o"
o=$(COST_ROUTING_DISPATCH_TTL=59 dg PreToolUse y10c builder u1)
touch -t "$(date -v-20S +%Y%m%d%H%M.%S 2>/dev/null || date -d '20 seconds ago' +%Y%m%d%H%M.%S)" "$COST_ROUTING_DATA/state/dispatch/y10c/t-u1"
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
mf y14 'builder: ./src/a.ts\ngrunt: src/a.ts\n' | grep -q 'src/a.ts' && gok "./file and file are the same file" || gbad "./ prefix hid an overlap"
[ -z "$(mf y15 'builder: src/a.ts\ngrunt: src/b.ts\n')" ] && gok "a disjoint manifest still unlocks" || gbad "disjoint manifest blocked"

# --- third review round: strict reading, safe-side defaults -----------------------------
AD=$(mktemp -d); mkdir -p "$AD/team/sub"
def() { printf -- "$2" > "$AD/$1"; }
# Definitions whose name cannot be read for certain count for every agent, so they
# live in a folder of their own.
ADW=$(mktemp -d); defw() { printf -- "$2" > "$ADW/$1"; }
def renamed-file.md '---\nname: realname\ntools: Read, Edit\n---\n'
def team/sub/deep.md '---\nname: deepone\ntools: Read, Write\n---\n'
def crlf.md '---\r\nname: crlf\r\ntools: Read, Edit\r\n---\r\n'
def trail.md '--- \nname: trail\ntools: Read, Edit\n--- \n'
def commented.md '---\nname: commented\ntools:\n  - Read\n  # the next one edits\n\n  - Edit\n---\n'
def flow.md '---\nname: flow\ntools: [Read,\n  Edit]\n---\n'
def flow1.md '---\nname: flow1\ntools: [Read, Grep]\n---\n'
def never.md '---\nname: never\ntools: Read, Edit\nconcurrency: parallel-never\n---\n'
def par.md '---\nname: par\ntools: Read, Write\nconcurrency: "parallel"  # output only\n---\n'
def flat.md '---\nname: flat\ntools:\n- Read\n- Grep\n---\n'
def flatdis.md '---\nname: flatdis\ndisallowedTools:\n- Edit\n- Write\n- NotebookEdit\n---\n'
def note.md '---\nname: note\ntools: Read, Grep # no Edit here\n---\n'
def mcp.md '---\nname: mcp\ntools: Read, mcp__jira__*\n---\n'
def minus.md '---\nname: minus\ntools: Read, Edit, Write\ndisallowedTools: Edit, Write\n---\n'
def star.md '---\nname: star\ntools: "*"\n---\n'
def nb.md '---\nname: nb\ntools: Read, NotebookEdit\n---\n'
def multi.md '---\nname: multi\ntools: Read, MultiEdit\n---\n'
def lower.md '---\nname: lower\nTools: read, edit\n---\n'
def open.md '---\nname: open\ntools: Read\n'
def nofm.md 'name: nofm\ntools: Read\n'
def odd.md '---\nname: odd\ntools:\n  Read\n  Grep\n---\n'
defw byfile.md '---\ndescription: no name line\ntools: Read, Edit\n---\n'
def crlfread.md '---\r\nname: crlfread\r\ntools: Read, Grep\r\n---\r\n'
def trailread.md '--- \nname: trailread\ntools: Read\n---\t\n'
def nofm2.md 'name: nofm2\ntools: Read\n---\n'
def commentread.md '---\nname: commentread\ntools:\n  - Read\n  # only reading\n\n  - Grep\n---\n'
def odd2.md '---\nname: odd2\ntools:\n  - Read\n  Edit\n---\n'
def pat.md '---\nname: pat\ntools: Read, Bash(git log *), Grep\n---\n'
is_editor() { two "$1" "$2" | grep -q '"deny"' && gok "editor: $3" || gbad "read as read-only: $3"; }
is_reader() { [ -z "$(two "$1" "$2")" ] && gok "read-only: $3" || gbad "blocked as an editor: $3"; }
is_editor z1 realname "found by its name line, not its file name"
is_editor z2 deepone "found in a subfolder"
is_editor z3 crlf "a definition with Windows line endings"
is_editor z4 trail "a --- line with a trailing space"
is_editor z5 commented "a comment and a blank line inside the tools list"
is_editor z6 flow "a [..] list that continues on the next line"
is_reader z7 flow1 "a [..] list without editing tools"
is_editor z8 never "concurrency: parallel-never is not parallel"
is_editor z9 par "concurrency: parallel followed by a comment (comments are not accepted)"
is_reader z10 flat "an unindented list without editing tools"
is_reader z11 flatdis "the three editing tools given up in an unindented list"
is_editor z12 note "a comment after the tools (comments are not accepted)"
is_reader z13 mcp "a tool name that merely contains *"
is_editor z14 minus "editing tools listed and also given up (not a form the guard accepts)"
is_editor z15 star "tools: \"*\""
is_editor z16 nb "NotebookEdit"
is_editor z17 multi "MultiEdit"
is_editor z18 lower "keys and tool names in another case"
is_editor z19 open "frontmatter that never closes"
is_editor z20 nofm "a file with no frontmatter"
is_editor z21 odd "a tools block that is not a list"
is_reader z22 pat "a tool with a pattern in parentheses"
AD="$ADW" is_editor z23 byfile "found by its file name when it has no name line"
is_reader z24 crlfread "a read-only definition with Windows line endings"
is_reader z25 trailread "a read-only definition with spaces after ---"
is_editor z26 nofm2 "a --- that closes frontmatter which never opened"
is_editor z27 commentread "a comment inside a tools list (comments are not accepted)"
is_editor z28 odd2 "a line under tools that is not a list item"
# Fourth round: only exact forms prove an agent read-only.
def cont.md '---\nname: cont\ntools: Read, Grep,\n  Edit, Write\n---\n'
def cont2.md '---\nname: cont2\ntools: Read, Grep\n  Edit\n---\n'
def spaced.md '---\nname: spaced\ntools: Read Grep Edit Write\n---\n'
def semi.md '---\nname: semi\ntools: Read; Edit\n---\n'
def dashsp.md '---\nname: dashsp\ntools:\n  - Read Edit\n---\n'
def capkey.md '---\nname: capkey\nTools: Read\n---\n'
def lowdis.md '---\nname: lowdis\ndisallowedtools: Edit, Write, NotebookEdit\n---\n'
def lowtool.md '---\nname: lowtool\ndisallowedTools: edit, write, notebookedit\n---\n'
def twodis.md '---\nname: twodis\ndisallowedTools: Edit, Write\n---\n'
def alias.md '---\nname: alias\ntools: *e\n---\n'
def qkey.md '---\nname: qkey\ntools: Read\n"tools": Edit\n---\n'
def dupkey.md '---\nname: dupkey\ntools: Read\ntools: Read\n---\n'
def esc.md '---\nname: esc\ntools: "E\\x64it"\n---\n'
def nul.md '---\nname: nul\ntools: null\n---\n'
def unknown.md '---\nname: unknown\ntools: Read, SomeNewTool\n---\n'
def lowread.md '---\nname: lowread\ntools: read, grep\n---\n'
defw nn-file.md '---\nname: notename # the deploy agent\ntools: Read, Edit\n---\n'
def qn-file.md '---\nname: "qname"\ntools: Read, Edit\n---\n'
def twin-a.md '---\nname: twin\ntools: Read\n---\n'
def twin-b.md '---\nname: twin\ntools: Read, Edit\n---\n'
def shadow.md '---\nname: something-else\ntools: Read, Edit\n---\n'
def body.md '---\nname: carrier\ntools: Read, Edit\n---\nThis text mentions\nname: bodyname\n'
def space.md '---\nname: Deploy Bot\ntools: Read, Edit\n---\n'
def mcpok.md '---\nname: mcpok\ntools: Read, mcp__jira__get_issue, mcp__figma__*, Bash(git log *, git show *)\n---\n'
def allsafe.md '---\nname: allsafe\ndescription: "Finds things: quickly, and # safely"\n\ntools: Read, Grep, Glob, Bash, LSP, WebFetch\nmodel: opus\n---\n'
ln -s "$AD/renamed-file.md" "$AD/linked.md" 2>/dev/null
mkdir -p "$AD/real-elsewhere"; printf -- '---\nname: viadir\ntools: Read, Write\n---\n' > "$AD/real-elsewhere/v.md"
mkdir -p "$AD/outer"; ln -s "$AD/real-elsewhere" "$AD/outer/linkdir" 2>/dev/null
is_editor z60 cont "tools continued on an indented line after a trailing comma"
is_editor z61 cont2 "an indented line after a tools value"
is_editor z62 spaced "tools separated by spaces"
is_editor z63 semi "tools separated by a semicolon"
is_editor z64 dashsp "two tools on one list line"
is_editor z65 capkey "the key spelled Tools"
is_editor z66 lowdis "the key spelled disallowedtools"
is_editor z67 lowtool "given-up tools in lower case"
is_editor z68 twodis "only Edit and Write given up, NotebookEdit kept"
is_editor z69 alias "a YAML alias as the tools value"
is_editor z70 qkey "a second, quoted tools key"
is_editor z71 dupkey "the tools key given twice"
is_editor z72 esc "a tool name written with an escape"
is_editor z73 nul "tools: null"
is_editor z74 unknown "a tool the guard does not know"
is_editor z75 lowread "tool names in lower case"
AD="$ADW" is_editor z76 notename "a name line with a comment"
is_editor z77 qname "a quoted name"
is_editor z78 twin "two definitions of one name, one of which edits"
is_editor z79 shadow "a file named for the agent whose name line says otherwise"
is_editor z80 bodyname "a name line in the body of another definition"
is_editor z81 "Deploy Bot" "a name with a space"
is_editor z82 REALNAME "a name in another case"
is_editor z83 linked "a symlinked definition file"
is_editor z84 viadir "a definition inside a symlinked folder"
def paren.md '---\nname: paren\ntools: Read(a) Edit\n---\n'
def noedit.md '---\nname: noedit\ndisallowedTools: Write, NotebookEdit\n---\n'
def nowrite.md '---\nname: nowrite\ndisallowedTools: Edit, NotebookEdit\n---\n'
def serial.md '---\nname: serial\ntools: Read, Grep\nconcurrency: serial\n---\n'
def serialw.md '---\nname: serialw\ntools: Read, Edit\nconcurrency: serial\n---\n'
is_editor z97 paren "a second tool after a pattern"
is_editor z98 noedit "Edit not given up"
is_editor z99 nowrite "Write not given up"
is_editor z100 serialw "an editor with another concurrency value"
is_reader z101 serial "a read-only agent with another concurrency value"
is_reader z85 mcpok "MCP tools and a pattern with a comma"
is_reader z86 allsafe "a read-only definition with a quoted description and a blank line"
# Fifth round.
def patdis.md '---\nname: patdis\ndisallowedTools: Edit(docs/**), Write(docs/**), NotebookEdit(docs/**)\n---\n'
def patdis2.md '---\nname: patdis2\ndisallowedTools: Edit(docs/**), Write, NotebookEdit\n---\n'
def crcomment.md '---\nname: crcomment\ntools:\n  - Read\n  # note\r  - Edit\n---\n'
def crtail.md '---\nname: crtail\ntools:\n  - Read # note\r  - Edit\n---\n'
def mlq.md '---\nname: mlq\ndescription: "some text\nconcurrency: parallel\nend: x"\ntools: Read, Edit\n---\n'
def mlq2.md '---\nname: mlq2\ndescription: "Use this to\ntools: Read\nmore: yes"\n---\n'
def dashes.md '---\nname: dashes\ndescription: Reviews code --- read only\ntools: Read, Grep\n---\n'
def block.md '---\nname: block\ndescription: |\n  several lines\ntools: Read\n---\n'
def colonval.md '---\nname: colonval\ndescription: Use it for this: reading\ntools: Read\n---\n'
def parbad.md '---\nname: parbad\ntools: Read, Edit\n# a comment\nconcurrency: parallel\n---\n'
def dupconc.md '---\nname: dupconc\ntools: Read\nconcurrency: parallel\nconcurrency: parallel\n---\n'
def mcploose.md '---\nname: mcploose\ntools: Read, mcpwrite\n---\n'
def nel.md '---\nname: nel\ntools: Read\xc2\x85tools2: Edit\n---\n'
def ctl.md '---\nname: ctl\ntools: Read\x0b\n---\n'
def colon-name.md '---\nname: team:editor\ntools: Read, Edit\n---\n'
def cw.md '---\nname: code-writer\ntools: Read, Edit\n---\n'
def qdis.md '---\nname: qdis\ntools: "Read", "Grep"\n---\n'
is_editor z110 patdis "editing tools given up for a pattern only"
is_editor z111 patdis2 "one editing tool given up for a pattern only"
is_editor z112 crcomment "a list item hidden behind a carriage return in a comment"
is_editor z113 crtail "a list item hidden behind a carriage return after an item"
is_editor z114 mlq "a parallel line inside a quoted description that spans lines"
is_editor z115 mlq2 "a tools line inside a quoted description that spans lines"
is_editor z116 dashes "--- inside a value"
is_editor z117 block "a description that spans lines"
is_editor z118 colonval "a plain value with a colon and a space"
is_editor z119 parbad "parallel in a definition that is not in the exact form"
is_editor z120 dupconc "concurrency given twice"
is_editor z121 mcploose "a tool whose name only starts with mcp"
is_editor z122 nel "a next-line character inside a value"
is_editor z123 ctl "a control character inside a value"
is_editor z124 team:editor "an agent of your own with a colon in its name"
is_editor z125 "Code Writer" "a name written with a space for a dash"
is_editor z126 code_writer "a name written with an underscore for a dash"
is_editor z127 qdis "quoted tool names"
# A definition whose name cannot be read counts for every agent.
defw wreader.md '---\nname: wreader\ntools: Read\n---\n'
AD="$ADW" is_editor z128 wreader "a read-only agent beside a definition with an unreadable name"
wild() { W=$(mktemp -d); printf -- "$1" > "$W/other-file.md"; printf -- '---\nname: clean\ntools: Read\n---\n' > "$W/clean.md"; AD="$W" is_editor "$2" clean "an editor hidden behind $3"; rm -rf "$W"; }
wild '---\n"name": qk\ntools: Read, Edit\n---\n' z129 "a quoted name key"
wild '---\nname:\n  nextline\ntools: Read, Edit\n---\n' z130 "a name on the next line"
wild '---\nname: >-\n  folded\ntools: Read, Edit\n---\n' z131 "a folded name"
wild '---\nname: !!str tagged\ntools: Read, Edit\n---\n' z132 "a tagged name"
wild '---\nname: "esc\\x61ped"\ntools: Read, Edit\n---\n' z133 "a name with an escape"
wild '---\nname: decoy\n"name": real\ntools: Read, Edit\n---\n' z134 "a second, quoted name key"
wild '---\n  name: indented\n  tools: Read, Edit\n---\n' z135 "an indented frontmatter"
wild '---\ntools: Read, Edit\n---\n' z136 "a definition with no name"
W=$(mktemp -d); printf -- '# Notes\nname: nothing\n' > "$W/README.md"; printf -- '---\nname: clean\ntools: Read\n---\n' > "$W/clean.md"
AD="$W" is_reader z137 clean "a file with no frontmatter does not count for other agents"
# A folder too large or not fully readable counts as holding an editor.
for k in $(seq 1 501); do printf -- '---\nname: filler%s\ntools: Read\n---\n' "$k" > "$W/f$k.md"; done
AD="$W" is_editor z138 clean "more than 500 definitions in a folder"
rm -f "$W"/f*.md; mkdir "$W/locked"; chmod 000 "$W/locked"
if [ "$(id -u)" != 0 ]; then AD="$W" is_editor z139 clean "a subfolder that cannot be read"; fi
chmod 700 "$W/locked"; rm -rf "$W"
# Breakages that no test noticed when the code was broken on purpose.
def hashy.md '---\nname: hashy\ndescription: reads #not a comment\ntools: Read\n---\n'
def ctl.md '---\nname: ctl\ndescription: a\033b\ntools: Read\n---\n'
def nel.md '---\nname: nel\ndescription: a\302\205b\ntools: Read\n---\n'
def lsep.md '---\nname: lsep\ndescription: a\342\200\250b\ntools: Read\n---\n'
def psep.md '---\nname: psep\ndescription: a\342\200\251b\ntools: Read\n---\n'
def lonecr.md '---\nname: lonecr\ndescription: a\rb\ntools: Read\n---\n'
def stray.md '---\nname: stray\ntools: Read\n- Grep\n---\n'
def strayb.md '---\nname: strayb\ntools:\n  - Read\nmodel: sonnet\n  - Grep\n---\n'
is_editor q1 hashy "a value with a # after a space"
is_editor q2 ctl "a control character in a value"
is_editor q3 nel "a next-line character in a value"
is_editor q4 lsep "a line-separator character in a value"
is_editor q5 psep "a paragraph-separator character in a value"
is_editor q6 lonecr "a lone carriage return inside a line"
is_editor q7 stray "a list item that belongs to no key"
is_editor q8 strayb "a list item after another key"
if [ "$(id -u)" != 0 ]; then
  W=$(mktemp -d); printf -- '---\nname: clean\ntools: Read\n---\n' > "$W/clean.md"
  printf -- '---\nname: locked\ntools: Read\n---\n' > "$W/locked.md"; chmod 000 "$W/locked.md"
  AD="$W" is_editor q9 clean "a definition beside one that cannot be read"
  chmod 600 "$W/locked.md"; rm -rf "$W"
fi
wild ' ---\nname: zz\ntools: Read, Edit\n---\n' q10 "an indented opening line"
wild '--- #c\nname: zz\ntools: Read, Edit\n---\n' q11 "an opening line with a comment"
wild '\357\273\277---\nname: zz\ntools: Read, Edit\n---\n' q12 "a byte-order mark"

iso() { printf '{"hook_event_name":"PreToolUse","session_id":"%s","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"builder","isolation":"worktree"}}' "$1" "$2" | "$H/dispatch-guard.sh"; }
o=$(dg PreToolUse z87 builder i1); o=$(iso z87 i2)
[ -z "$o" ] && gok "an editor given its own worktree is not blocked" || gbad "worktree-isolated editor blocked: $o"
o=$(dg PreToolUse z87 grunt i3)
echo "$o" | grep -q '"deny"' && gok "and it does not free the slot for the others" || gbad "worktree dispatch freed the slot"
o=$(dg PreToolUse z88 claude c1); o=$(dg PreToolUse z88 General-Purpose c2)
echo "$o" | grep -q '"deny"' && gok "the built-in agents count as editors, in any case" || gbad "built-in agents not guarded: $o"
o=$(COST_ROUTING_DISPATCH_TTL=0 dg PreToolUse z89 builder t1)
touch -t "$(date -v-3H +%Y%m%d%H%M 2>/dev/null || date -d '3 hours ago' +%Y%m%d%H%M)" "$COST_ROUTING_DATA/state/dispatch/z89/t-t1"
o=$(COST_ROUTING_DISPATCH_TTL=0 dg PreToolUse z89 grunt t2)
echo "$o" | grep -q '"deny"' && gok "a limit of 0 never drops a marker" || gbad "limit 0 dropped a marker"

# Definitions are looked up in the project, the personal folder and the plugin.
PJ=$(mktemp -d); mkdir -p "$PJ/proj/.claude/agents/team" "$PJ/home/agents"
printf -- '---\nname: projwriter\ntools: Read, Edit\n---\n' > "$PJ/proj/.claude/agents/team/pw.md"
printf -- '---\nname: homewriter\ntools: Read, Write\n---\n' > "$PJ/home/agents/hw.md"
printf -- '---\nname: both\ntools: Read\n---\n' > "$PJ/proj/.claude/agents/both.md"
printf -- '---\nname: both\ntools: Read, Edit\n---\n' > "$PJ/home/agents/both.md"
real() { o=$(COST_ROUTING_AGENT_DIR= CLAUDE_PROJECT_DIR="$PJ/proj" CLAUDE_CONFIG_DIR="$PJ/home" COST_ROUTING_DATA="$COST_ROUTING_DATA" dg PreToolUse "$1" "$2" r1)
         COST_ROUTING_AGENT_DIR= CLAUDE_PROJECT_DIR="$PJ/proj" CLAUDE_CONFIG_DIR="$PJ/home" COST_ROUTING_DATA="$COST_ROUTING_DATA" dg PreToolUse "$1" "$2" r2; }
real z90 projwriter | grep -q '"deny"' && gok "a project agent is found" || gbad "project agent not found"
real z91 homewriter | grep -q '"deny"' && gok "a personal agent is found" || gbad "personal agent not found"
real z92 both | grep -q '"deny"' && gok "a read-only project agent does not hide a personal editor of the same name" || gbad "project definition hid the personal editor"
real z93 cost-routing:builder | grep -q '"deny"' && gok "a plugin agent is found from the plugin folder" || gbad "plugin agent not found"
[ -z "$(real z94 cost-routing:scout)" ] && gok "a read-only plugin agent is let through" || gbad "plugin scout blocked"
real q13 Cost-Routing:builder | grep -q '"deny"' && gok "the plugin prefix is matched in any case" || gbad "Cost-Routing:builder not found"
real q14 builder | grep -q '"deny"' && gok "a plugin agent is found by its bare name" || gbad "bare plugin agent name not found"
[ -z "$(real z95 cost-routing:projwriter)" ] && gok "a plugin-prefixed name is not looked up in the project" || gbad "plugin prefix searched the project"
[ -z "$(real z96 otherplugin:projwriter)" ] && gok "another plugin's agent is let through" || gbad "other plugin's agent blocked"
rm -rf "$PJ"

# Every agent this plugin ships is read as intended.
for a in scout architect oracle; do [ -z "$(real "zs$a" "cost-routing:$a")" ] && gok "$a is read-only" || gbad "$a is blocked as an editor"; done
[ -z "$(real zsdigest cost-routing:digest)" ] && gok "digest is parallel" || gbad "digest is blocked"
for a in grunt builder; do real "zs$a" "cost-routing:$a" | grep -q '"deny"' && gok "$a is an editor" || gbad "$a is not guarded"; done
rm -rf "$AD"

# Manifests are read strictly, and one that cannot be read exactly does not unlock.
m_denies() { mf "$1" "$2" | grep -q '"deny"' && gok "manifest refused: $3" || gbad "manifest accepted: $3"; }
m_opens() { [ -z "$(mf "$1" "$2")" ] && gok "manifest accepted: $3" || gbad "manifest refused: $3"; }
m_denies q15 'builder:\ngrunt: src/a.ts\n' "a worker line with no file"
P=$(i=0; while [ $i -lt 250 ]; do printf ' d/f%s' $i; i=$((i+1)); done)
Q=$(i=0; while [ $i -lt 250 ]; do printf ' g/f%s' $i; i=$((i+1)); done)
m_opens q16 "builder:$P\ngrunt:$Q\n" "500 paths"
m_denies q17 "builder:$P x/y\ngrunt:$Q\n" "501 paths"
if [ "$(id -u)" != 0 ]; then
  printf 'builder: a\ngrunt: b\n' > "$COST_ROUTING_DATA/state/dispatch/q18.manifest"; chmod 000 "$COST_ROUTING_DATA/state/dispatch/q18.manifest"
  o=$(dg PreToolUse q18 builder m1); o=$(dg PreToolUse q18 grunt m2)
  echo "$o" | grep -q 'could not be read' && gok "a manifest that cannot be read is refused, and the denial says so" || gbad "unreadable manifest: $o"
  chmod 600 "$COST_ROUTING_DATA/state/dispatch/q18.manifest"
fi
m_denies z30 'builder: src/a.ts, src/b.ts\ngrunt: src/a.ts\n' "the same file after a comma"
m_denies z31 'builder: src//a.ts\ngrunt: src/a.ts\n' "the same file with a doubled slash"
m_denies z32 'builder: src/./a.ts\ngrunt: src/a.ts\n' "the same file through ./"
m_denies z33 'builder: src/\ngrunt: src/a.ts\n' "a folder and a file inside it"
m_denies z34 'builder: src\ngrunt: src/deep/a.ts\n' "a folder and a file deep inside it"
m_denies z35 'builder: src/a.ts\r\ngrunt: src/a.ts\n' "the same file, one line with a Windows line ending"
m_denies z36 'builder: /abs/src/a.ts\ngrunt: src/b.ts\n' "an absolute path"
m_denies z37 'builder: src/../a.ts\ngrunt: src/b.ts\n' "a path with .."
m_denies z38 'builder: src/*.ts\ngrunt: lib/b.ts\n' "a pattern"
m_denies z39 'builder: .\ngrunt: lib/b.ts\n' "the whole project"
m_denies z45 'builder: src/a.ts,src/b.ts\ngrunt: src/b.ts\n' "two paths joined by a comma"
m_denies z46 'builder: src/a.ts;src/b.ts\ngrunt: src/b.ts\n' "two paths joined by a semicolon"
m_denies z47 'builder: src/A.ts\ngrunt: src/a.ts\n' "the same file in another case"
m_denies z48 'builder: src/a.ts:1-50\ngrunt: src/a.ts:51-99\n' "line ranges of one file"
m_denies z49 'builder: "src/a.ts"\ngrunt: src/a.ts\n' "a quoted path"
m_denies z49b 'builder: `src/a.ts`\ngrunt: src/a.ts\n' "a backticked path"
m_denies z49c 'builder: $PWD/src/a.ts\ngrunt: src/a.ts\n' "a path with a variable"
m_denies z49d 'src/a.ts\nsrc/a.ts lib/b.ts\n' "lines with no worker column"
m_denies z49e 'builder: src/a.ts\ngrunt\n' "a line that names no file"
m_denies z49f 'builder: src/a\xc2\xa0b.ts\ngrunt: src/c.ts\n' "a no-break space"
m_denies z49g 'builder: src/caf\xc3\xa9.ts\ngrunt: src/c.ts\n' "a non-ASCII path"
m_denies z49h 'builder: src/a.ts\rgrunt: src/a.ts\n' "a lone carriage return"
m_denies z49i '| builder | src/a.ts |\n| grunt | src/b.ts |\n' "a Markdown table"
m_denies z49j 'builder: ~/src/a.ts\ngrunt: src/b.ts\n' "a home-relative path"
big=$(awk 'BEGIN { printf "builder"; for (i = 1; i <= 501; i++) printf " f%d.ts", i; printf "\\ngrunt: g.ts\\n" }')
m_denies z49k "$big" "more than 500 paths"
m_denies z49l 'src/a.ts lib/x.ts\nsrc/b.ts lib/y.ts\n' "lines that start with a path, not a worker"
m_opens z49m 'builder: src/a.ts\r\ngrunt: src/b.ts\r\n' "a manifest with Windows line endings"
m_denies z49n 'builder: src/b.ts\0 src/a.ts\ngrunt: src/a.ts\n' "a path hidden behind a NUL byte"
m_denies z49o 'Makefile src/a.ts\nMakefile src/b.ts\n' "a first column with no colon"
m_denies z49p 'builder src/a.ts\ngrunt src/b.ts\n' "worker names with no colon"
m_opens z49q 'builder: src/a.ts\nbuilder: src/b.ts\n' "the same worker on two lines with different files"
# An accepted manifest still records the dispatch.
printf 'builder: src/a.ts\ngrunt: src/b.ts\n' > "$COST_ROUTING_DATA/state/dispatch/z49r.manifest"
o=$(dg PreToolUse z49r builder m1); rm -f "$COST_ROUTING_DATA/state/dispatch/z49r.manifest"; o=$(dg PreToolUse z49r grunt m2)
echo "$o" | grep -q '"deny"' && gok "a dispatch made under a manifest is still counted afterwards" || gbad "manifest dispatch left no marker"
m_opens z40 'builder: src/a.ts, src/b.ts\ngrunt: src/c.ts lib/\n# note\n' "disjoint files with commas and a comment"
m_opens z41 'builder: src/ab.ts\ngrunt: src/a.ts src/abc\n' "names that only share a prefix"
m_opens z41b 'builder: src/a\ngrunt: src/ab.ts\n' "a folder and a file that only starts with its name"
m_opens z42 'builder: src/a.ts src/a.ts\ngrunt: lib\n' "a file repeated on its own line"
mf z43 'builder: src/a.ts\ngrunt: src/a.ts\n' | grep -q 'src/a.ts' && gok "the refusal names the file" || gbad "refusal does not name the file"
mf z44 'builder: /abs/a.ts\n' | grep -q 'relative to the project' && gok "the refusal says how to write paths" || gbad "refusal does not explain the format"

# Event order and repeats.
printf '{"hook_event_name":"SubagentStop","session_id":"z50","agent_id":"early1"}' | "$H/dispatch-guard.sh"
o=$(dg PreToolUse z50 builder e1)
o=$(dg PostToolUse z50 builder e1 ',"tool_response":{"status":"async_launched","agentId":"early1"}'); o=$(dg PreToolUse z50 grunt e2)
[ -z "$o" ] && gok "a stop that arrives before the launch report still frees the slot" || gbad "early stop left the slot taken: $o"
printf '{"hook_event_name":"SubagentStop","session_id":"z52","agent_id":"stranger"}' | "$H/dispatch-guard.sh"
o=$(dg PreToolUse z52 builder s1)
[ -z "$o" ] && gok "a stop for a worker the guard never saw blocks nothing" || gbad "unknown stop blocked a dispatch: $o"
o=$(dg PreToolUse z51 builder d1); o=$(dg PreToolUse z51 builder d1)
[ -z "$o" ] && gok "a repeated event for the same dispatch does not block itself" || gbad "duplicate event denied itself: $o"
o=$(dg PreToolUse z51 grunt d2)
echo "$o" | grep -q '"deny"' && gok "and the slot is still taken for another dispatch" || gbad "duplicate event freed the slot"

# A stop and a launch report arriving together must not leave a marker behind.
left=0
for i in $(seq 1 30); do
  o=$(dg PreToolUse "zr$i" builder k1)
  ( dg PostToolUse "zr$i" builder k1 ',"tool_response":{"status":"async_launched","agentId":"rw"}' ) &
  ( printf '{"hook_event_name":"SubagentStop","session_id":"zr%s","agent_id":"rw"}' "$i" | "$H/dispatch-guard.sh" ) &
  wait
  [ -z "$(ls "$COST_ROUTING_DATA/state/dispatch/zr$i" | grep -v '^d-')" ] || left=$((left+1))
done
[ "$left" -eq 0 ] && gok "a stop racing its launch report leaves no marker, 30 of 30" || gbad "stop/launch race left a marker in $left of 30 runs"

# The stop and the launch report both wait for the lock before touching the markers.
SD="$COST_ROUTING_DATA/state/dispatch"
o=$(dg PreToolUse zl1 builder k1); : > "$SD/zl1.lock"
( dg PostToolUse zl1 builder k1 ',"tool_response":{"status":"async_launched","agentId":"lw"}' ) & sleep 0.4
[ -f "$SD/zl1/t-k1" ] && [ ! -f "$SD/zl1/a-lw" ] && gok "a launch report waits for the lock" || gbad "launch report did not wait for the lock"
rm -f "$SD/zl1.lock"; wait
[ -f "$SD/zl1/a-lw" ] && gok "and carries on once it is free" || gbad "launch report lost after the lock was freed"
: > "$SD/zl1.lock"
( printf '{"hook_event_name":"SubagentStop","session_id":"zl1","agent_id":"lw"}' | "$H/dispatch-guard.sh" ) & sleep 0.4
[ -f "$SD/zl1/a-lw" ] && gok "a stop waits for the lock" || gbad "stop did not wait for the lock"
rm -f "$SD/zl1.lock"; wait
[ ! -f "$SD/zl1/a-lw" ] && gok "and carries on once it is free" || gbad "stop lost after the lock was freed"

# Launch reports: only a finished worker frees its slot.
held() { o=$(dg PreToolUse "$1" builder k1); o=$(dg PostToolUse "$1" builder k1 "$2"); dg PreToolUse "$1" grunt k2 | grep -q '"deny"'; }
held zp1 ',"tool_response":{"status":"teammate_spawned","agent_id":"bob@team"}' && gok "an unknown launch status keeps the slot" || gbad "unknown launch status freed the slot"
held zp2 ',"tool_response":{"status":"async_launched"}' && gok "a launch with no worker id keeps the slot" || gbad "launch with no id freed the slot"
held zp3 ',"tool_response":{"status":"async_launched","agentId":"bob@team"}' && gok "a launch with an odd worker id keeps the slot" || gbad "launch with an odd id freed the slot"
[ -f "$SD/zp3/t-k1" ] && gok "and an odd worker id is never used as a file name" || gbad "marker renamed after an odd id"
held zp4 ',"tool_response":"launched"' && gok "a launch report that is plain text keeps the slot" || gbad "text launch report freed the slot"
held zp5 ',"tool_response":{"status":"async_launched","agent_id":"w5"}' && gok "the other spelling of the worker id is read" || gbad "agent_id spelling not read"
[ -f "$SD/zp5/a-w5" ] && gok "and the marker is kept under that id" || gbad "marker not renamed for agent_id"
held zp6 ',"tool_response":{"status":"completed","agentId":"w6"}' && gbad "a finished worker kept the slot" || gok "a finished worker frees the slot"
# A foreground worker stops before its dispatch reports back: no note may be left.
o=$(dg PreToolUse zp7 builder k1); printf '{"hook_event_name":"SubagentStop","session_id":"zp7","agent_id":"w7"}' | "$H/dispatch-guard.sh"
o=$(dg PostToolUse zp7 builder k1 ',"tool_response":{"status":"completed","agentId":"w7"}')
[ -z "$(ls "$SD/zp7")" ] && gok "a foreground worker leaves nothing behind" || gbad "left behind: $(ls "$SD/zp7")"
# An old stop note does not free a worker launched later under the same id.
o=$(dg PreToolUse zp8 builder k1); : > "$SD/zp8/d-w8"; touch -t "$(date -v-10M +%Y%m%d%H%M 2>/dev/null || date -d '10 minutes ago' +%Y%m%d%H%M)" "$SD/zp8/d-w8"
o=$(dg PostToolUse zp8 builder k1 ',"tool_response":{"status":"async_launched","agentId":"w8"}')
dg PreToolUse zp8 grunt k2 | grep -q '"deny"' && gok "an old stop note does not free a running worker" || gbad "old stop note freed a running worker"
# An id that is not a plain id never becomes a file name.
mkdir -p "$SD/zp9/d-x"; printf '{"hook_event_name":"SubagentStop","session_id":"zp9","agent_id":"x/../../zp-escaped"}' | "$H/dispatch-guard.sh"
[ ! -e "$SD/zp-escaped" ] && gok "a crafted worker id writes nothing outside the session" || gbad "crafted worker id escaped"
# Time limits.
old() { touch -t "$(date -v-"$2"M +%Y%m%d%H%M 2>/dev/null || date -d "$2 minutes ago" +%Y%m%d%H%M)" "$1"; }
o=$(COST_ROUTING_DISPATCH_TTL=119 dg PreToolUse zt1 builder k1); touch -t "$(date -v-70S +%Y%m%d%H%M.%S 2>/dev/null || date -d '70 seconds ago' +%Y%m%d%H%M.%S)" "$SD/zt1/t-k1"
COST_ROUTING_DISPATCH_TTL=119 dg PreToolUse zt1 grunt k2 | grep -q '"deny"' && gok "a limit of 119 seconds is not cut to one minute" || gbad "limit rounded down"
o=$(dg PreToolUse zt2 builder k1); old "$SD/zt2/t-k1" 120
e=$(COST_ROUTING_DISPATCH_TTL=0900 dg PreToolUse zt2 grunt k2 2>&1)
[ -z "$e" ] && gok "a limit written with a leading 0 is read as a plain number" || gbad "leading-0 limit: $e"
o=$(dg PreToolUse zt3 builder k1); old "$SD/zt3/t-k1" 20
e=$(COST_ROUTING_DISPATCH_TTL=abc dg PreToolUse zt3 grunt k2 2>&1)
echo "$e" | grep -q '"deny"' && ! echo "$e" | grep -qi 'integer expression\|too great' && gok "a limit that is not a number falls back to the default" || gbad "bad limit: $e"
o=$(dg PreToolUse zt4 builder k1); o=$(dg PostToolUse zt4 builder k1 ',"tool_response":{"status":"async_launched","agentId":"w4"}'); old "$SD/zt4/a-w4" 120
dg PreToolUse zt4 grunt k2 | grep -q '"deny"' && gok "a launched worker is still counted after two hours" || gbad "launched worker dropped before its limit"
rm -f "$SD/zt4/t-k2"; old "$SD/zt4/a-w4" 300
[ -z "$(dg PreToolUse zt4 grunt k3)" ] && gok "and dropped after its four-hour limit" || gbad "launched worker never dropped"
# A lock left behind by a crash is cleared.
mkdir -p "$SD"; : > "$SD/zt5.lock"; old "$SD/zt5.lock" 5
o=$(dg PreToolUse zt5 builder k1)
[ ! -e "$SD/zt5.lock" ] && gok "a stale lock is cleared" || gbad "stale lock left in place"
# Found by the sixth review.
o=$(dg PreToolUse zr1 builder k1); old "$SD/zr1/t-k1" 31
o=$(dg PostToolUse zr1 builder k1 ',"tool_response":{"status":"async_launched","agentId":"w1"}')
[ -f "$SD/zr1/a-w1" ] && gok "a launch reported after the time limit is still recorded" || gbad "late launch report lost its marker"
dg PreToolUse zr1 grunt k2 | grep -q '"deny"' && gok "and it still holds the slot" || gbad "late-launched worker not counted"
o=$(dg PreToolUse zr2 builder d-1)
dg PreToolUse zr2 grunt k2 | grep -q '"deny"' && gok "a dispatch id that looks like a stop note is still counted" || gbad "d- dispatch id not counted"
o=$(dg PreToolUse zr3 builder a-1); o=$(dg PreToolUse zr3 grunt k2); old "$SD/zr3/t-a-1" 45
[ -z "$(dg PreToolUse zr3 grunt k3)" ] && gok "a dispatch id that looks like a worker marker expires like any dispatch" || gbad "a- dispatch id kept for the worker limit"
o=$(dg PreToolUse zr4 builder k1)
dg PreToolUse zr4 grunt '' | grep -q '"deny"' && gok "a second editor with no dispatch id is refused" || gbad "id-less second editor allowed"
dg PreToolUse zr4 grunt 'x/y' | grep -q '"deny"' && gok "a second editor with an odd dispatch id is refused" || gbad "odd-id second editor allowed"
[ -z "$(dg PreToolUse zr5 builder '')" ] && gok "a first editor with no dispatch id is allowed" || gbad "id-less first editor refused"
mkdir -p "$SD/zr6"; : > "$COST_ROUTING_DATA/state/victim6"
o=$(dg PostToolUseFailure zr6 builder '../../victim6'); o=$(dg PostToolUse zr6 builder '../../victim6' ',"tool_response":{"status":"completed"}')
[ -f "$COST_ROUTING_DATA/state/victim6" ] && gok "a crafted dispatch id removes nothing outside the session" || gbad "crafted dispatch id deleted a file"
o=$(dg PreToolUse zr7 builder k1); : > "$SD/zr7.lock"
o=$(dg PreToolUse zr7 grunt k2)
[ -f "$SD/zr7.lock" ] && gok "a lock held by someone else is not removed" || gbad "another holder's lock removed"
rm -f "$SD/zr7.lock"
o=$(dg PreToolUse zr8 builder k1); : > "$SD/zr8/d-w8"; old "$SD/zr8/d-w8" 5
o=$(dg PostToolUse zr8 builder k1 ',"tool_response":{"status":"async_launched","agentId":"w8"}')
[ -f "$SD/zr8/a-w8" ] && gok "a stop note five minutes old is not honoured" || gbad "old stop note freed the slot"
o=$(dg PreToolUse zr9 builder k1); old "$SD/zr9/t-k1" 40
[ -z "$(COST_ROUTING_DISPATCH_TTL=99999999999 dg PreToolUse zr9 grunt k2)" ] && gok "an absurdly long limit falls back to the default" || gbad "over-long limit accepted"

# hooks.json must register every event the guard relies on.
hj="$ROOT/hooks/hooks.json"
for ev in PreToolUse PostToolUse PostToolUseFailure SubagentStop; do
  jq -e --arg e "$ev" '.hooks[$e] | map(.hooks[].command) | join(" ") | test("dispatch-guard.sh")' "$hj" >/dev/null 2>&1 \
    && gok "hooks.json runs the guard on $ev" || gbad "hooks.json does not run the guard on $ev"
done
jq -e '.hooks.PostToolUse | map(select(.matcher == "Bash") | .hooks[].command) | join(" ") | test("script-candidate.sh")' "$hj" >/dev/null 2>&1 && gok "hooks.json runs the script note on Bash" || gbad "script note not registered"
jq -e '.hooks.SessionEnd | map(.hooks[].command) | join(" ") | test("session-ledger.sh")' "$hj" >/dev/null 2>&1 && gok "hooks.json runs the ledger on SessionEnd" || gbad "ledger not registered"
for ev in PreToolUse PostToolUse PostToolUseFailure; do
  jq -e --arg e "$ev" '.hooks[$e] | map(select(.hooks[].command | test("dispatch-guard.sh"))) | length == 1 and all(.matcher == "^(Agent|Task)$")' "$hj" >/dev/null 2>&1 \
    && gok "on $ev the guard is matched to the Agent and Task tools" || gbad "guard matcher changed on $ev"
done

# The session ledger's final context.
LD=$(mktemp -d)
urow() { printf '{"message":{"id":"%s","usage":{"input_tokens":5,"cache_creation_input_tokens":0,"cache_read_input_tokens":%s,"output_tokens":1}}}\n' "$1" "$2"; }
fin() { printf '{"session_id":"%s","cwd":"/tmp","transcript_path":"%s"}' "$1" "$2" | COST_ROUTING_DATA="$LD" "$H/session-ledger.sh"; tail -n 1 "$LD/telemetry/budget.jsonl" | jq -r '.final_context'; }
{ urow a 150000; printf '{"message":{"id":"cut","usa'; } > "$LD/t1.jsonl"
[ "$(fin f1 "$LD/t1.jsonl")" = 150005 ] && gok "final context survives a cut-off last line" || gbad "cut-off last line lost the final context"
{ urow a 150000; echo '{"message":"a plain string"}'; echo '[1,2]'; echo 'not json'; } > "$LD/t2.jsonl"
[ "$(fin f2 "$LD/t2.jsonl")" = 150005 ] && gok "final context survives odd lines" || gbad "odd lines lost the final context"
{ urow a 150000; printf '{"message":{"id":"syn","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":0}}}\n'; } > "$LD/t3.jsonl"
[ "$(fin f3 "$LD/t3.jsonl")" = 150005 ] && gok "final context skips an entry with no tokens" || gbad "zero-usage entry became the final context"
urow a '"150000"' > "$LD/t3b.jsonl"
[ "$(fin f3b "$LD/t3b.jsonl")" = 5 ] && gok "a token count written as text counts as 0" || gbad "text token count was used"
urow a -100 > "$LD/t3c.jsonl"
[ "$(fin f3c "$LD/t3c.jsonl")" = 5 ] && gok "a negative token count counts as 0" || gbad "negative token count was used"
{ urow a 150000; i=0; while [ $i -lt 401 ]; do echo '{"type":"note"}'; i=$((i+1)); done; } > "$LD/t3d.jsonl"
[ "$(fin f3d "$LD/t3d.jsonl")" = 150005 ] && gok "final context is found even 400 lines from the end" || gbad "usage far from the end was missed"
{ urow a 150000; for k in $(seq 1 90); do echo '{"type":"note"}'; done; } > "$LD/t4.jsonl"
[ "$(fin f4 "$LD/t4.jsonl")" = 150005 ] && gok "final context is found behind 90 trailing lines" || gbad "trailing lines hid the final context"
[ "$(fin f5 "$LD/missing.jsonl")" = 0 ] && gok "a missing transcript records 0" || gbad "missing transcript"

{ urow a 150000; for k in $(seq 1 300); do echo '{"type":"note"}'; done; } > "$LD/t5.jsonl"
[ "$(fin s5 "$LD/t5.jsonl")" = "150005" ] && gok "usage 300 lines from the end is still found" || gbad "usage far from the end missed"
printf '{"message":{"id":"c","usage":{"input_tokens":5,"cache_creation_input_tokens":7,"cache_read_input_tokens":100,"output_tokens":1}}}\n' > "$LD/t6.jsonl"
[ "$(fin s6 "$LD/t6.jsonl")" = "112" ] && gok "tokens written to the cache count towards the context" || gbad "cache writes not counted"
{ urow a 150000; printf '{"message":{"id":"s","usage":{"input_tokens":"1","cache_creation_input_tokens":"2","cache_read_input_tokens":-5,"output_tokens":1}}}\n'; } > "$LD/t7.jsonl"
[ "$(fin s7 "$LD/t7.jsonl")" = "150005" ] && gok "counts that are text or negative are ignored" || gbad "odd counts used: $(fin s7 "$LD/t7.jsonl")"
mkdir -p "$LD/state/dispatch"; : > "$LD/state/dispatch/s8.lock"; printf '{"session_id":"s8","cwd":"/tmp"}' | COST_ROUTING_DATA="$LD" "$H/session-ledger.sh"
[ ! -e "$LD/state/dispatch/s8.lock" ] && gok "the session's lock file is removed at the end" || gbad "lock file left behind"
rm -rf "$LD"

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
SCD=$(mktemp -d)
newlog() { l=$(mktemp "$SCD/shapes.XXXXXX") ; : > "$l" ; echo "$l" ; }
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
if cut -f3 "$LV" | grep -qx 'curl' && cut -f3 "$LV" | grep -qx 'npm run'; then ok "the label names the command"
else bad "label lost the command: $(cut -f3 "$LV" | head -3 | tr '\n' '|')"; fi
# The log must be owner-only even when the hook is the one that creates it.
PD=$(mktemp -d); chmod 755 "$PD"
mkjson 'gradle build --console=plain --offline' | ( umask 022; COST_ROUTING_SHAPE_LOG="$PD/new/shapes.tsv" "$H/script-candidate.sh" >/dev/null )
perm=$(ls -l "$PD/new/shapes.tsv" 2>/dev/null | cut -c1-10)
[ "$perm" = "-rw-------" ] && ok "a newly created ledger is readable by its owner only" || bad "new ledger permissions are [$perm]"
rm -rf "$PD"

# Exact shapes: what is skipped as a unit, and where scanning stops.
shape() { mkjson "$1" | COST_ROUTING_SHAPE_PRINT=1 COST_ROUTING_SHAPE_LOG="$SCD/unused" "$H/script-candidate.sh"; }
label() { LX=$(newlog); mkjson "$1" | COST_ROUTING_SHAPE_LOG="$LX" "$H/script-candidate.sh" >/dev/null; cut -f3 "$LX"; }
eql() { got=$(label "$1"); [ "$got" = "$2" ] && ok "label: $3" || bad "label: $3: got [$got], want [$2]"; }
eql 'git commit -m "a b" --amend | tee out.log' 'git commit | tee' "listed command words and subcommands"
eql 'mytool --flag x && ./bin/other y; python3 -c "p"' '_ && _ ; python3' "any other command word is written as _"
eql 'git frobnicate --x; docker secretsub y' 'git ; docker' "an unlisted subcommand is not written"
LX=$(newlog); chmod 644 "$LX"; mkjson 'git status' | COST_ROUTING_SHAPE_LOG="$LX" "$H/script-candidate.sh" >/dev/null
[ "$(ls -l "$LX" | cut -c1-10)" = "-rw-------" ] && ok "a log that others could read is closed to them" || bad "log left readable: $(ls -l "$LX" | cut -c1-10)"
LX=$(newlog); e=$(mkjson 'git status' | COST_ROUTING_SHAPE_MAXLINES=08 COST_ROUTING_SHAPE_AT=03 COST_ROUTING_SHAPE_LOG="$LX" "$H/script-candidate.sh" 2>&1 >/dev/null)
[ -z "$e" ] && ok "limits written with a leading 0 are plain numbers" || bad "leading-0 limit: $e"
LX=$(newlog); : > "$LX.lock"; touch -t "$(date -v-5M +%Y%m%d%H%M 2>/dev/null || date -d '5 minutes ago' +%Y%m%d%H%M)" "$LX.lock"
mkjson 'git status' | COST_ROUTING_SHAPE_LOG="$LX" "$H/script-candidate.sh" >/dev/null
[ ! -e "$LX.lock" ] && ok "a stale log lock is cleared" || bad "stale log lock left in place"

eqs() { got=$(shape "$1"); [ "$got" = "$2" ] && ok "shape: $3" || bad "shape: $3: got [$got], want [$2]"; }
eqs "$(printf 'gradle build --offline\ngit status --short')" 'gradle build --offline' "only the first line is read"
eqs 'mytool --in x <<EOT --trailing' 'mytool --in A' "a here-document marker ends the scan"
eqs 'mytool --x $(git log --oneline) --y' 'mytool --x A --y' "a command substitution is one value"
eqs 'mytool --x `git log --oneline` --y' 'mytool --x A --y' "a backtick substitution is one value"
eqs 'mytool --aa > out.txt --bb 2>&1' 'mytool --aa --bb' "a redirection and its target are dropped"
eqs 'git commit -m "a b" --amend' 'git commit -m A --amend' "a listed subcommand is kept"
eqs 'git frobnicate-secret --amend' 'git A --amend' "an unlisted subcommand is not kept"
eqs 'A_B=1 ./bin/tool -v -xyz --name=val --flag' 'A_B=A tool -v -xA --name=A --flag' "names kept, values replaced"
[ ! -e "$SCD/unused" ] && ok "print mode stores nothing" || bad "print mode wrote a log"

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
logged=$(wc -l < "$LF" | tr -d ' ')
if [ "$logged" -lt $((cases * 6 / 10)) ]; then bad "generated attack: only $logged of $cases commands were logged, so it proves little"
elif grep -q 'Zq9' "$LF"; then bad "generated attack: a value reached the ledger in $(grep -c 'Zq9' "$LF") of $cases cases, first: $(grep 'Zq9' "$LF" | head -1 | cut -f3)"
else ok "generated attack: no value reaches the ledger ($cases commands, $logged logged)"; fi

# The note sent back to Claude is built from the label too.
LN=$(newlog); note=""
for k in 1 2 3; do note=$(mkjson "mytool --alpha --beta $S 'x; $S y'" | COST_ROUTING_SHAPE_LOG="$LN" "$H/script-candidate.sh"); done
echo "$note" | grep -q 'SCRIPT CANDIDATE' && ! echo "$note" | grep -q 'Zq9' && ! echo "$note" | grep -q -- '--alpha' && ok "the note carries the label and fingerprint only" || bad "note text: $note"

# Housekeeping of the ledger.
LT=$(newlog)
for k in $(seq 1 30); do mkjson "mytool --opt$k --alpha value" | COST_ROUTING_SHAPE_MAXLINES=20 COST_ROUTING_SHAPE_LOG="$LT" "$H/script-candidate.sh" >/dev/null; done
[ "$(wc -l < "$LT" | tr -d ' ')" -le 20 ] && ok "the ledger is trimmed at its line limit" || bad "ledger not trimmed: $(wc -l < "$LT") lines"
LC=$(newlog); long=$(awk 'BEGIN { for (i = 1; i <= 300; i++) printf "git status | "; printf "git status" }')
mkjson "$long" | COST_ROUTING_SHAPE_LOG="$LC" "$H/script-candidate.sh" >/dev/null
[ -s "$LC" ] && [ "$(cut -f3 "$LC" | wc -c | tr -d ' ')" -le 200 ] && ok "a very long label is capped" || bad "label length: $(cut -f3 "$LC" | wc -c)"
[ "$(COST_ROUTING_DATA="$SCD/dflt" COST_ROUTING_SHAPE_LOG= bash -c 'printf "%s" "$0" | "$1" >/dev/null; ls "$COST_ROUTING_DATA/telemetry"' "$(mkjson 'mytool --alpha --beta x')" "$H/script-candidate.sh" 2>&1)" = "shapes-v2.tsv" ] && ok "the default ledger file is shapes-v2.tsv" || bad "default ledger file name"

# Comment and blank lines before the command are not the command.
[ "$(label "$(printf '# find the failing tests\n\n  # second note\ngit status --short | sort')")" = "$(label 'git status --short | sort')" ] && [ -n "$(label 'git status --short | sort')" ] && ok "leading comment and blank lines are skipped" || bad "leading comment lines hide the command"
# Only the first 4000 bytes are read.
padc="mytool --alpha --beta $(awk 'BEGIN { for (i = 1; i <= 4100; i++) printf "x" }')"
[ "$(shape "$padc --zzlate")" = "$(shape "$padc")" ] && ok "text after the first 4000 bytes is not read" || bad "read past 4000 bytes"
for c in 'printf --alpha --beta x' 'wc --lines --bytes x' 'file --mime --brief x' 'date --utc --iso x' 'whoami --alpha --beta'; do
  [ -z "$(label "$c")" ] && ok "not logged: ${c%% *}" || bad "logged a navigation command: $c"
done
# Trimming keeps the newest lines.
LT2=$(newlog)
for k in $(seq 1 30); do mkjson "mytool --opt$k --alpha value" | COST_ROUTING_SHAPE_MAXLINES=20 COST_ROUTING_SHAPE_LOG="$LT2" "$H/script-candidate.sh" >/dev/null; done
lastfp=$(printf '%s' "$(shape "mytool --opt30 --alpha value")" | shasum -a 256 2>/dev/null | cut -c1-12)
firstfp=$(printf '%s' "$(shape "mytool --opt1 --alpha value")" | shasum -a 256 2>/dev/null | cut -c1-12)
if command -v shasum >/dev/null 2>&1; then
  cut -f2 "$LT2" | grep -q "$lastfp" && ! cut -f2 "$LT2" | grep -q "$firstfp" && ok "trimming keeps the newest lines" || bad "trimming kept the wrong end"
fi
LC2=$(newlog); semis=$(awk 'BEGIN { printf "git status"; for (i = 1; i <= 3900; i++) printf ";" }')
mkjson "$semis" | COST_ROUTING_SHAPE_LOG="$LC2" "$H/script-candidate.sh" >/dev/null
[ "$(cut -f3 "$LC2" | wc -c | tr -d ' ')" -le 170 ] && ok "a long run of separators is capped too" || bad "separator label length: $(cut -f3 "$LC2" | wc -c)"
# The same command run several times at once is still noted exactly once.
miss=0
for t in 1 2 3 4 5 6; do
  LP=$(newlog); mkjson 'mytool --alpha --beta x' | COST_ROUTING_SHAPE_LOG="$LP" "$H/script-candidate.sh" >/dev/null
  for k in 1 2 3; do ( mkjson 'mytool --alpha --beta x' | COST_ROUTING_SHAPE_LOG="$LP" "$H/script-candidate.sh" > "$LP.out$k" ) & done; wait
  [ "$(cat "$LP".out? | grep -c 'SCRIPT CANDIDATE')" = 1 ] || miss=$((miss+1))
  [ ! -e "$LP.lock" ] || miss=$((miss+1))
done
[ "$miss" = 0 ] && ok "three runs at once produce exactly one note, 6 of 6" || bad "parallel runs: wrong number of notes in $miss checks"
e=$(mkjson 'mytool --alpha --beta x' | COST_ROUTING_SHAPE_AT=abc COST_ROUTING_SHAPE_AGAIN=x COST_ROUTING_SHAPE_MAXLINES=y COST_ROUTING_SHAPE_LOG="$(newlog)" "$H/script-candidate.sh" 2>&1)
[ -z "$e" ] && ok "settings that are not numbers fall back to the defaults" || bad "bad settings: $e"

# Random input: bytes drawn from shell punctuation, letters and a marker, with no
# structure at all. Whatever the scanner makes of them, every word written must be in
# the word file.
LR=$(newlog)
awk 'BEGIN { srand(20261230); n = split("a b Zq9 git npm run \" \047 ` $ ( ) { } [ ] ; | & < > \\ = - -- # ! * ? ~ : , . / \t \n x1 KEY= $( ${ <<< << [[ (( case esac in", t, " ")
             t[++n] = " "; t[++n] = " "; t[++n] = " "
             for (c = 1; c <= 300; c++) { s = ""; k = 3 + int(rand() * 25)
               for (i = 1; i <= k; i++) s = s t[1 + int(rand() * n)]
               gsub(/\n/, "\\n", s); print s } }' > "$SCD/random.txt"
rcases=0
while IFS= read -r line; do
  rcases=$((rcases+1)); cmd="mytool --alpha --beta $(printf '%b' "$line")"   # the prefix keeps it from being skipped as too short
  jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}' | COST_ROUTING_SHAPE_LOG="$LR" "$H/script-candidate.sh" >/dev/null 2>"$SCD/random.err" || echo "exit" >> "$SCD/random.err"
  [ -s "$SCD/random.err" ] && { echo "       stderr or non-zero exit on: $line"; break; }
done < "$SCD/random.txt"
[ -s "$SCD/random.err" ] && bad "random input made the hook complain" || ok "random input: the hook stays silent and exits 0 ($rcases commands)"
awk '$1 == "p" || $1 == "s" { for (i = 2; i <= NF; i++) print $i }' "$ROOT/hooks/shape-words.txt" | sort -u > "$SCD/words.txt"
for f in "$LF" "$LR" "$LV"; do cut -f3 "$f"; done | tr ' ' '\n' | grep -v '^$' | sort -u > "$SCD/seen.txt"
extra=$(grep -vxF -f "$SCD/words.txt" "$SCD/seen.txt" | grep -vxE '_|[;|&]+' | head -5 | tr '\n' ' ')
[ -z "$extra" ] && [ "$(wc -l < "$LR" | tr -d ' ')" -ge 200 ] && ok "every word in the ledger is in the word file ($(wc -l < "$SCD/seen.txt" | tr -d ' ') distinct, $(wc -l < "$LR" | tr -d ' ') random commands logged)" || bad "the ledger holds a word that is not in the word file, or too few were logged ($(wc -l < "$LR" | tr -d " ") random): [$extra]"
badline=$(cat "$LF" "$LR" "$LV" | grep -vE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z	[0-9a-f]{12}	[A-Za-z0-9_ .+;|&-]+$' | head -1)
[ -z "$badline" ] && ok "every ledger line is time, fingerprint, label" || bad "malformed ledger line: $badline"
# The word file itself must hold only plain words.
grep -vE '^(#.*|[ps]( [a-z0-9][a-z0-9+.-]*)+)$' "$ROOT/hooks/shape-words.txt" | grep -q . && bad "shape-words.txt has a line that is not plain words" || ok "the word file holds only plain lower-case words"

rm -rf "$SCD"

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
i=1; while [ $i -le 20 ]; do row "d$i" 0 $((i*1000)) 0; i=$((i+1)); done > "$TD/twenty.jsonl"
out=$("$U" --file "$TD/twenty.jsonl" 2>&1)
echo "$out" | grep -qE '^avg ctx +: 10500 ' && ok "average context is the mean over responses" || bad "average: $(echo "$out" | grep 'avg ctx')"
echo "$out" | grep -qE '^ +10% +1500 ' && echo "$out" | grep -qE '^ +100% +19500 ' && ok "each decile shows its mean" || bad "deciles: $(echo "$out" | grep '%  ')"
{ printf '{"message":{"usage":{"input_tokens":7,"output_tokens":0}}}\n'; row row1 0 100 0; row r1 0 100 0; } > "$TD/noid.jsonl"
out=$("$U" --file "$TD/noid.jsonl" 2>&1)
echo "$out" | grep -qE '^requests +: 3$' && ok "a response with no id is not overwritten by one named like a row" || bad "id-less row lost: $(echo "$out" | grep requests)"
i=0; while [ $i -lt 3500 ]; do row "h$i" 0 900000000000000 0; i=$((i+1)); done > "$TD/huge.jsonl"
out=$("$U" --file "$TD/huge.jsonl" 2>&1)
echo "$out" | grep -q -- '-[0-9]' && bad "huge counts wrapped: $(echo "$out" | grep TOTAL)" || ok "absurd token counts cannot wrap the total"
row big 0 999600000 0 > "$TD/big.jsonl"
"$U" --file "$TD/big.jsonl" 2>&1 | grep -qE '^cache_read *: 1\.00B ' && ok "just under a billion is shown as 1.00B, not 1000M" || bad "999.6M shown wrong"
printf '2026-01-01T00:00:00Z\taaaaaaaaaaaa\tgit status\n%.0s' 1 2 3 > "$TD/shapes.tsv"; printf '2026-01-02T00:00:00Z\tbbbbbbbbbbbb\tgit log\n' >> "$TD/shapes.tsv"
out=$(COST_ROUTING_SHAPE_LOG="$TD/shapes.tsv" "$U" --shapes 2>&1)
echo "$out" | grep -qE '^ +3\* .*git status' && echo "$out" | grep -qE '^ +1  .*git log' && ok "only shapes past the threshold are starred" || bad "stars: $out"
mkdir -p "$TD/led/telemetry"
{ echo '{"ts":"2026-01-01T00:00:00Z","event":"session_end","final_context":1234,"transcript_bytes":4096,"cwd":"/w"}'
  echo '{"ts":"2026-01-02T00:00:00Z","event":"session_end","final_context":"x","transcript_bytes":"y","cwd":"/v"}'; } > "$TD/led/telemetry/budget.jsonl"
out=$(COST_ROUTING_DATA="$TD/led" PATH="$(dirname "$(command -v jq)"):/usr/bin:/bin" "$U" --ledger 2>&1)
echo "$out" | grep -qE '^2026-01-01T00:00:00Z +1234 +4K +/w$' && echo "$out" | grep -qE '^2026-01-02T00:00:00Z +0 +0K +/v$' && ! echo "$out" | grep -qi 'error\|not found' && ok "the ledger table prints, odd values as 0" || bad "ledger table: $out"
mkdir -p "$TD/cfg2/projects/-Users-bob-"; row e1 0 500 0 > "$TD/cfg2/projects/-Users-bob-/aaaa.jsonl"
out=$(CLAUDE_CONFIG_DIR="$TD/cfg2" "$U" 2>&1)
echo "$out" | grep -qE '^500 +-Users-bob- +1 ' && ! echo "$out" | grep -qi 'division' && ok "a project whose short name is empty keeps its full name" || bad "empty short name: $out"
# The listing: OUT% is the main session's output over the main session's tokens.
mkdir -p "$TD/cfg/projects/-Users-someone-proj/aaaa/subagents"
row p1 0 900 100 > "$TD/cfg/projects/-Users-someone-proj/aaaa.jsonl"
row p2 0 9000 0 > "$TD/cfg/projects/-Users-someone-proj/aaaa/subagents/agent-x.jsonl"
out=$(CLAUDE_CONFIG_DIR="$TD/cfg" COST_ROUTING_DATA="$TD/data" "$U" 2>&1)
echo "$out" | grep -E '^10K ' | grep -q ' 10\.00%' && ok "the listing totals workers and keeps OUT% to the main session" || bad "listing: $(echo "$out" | sed -n '3p')"
mkdir -p "$TD/cfg/projects/-Users-someone-other"; row o1 0 500 5 > "$TD/cfg/projects/-Users-someone-other/bbbb.jsonl"
out=$(CLAUDE_CONFIG_DIR="$TD/cfg" COST_ROUTING_DATA="$TD/data" "$U" other 2>&1)
echo "$out" | grep -q 'bbbb' && ! echo "$out" | grep -q 'aaaa' && ok "a project filter lists only matching projects" || bad "project filter: $out"
out=$(CLAUDE_CONFIG_DIR="$TD/none" COST_ROUTING_DATA="$TD/data" "$U" 2>&1)
echo "$out" | grep -qiE 'no such|division|unbound' && bad "no transcripts: $out" || ok "no transcripts at all prints no error"
{ row q1 0 150000 5; printf '{"message":{"id":"syn","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":0}}}\n'; } > "$TD/syn.jsonl"
out=$("$U" --file "$TD/syn.jsonl" 2>&1)
echo "$out" | grep -qE '^requests +: 1$' && ok "an entry with no tokens is not a request" || bad "zero-usage entry counted: $(echo "$out" | grep requests)"
mkdir -p "$TD/data/telemetry"
{ echo '{"ts":"2026-01-01T00:00:00Z","event":"session_end","final_context":111,"transcript_bytes":2048,"cwd":"/one"}'; echo '{"ts":"broken'; echo '{"ts":"2026-01-02T00:00:00Z","event":"session_end","final_context":222,"transcript_bytes":4096,"cwd":"/two"}'; } > "$TD/data/telemetry/budget.jsonl"
out=$(COST_ROUTING_DATA="$TD/data" "$U" --ledger 2>&1)
echo "$out" | grep -q '/one' && echo "$out" | grep -q '/two' && ! echo "$out" | grep -qi 'error' && ok "a broken ledger line does not hide the others" || bad "ledger listing: $out"
printf '2026-01-01T00:00:00Z\tabcdef012345\tgit commit\n2026-01-01T00:00:01Z\tabcdef012345\tgit commit\n2026-01-01T00:00:02Z\t0123456789ab\t_\n' > "$TD/data/telemetry/shapes-v2.tsv"
out=$(COST_ROUTING_DATA="$TD/data" "$U" --shapes 2>&1)
echo "$out" | grep -E '^ +2 ' | grep -q 'abcdef012345  git commit' && ok "the shapes listing groups by fingerprint" || bad "shapes listing: $out"
out=$(COST_ROUTING_DATA="$TD/data" "$U" --shapes 1 2>&1)
echo "$out" | grep -q 'abcdef012345' && ! echo "$out" | grep -q '0123456789ab' && ok "the shapes listing puts the most repeated first" || bad "shapes order: $out"
out=$(COST_ROUTING_SHAPE_AT=abc COST_ROUTING_DATA="$TD/data" "$U" --shapes 99999999999999999999999 2>&1)
echo "$out" | grep -qi 'illegal\|invalid\|expected' && bad "--shapes with odd settings: $out" || ok "--shapes with an absurd count or threshold prints no error"
# Accounting details.
printf '{"message":{"id":"k1","usage":{"input_tokens":10,"cache_creation_input_tokens":50,"cache_read_input_tokens":100,"output_tokens":1}}}\n' > "$TD/acc.jsonl"
{ row k2 10 300 1; row k3 10 200 1; row k3 10 200 9; } >> "$TD/acc.jsonl"
out=$("$U" --file "$TD/acc.jsonl" 2>&1)
echo "$out" | grep -qE '^cache_write: 50$' && ok "tokens written to the cache are counted" || bad "cache writes: $out"
echo "$out" | grep -qE '^peak ctx +: 310$' && ok "the peak is the largest context, not the last" || bad "peak: $out"
echo "$out" | grep -qE '^output +: 11 ' && ok "the last line for a response is the one counted" || bad "last line wins: $out"
{ printf '{"message":{"id":"h1","usage":{"input_tokens":1e300,"cache_creation_input_tokens":"7","cache_read_input_tokens":-900000,"output_tokens":5}}}\n'; row h2 0 999999 0; } > "$TD/odd.jsonl"
out=$("$U" --file "$TD/odd.jsonl" 2>&1)
echo "$out" | grep -q -- '-[0-9]' && bad "odd counts printed a negative number: $out" || ok "absurd, text and negative counts print no negative number"
echo "$out" | grep -qE '^cache_read : 1M' && ok "999,999 is shown as 1M, not 1000K" || bad "rounding: $out"
mkdir -p "$TD/many/projects/-Users-someone-manyproj"
for k in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17; do row "q$k" 0 "${k}000" 0 > "$TD/many/projects/-Users-someone-manyproj/s$k.jsonl"; done
out=$(CLAUDE_CONFIG_DIR="$TD/many" COST_ROUTING_DATA="$TD/data" "$U" manyproj 2>&1)
[ "$(echo "$out" | grep -c 'manyproj')" = 15 ] && ok "the listing shows the top 15" || bad "listing length: $(echo "$out" | grep -c 'manyproj')"
echo "$out" | grep 'manyproj' | head -1 | grep -q '^17K' && ok "largest first" || bad "listing order: $(echo "$out" | grep manyproj | head -2)"
out=$(COST_ROUTING_DATA="$TD/data" "$U" --shapes 0 2>&1)
echo "$out" | grep -qi 'illegal\|invalid\|error' && bad "--shapes 0: $out" || ok "--shapes with a bad count prints no error"
rm -rf "$TD"

echo "================================"
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
