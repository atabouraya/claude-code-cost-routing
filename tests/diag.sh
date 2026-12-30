#!/bin/bash
# temporary CI diagnostic for the simultaneous-dispatch race
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; D=$(mktemp -d); export COST_ROUTING_DATA="$D" COST_ROUTING_AGENT_DIR="$ROOT/agents"
bash --version | head -1; shown=0
for i in $(seq 1 60); do
  for t in r1 r2; do
    ( printf '{"hook_event_name":"PreToolUse","session_id":"s%s","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"builder"}}' "$i" "$t" \
      | PS4='+ $EPOCHREALTIME ' bash -x "$ROOT/hooks/dispatch-guard.sh" > "$D/$t.$i.out" 2> "$D/$t.$i.err" ) &
  done; wait
  n=$(cat "$D/r1.$i.out" "$D/r2.$i.out" | grep -c deny)
  if [ "$n" -ne 1 ] && [ "$shown" -lt 2 ]; then shown=$((shown+1)); for t in r1 r2; do echo "--- run $i $t"; grep -E 'mkdir|sleep|GOT=|INFLIGHT=|rmdir|wc -l|: *$|finish|exit' "$D/$t.$i.err" | cut -c1-160; done; fi
done; echo "diag done, shown=$shown"
