---
name: orchestrate
description: Plan and run multi-task work across subagents. Use when the request is a SPEC or a BACKLOG rather than a single change — "implement this spec", "here is the PRD", "work through this backlog", "build these five endpoints", "migrate all of X" — i.e. work that breaks into several independently executable tasks. It produces a task table (owner files, dependencies, model, effort, acceptance criterion), stops for approval, then dispatches. Do NOT use for a single edit, one bug, one file, or a question.
---

# Orchestrate

A session cannot change its own model mid-turn, so the main session is the **router**:
it keeps the judgment and pushes executable work down. This skill is that routing done
deliberately, for work that is too big to be one dispatch.

Three things make it pay, and they are not the same thing:

1. **A worker is a context firewall.** Its tool output never enters this context, and
   this context is re-sent on every later request. Absolute tokens may go *up*; the
   parent's curve stays flat. Keep those two effects separate when judging a dispatch.
2. **Tier matches the task, not its importance.** Re-read context is by far the largest share of tokens, and
   on that axis Opus : Sonnet : Haiku is **1 : 0.5 : 0.05**. Opus→Sonnet halves a task;
   Opus→Haiku is 20×. There is little point agonising over Opus vs Sonnet and a great
   deal of point in noticing that a task is pure retrieval.
3. **Parallelism is bounded by file ownership, not by how many tasks there are.**

## Flow

### 1. Read the spec
Read it once, in full, here. Do not dispatch a worker to read it — the plan is the one
thing that has to live in this session. If it is a large artifact on disk, dispatch
`digest` for the parts you do not need verbatim.

### 2. Break it into tasks
Each task is **independently executable**: a worker that has only the brief, the named
files and the acceptance criterion can finish it. If a task needs to know what another
task decided, it is not a task — it is a dependency, and you own the ordering.

Keep tasks small. A task whose brief would mostly retell what you already know is one
you should do here.

### 3. Print ONE table and STOP

| task | files it owns | depends on | model | effort | why that model | acceptance criterion |
|---|---|---|---|---|---|---|

Then stop and ask for approval. Do not dispatch anything first — not even the "obvious"
first task. The table is the thing being approved, and the point of printing it is that
the file-ownership column and the model column are both visible before anything runs.

**Model tiers.** Three questions, answered in a second: is the acceptance criterion
machine-checkable (test, compiler, linter, grep count)? Is there one obvious way to do
it? Is the blast radius local and reversible?

| tier | for | worker |
|---|---|---|
| **haiku** | retrieval, location, mechanical single-pattern work, compressing an artifact | `scout`, `digest` |
| **sonnet** | implementation to a written spec, refactors, tests, bounded debugging | `grunt` (decided + a check command), `builder` (spec'd, tests as oracle) |
| **opus** | architecture, cross-cutting change, system-wide impact, anything ambiguous | `architect`, or keep it here |

**There is no Haiku writer, on purpose.** A worker's model only affects the worker's own
short-lived context; a worker's *mistake* affects this one, which is re-sent on every
later request. If a task is genuinely trivial AND its check command is conclusive, pass
`model: "haiku"` on the Agent call to `grunt` rather than reaching for a cheaper agent —
the call's `model` beats the agent's frontmatter.

**Fable only through `oracle`, and only when a task passes one of the three tests** in
the routing rules: Opus already failed on it, the decision is expensive to undo, or the problem
has to be held in mind all at once. Put `fable` in the model column for that row and name
the test in the acceptance column, so it is visible before approval. Never for a task a
check command can prove. It is 2× Opus on input and output and level on cache reads — an
escalation tier, never a step down, and metered under its own weekly cap.

**Effort tracks ambiguity, not importance.** low for mechanical, medium for spec'd,
high for debugging and design. `xhigh`/`max` by explicit request only. Low effort on an
ambiguous task costs *more*: a bad plan buys ten more tool calls, each re-sending the
whole context, and thinking is a tiny share of the tokens.

### 4. Assign file ownership
**No two tasks that may run in parallel touch the same file.** Not "should not" —
cannot. Two workers editing one file is a lost edit, silently, with no error anywhere.

If two tasks genuinely need the same file, you have three options and the first is
usually right: merge them into one task; sequence them; or split the file first, as its
own task, and make both depend on it.

Write the ownership down before dispatching:

```bash
D="${COST_ROUTING_DATA:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cost-routing}/state/dispatch"
mkdir -p "$D"
cat > "$D/${CLAUDE_SESSION_ID}.manifest" <<'EOF'
builder:  src/api/orders.ts src/api/orders.test.ts
grunt:    src/db/schema.sql
EOF
```

If the guard still denies the dispatch, its message gives the exact manifest path for this
session: write the same lines there.

Write it exactly this way, because the guard refuses a manifest in any other form: one
line per task, starting with the worker's name and a colon, then the files or folders it owns,
separated by spaces, as paths relative to the project. Paths use letters, digits and
`. _ / @ + -` only: no absolute paths, no `..`, no patterns such as `src/*.ts`, no
quotes, no line ranges. A folder owns everything inside it. Lines starting with `#`
are comments.

The plugin's `dispatch-guard` hook denies a second concurrent **writer** dispatch when that file
is absent or refused, or when it gives the same file or folder to two workers — the guard's whole purpose is to catch a fan-out that never thought about
ownership. Recording the manifest is the declaration that you have. Read-only workers
are never blocked, so fan `scout` and `digest` out as widely as you like.

### 5. Dispatch on approval
**Parallel only where the file sets are disjoint and nothing links them.** Send those
in one message, several tool calls. Everything else is sequential, in dependency order.

Each brief carries: the goal, the files the task owns, what is already ruled out, the
acceptance criterion, and the command that proves it. Never the whole spec — the brief
is the worker's only context, and padding it buys nothing and costs the cliff below.

A `haiku` worker that lets its own prompt cross **100K tokens** loses 80% of the reason
it was dispatched: every Haiku rate multiplies by 5 above that line, and the 20×
step-down collapses to 4×. Keep Haiku briefs and Haiku reading narrow.

### 6. Keep these here, always
Coordination, integration, review of what came back, and final verification stay in the
orchestrating session. A worker's report is a claim, not a result: check the diff or run
the criterion yourself before calling a task done. Relaying an unchecked worker report
is how a cheap wrong edit becomes an expensive one.

### 7. Escalate on ambiguity or a failed attempt
If a task turns out to be ambiguous, or a worker comes back having failed, **do not
re-dispatch the same brief to the same tier.** That buys another failure at the same
price. Dispatch `architect` (opus, read-only) with the constraints and one question, or
pull the task back here. The second attempt at the same work on the same tier is the
single clearest signal that the task was mis-tiered.

## When NOT to use this
A single edit, one bug, one file, a question, or anything a handful of tool calls
settles. The table itself costs a turn; it has to be paying for more than one dispatch.
If the spec breaks into one task, that is the answer — do it here.
