# claude-code-cost-routing

A Claude Code plugin that cuts token spend. It routes each task to the cheapest model
that can do it and keeps the main session's context small.

## The idea

A session's bill is `requests × context carried`. Every tool call re-sends the whole
conversation, so most of the spend is re-reading what is already there. The plugin acts
on that in two ways:

- **Route work down.** The main session keeps the judgment and hands executable work to
  a pinned worker on a cheaper model.
- **Keep context flat.** Wide reading goes to a worker, bulk data goes to a file, and
  repeated commands become scripts.

[docs/setup-decision-tree.html](docs/setup-decision-tree.html) walks through the routing
decision as a tree, in plain language. Open it in a browser.

## What you get

| Piece | What it does |
|---|---|
| `scout` (Haiku) | Finds things: paths, symbols, line ranges. Read-only. |
| `digest` (Haiku) | Compresses a large file on disk into a short digest file. |
| `grunt` (Sonnet) | Mechanical edits with a command that proves them. |
| `builder` (Sonnet) | One bounded, specified piece, with tests as the judge. |
| `architect` (Opus) | One hard judgment call. Read-only. |
| `oracle` (Fable) | One question that Opus failed on, is expensive to undo, or must be held in mind all at once. Read-only. |
| `orchestrate` skill | Turns a spec or backlog into a task table with file ownership, then dispatches. |
| `dispatch-guard` hook | Blocks a second concurrent worker that can edit, until file ownership is recorded. |
| `script-candidate` hook | Points out a command shape once it has repeated three times. Advice only. |
| `session-ledger` hook | Appends one line per session: final context size and transcript size. |
| `ctx-usage` | Shows where sessions' tokens went, from local transcripts. |

## Install

```bash
claude plugin marketplace add atabouraya/claude-code-cost-routing
```

```bash
claude plugin install cost-routing@claude-code-cost-routing
```

The hooks and `ctx-usage` need `bash` and `jq`.

## Two things a plugin cannot install

Do these once by hand.

**1. The rules.** A plugin's instruction file is not loaded automatically. Copy
[rules/cost-routing.md](rules/cost-routing.md) somewhere stable and import it from your
own `~/.claude/CLAUDE.md` (all projects) or a project's `CLAUDE.md` (that project only):

```
@~/.claude/rules/cost-routing.md
```

**2. Model defaults.** The routing assumes an Opus main session and Sonnet as the default
for unpinned subagents. In `settings.json`:

```json
{ "model": "opus", "env": { "CLAUDE_CODE_SUBAGENT_MODEL": "sonnet" } }
```

## Measuring

`ctx-usage` reads the transcripts Claude Code keeps on disk. It reports tokens, not money.

```bash
ctx-usage
```

```bash
ctx-usage --file <transcript.jsonl>
```

```bash
ctx-usage --shapes
```

The first ranks sessions by total tokens, the second shows how one session's context
grew, and the third lists the command shapes that repeat most.

## Where data goes

Everything the plugin writes lives under one directory:
`$CLAUDE_CONFIG_DIR/cost-routing` (by default `~/.claude/cost-routing`). Set
`COST_ROUTING_DATA` to move it.

| Path | Contents |
|---|---|
| `telemetry/shapes.tsv` | Command shapes, with values and paths stripped |
| `telemetry/budget.jsonl` | One line per finished session |
| `state/dispatch/` | In-flight worker markers and ownership manifests |

## Settings

| Variable | Effect |
|---|---|
| `COST_ROUTING_DATA` | Data directory |
| `COST_ROUTING_DISPATCH_OFF` | Set to turn the one-writer guard off |
| `COST_ROUTING_DISPATCH_TTL` | Seconds before a stale worker marker is dropped (default 1800) |
| `COST_ROUTING_SHAPE_OFF` | Set to turn the script-it nudge off |
| `COST_ROUTING_SHAPE_AT` | Repeats before the nudge (default 3) |
| `COST_ROUTING_LEDGER_OFF` | Set to turn the session ledger off |

## Limits

- `oracle` is pinned to Fable. If your plan has no Fable access, change `model:` in
  [agents/oracle.md](agents/oracle.md) or leave the worker unused.
- The one-writer guard knows this plugin's workers and your project and personal agents.
  It cannot see another plugin's agents, so it lets those through.
- The hooks are written for macOS and Linux shells.
- The plugin ships no safety hooks. Guarding secrets and pushes is left to your own
  settings.

## Development

```bash
bash tests/hook-tests.sh
```

```bash
claude plugin validate .
```

```bash
claude --plugin-dir .
```

[scripts/claude-preset](scripts/claude-preset) is an optional terminal launcher that
starts a session at a model and effort preset (`find`, `mech`, `build`, `think`, `gate`).

## License

MIT
