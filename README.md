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


## The decision tree

```mermaid
flowchart TD
    A["You send a message"] --> B{"A repeated, mechanical job<br/>a script could do?"}
    B -- Yes --> B1["Script it<br/>no model needed"]
    B -- No --> C{"Can a developer tool<br/>answer it exactly?"}
    C -- Yes --> C1["Run the tool<br/>no model needed"]
    C -- No --> D{"Only waiting on<br/>a build or deploy?"}
    D -- Yes --> D1["Run it in the background"]
    D -- No --> E{"A spec or backlog of<br/>several separate jobs?"}
    E -- Yes --> E1["orchestrate skill:<br/>task table, then workers"]
    E -- No --> F{"Can a command prove<br/>the job is done?"}
    F -- No --> O
    F -- Yes --> G{"One obvious way,<br/>no design choice?"}
    G -- No --> O
    G -- Yes --> H{"Local and easy to undo?"}
    H -- No --> O
    H -- Yes --> I{"Only finding or<br/>compressing?"}
    I -- Yes --> I1["Haiku: scout or digest"]
    I -- No --> I2["Sonnet: grunt or builder"]
    O["Opus: the main session,<br/>or architect"] --> P{"Opus already failed, expensive to undo,<br/>or must be held in mind all at once?"}
    P -- Yes --> P1["Fable: oracle, one question"]
    P -- No --> P2["Stay on Opus"]
```

The [full interactive version](https://atabouraya.github.io/claude-code-cost-routing/setup-decision-tree.html)
adds the meaning of each question, examples and the exact rule behind it. Its source is
[docs/setup-decision-tree.html](docs/setup-decision-tree.html).

## Without this plugin: what Claude Code does by default

| | Claude Code by default | With this plugin |
|---|---|---|
| **Main model** | Set by your plan or your own choice, Opus on most plans. It stays on that model for the whole session. | The same. The rules assume an Opus main session. |
| **Helpers' model** | A subagent with no model of its own inherits the main session's model, so delegated work runs at the main model's price. | Each worker is pinned: Haiku for finding and compressing, Sonnet for specified edits, Opus or Fable only for judgment. |
| **When to delegate** | Left to Claude's judgment, from the task and each agent's description. There is no cost rule. | First "is a model needed at all?", then three questions that pick the cheapest model that can do the job. |
| **Built-in helpers** | `Explore` and `Plan` (cannot edit) and `general-purpose` (can edit). | Adds six narrower workers, each with one job and a fixed model and effort. |
| **Two helpers editing the same file** | Nothing prevents it. Running a helper in its own git worktree is available, but you have to ask for it. | A second concurrent worker that can edit is blocked until file ownership is written down. |
| **Effort** | Medium by default on current models, the same for every task. | Each worker has its own effort level, and the rules tie effort to how ambiguous the task is. |
| **Context growth** | Everything the main session reads stays in the conversation and is re-sent on every step, until auto-compaction summarises it. A helper returns only its final report. | The same mechanics. The rules push wide reading to workers and bulk data to files, so the main conversation grows more slowly. |
| **Caching** | Automatic. Re-sent context is billed at a small fraction of the input price. | Unchanged. The plugin reduces how much is carried, not the price of carrying it. |
| **Repeated commands** | No notice. | A note once the same command shape has run three times. |
| **Measuring** | `/usage` and `/context` for the current session. | `ctx-usage` ranks sessions across projects and shows how one session's context grew. |

List prices per million tokens when this was written (30 December 2026). Check the
[pricing page](https://platform.claude.com/docs/en/about-claude/pricing) for current ones.

| Model | Input | Output | Cache read |
|---|---|---|---|
| Haiku 5.5 (prompts up to 100K) | $0.10 | $0.50 | $0.01 |
| Sonnet 5.6 | $2 | $10 | $0.10 |
| Opus 5.6 | $4 | $20 | $0.20 |
| Fable 5.2 | $8 | $40 | $0.20 |

So a job handed to a Sonnet worker costs half of what the same tokens cost on Opus, and
far less on Haiku. Handing it to an unpinned helper saves nothing on price, because that
helper runs on Opus too.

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
| `dispatch-guard` hook | Blocks a second concurrent worker that can edit, until file ownership is recorded. Covers this plugin's workers, your own agents and the built-in general-purpose agent. |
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

**1. The rules.** A plugin's instruction file is not loaded automatically. Download
[rules/cost-routing.md](rules/cost-routing.md) to a stable place:

```bash
curl -fsSL https://raw.githubusercontent.com/atabouraya/claude-code-cost-routing/main/rules/cost-routing.md -o ~/.claude/cost-routing-rules.md
```

Then add this line to your own `~/.claude/CLAUDE.md` (all projects) or to a project's
`CLAUDE.md` (that project only):

```
@~/.claude/cost-routing-rules.md
```

Keep the file out of `~/.claude/rules/`: files there are loaded for every project
without an import, so the rules would load twice.

**2. Model defaults.** The routing assumes an Opus main session and Sonnet as the default
for unpinned subagents. In `settings.json`:

```json
{ "model": "opus", "env": { "CLAUDE_CODE_SUBAGENT_MODEL": "sonnet" } }
```

## Changing or overriding the rules

The rules are plain text that Claude is asked to follow. Nothing enforces them, so you
change behaviour by changing the text.

- **Edit your copy.** The file you copied is yours. Delete a section, change the three
  routing questions, or reword anything. Plugin updates never touch your copy, so compare
  it with [rules/cost-routing.md](rules/cost-routing.md) after an update if you want the
  new wording.
- **Override for one project.** Write the different rule in that project's `CLAUDE.md`.
  The rules file tells Claude that a project's own instructions win. For example:

  ```
  In this repo, use builder for all edits, including mechanical ones.
  ```

- **Override for one request.** Say it in your message ("use Opus for this", "do this
  yourself, no workers"). Your message outranks the rules file.
- **Change a worker.** Workers are dispatched as `cost-routing:<name>`. To change one's
  model or tools, copy its file from [agents/](agents/) into your project's
  `.claude/agents/` or your own `~/.claude/agents/`, edit it, and name that worker in
  your rules. Editing the installed plugin's copy works until the next update replaces it.
- **Turn a hook off.** Use the variables under [Settings](#settings).

## Measuring

`ctx-usage` reads the transcripts Claude Code keeps on disk. It counts each response
once, includes the tokens spent by a session's workers, and reports tokens, not money.

It is on the path inside Claude's own shell, not in your terminal. Ask Claude to run it
("run ctx-usage"), or call it by its full path:

```bash
~/.claude/plugins/cache/claude-code-cost-routing/cost-routing/*/bin/ctx-usage
```

| Command | Shows |
|---|---|
| `ctx-usage` | The 15 sessions with the most tokens, across all projects |
| `ctx-usage <part of a project name>` | The top 15 sessions of matching projects |
| `ctx-usage --file <transcript.jsonl>` | One session, its workers, and how its context grew |
| `ctx-usage --ledger` | Recent lines of the session ledger |
| `ctx-usage --shapes` | The command shapes that repeat most |

## Where data goes

Everything the plugin writes lives under one directory:
`$CLAUDE_CONFIG_DIR/cost-routing` (by default `~/.claude/cost-routing`). Set
`COST_ROUTING_DATA` to move it.

| Path | Contents |
|---|---|
| `telemetry/shapes-v2.tsv` | One line per shell command Claude runs, except navigation, very short ones, and ones that mention `.claude/scripts/` or `ctx-usage`: the time, a 12-digit fingerprint of the simplified command, and a label. The label can only contain command names and subcommands listed in `hooks/shape-words.txt`, the separators `;` `\|` `&`, and `_` for any other command. The command text, its arguments and its flags are not stored. Trimmed at 20,000 lines |
| `telemetry/budget.jsonl` | One line per finished session: time, session id, the folder it ran in, final context size and transcript size. Never trimmed |
| `state/dispatch/` | In-flight worker markers and ownership manifests |

## Settings

| Variable | Effect |
|---|---|
| `COST_ROUTING_DATA` | Data directory |
| `COST_ROUTING_DISPATCH_OFF` | Set to turn the one-writer guard off |
| `COST_ROUTING_DISPATCH_TTL` | Seconds, rounded up to whole minutes, before the slot of a dispatch that never reported back is freed (default 1800) |
| `COST_ROUTING_WORKER_TTL` | Seconds, rounded up to whole minutes, before the slot of a started worker that never reported stopping is freed (default 14400) |
| `COST_ROUTING_SHAPE_OFF` | Set to turn the script-it nudge off |
| `COST_ROUTING_SHAPE_PRINT` | Set to make the hook print how it simplifies a command and store nothing (for debugging) |
| `COST_ROUTING_SHAPE_AT` | Repeats before the nudge (default 3) |
| `COST_ROUTING_LEDGER_OFF` | Set to stop writing the session ledger |

## Limits

- `oracle` is pinned to Fable. If your plan has no Fable access, change `model:` in
  [agents/oracle.md](agents/oracle.md) or leave the worker unused.
- The one-writer guard looks for an agent's definition in your project's
  `.claude/agents`, your personal agents folder and this plugin, in any subfolder,
  following links. A file counts as a definition of the agent if its file name or a
  `name:` line in it matches, without regard to case, spaces, `-` and `_`. If several
  match, the agent is an editor when any of them is. A definition whose own name the
  guard cannot read for certain counts for every agent, and so does a folder it cannot
  list in full or that holds more than 500 definitions. The built-in general-purpose
  agent is an editor. The guard cannot see another plugin's agents, so it lets those
  through, along with any agent it finds no definition for.
- The guard accepts only one exact form as proof that an agent cannot edit. Every line
  of the definition's header must be `key: value` on one line, with a plain value or
  one in a single pair of quotes: no comments, no values that run over several lines.
  `tools` must be written on one line, in brackets on one line, or as a list, and every
  tool must be one the guard knows not to edit files, or an MCP tool. Or there is no
  `tools`, and `disallowedTools` names `Edit`, `Write` and `NotebookEdit` with no
  pattern. The keys must be spelled exactly so. Anything else, including a tool the
  guard does not know, makes the agent an editor. Many hand-written agents will not be
  in this form; the cost is a block that a manifest lifts. `concurrency: parallel` in a
  definition of that form lets an agent through whatever its tools.
- A worker dispatched with its own worktree is not blocked and does not block others.
- The manifest is accepted only in an exact form: one line per task, starting with the
  worker's name and a colon, then the files or folders it owns as paths relative to
  the project, separated by spaces, for example `builder: src/api lib/util.ts`. Paths
  may use letters, digits and `. _ / @ + -` only. Any other line, an absolute path, a
  path with `..`, a pattern, a quoted path, or more than 500 paths makes the guard
  refuse the manifest. It is also refused when one path is given to two lines, or a
  folder to one line and a file inside it to another; paths are compared without
  regard to case. A refused manifest does not unlock the guard. Files whose names need
  other characters cannot be listed; list their folder.
- The guard checks the ownership you declare, not what workers do. It cannot see which
  files a worker goes on to edit, and it does not check that the worker being dispatched
  is one the manifest names. Once a valid manifest exists, the guard stays open for the
  rest of that session.
- The guard forgets a worker when it stops. A worker you later continue with a follow-up
  message is not counted again. A dispatch whose permission prompt you decline keeps its
  slot for up to 30 minutes (`COST_ROUTING_DISPATCH_TTL`). A background worker that is
  killed without reporting that it stopped keeps its slot for up to 4 hours
  (`COST_ROUTING_WORKER_TTL`), as does one whose launch report the guard does not
  recognise, and a worker that really runs longer than that stops
  being counted. To clear a slot by hand, delete the session's folder under
  `state/dispatch`.
- A block from the one-writer guard is displayed by Claude Code as a "hook error". That
  is the block working, not a crash; the message after it says what to do.
- The script note groups commands coarsely: by command names and flag names, not by
  argument values or how many there are. It reads a command up to its first
  line break outside quotes, after any leading comment lines, ignores very short commands such as `jq -c '.' file`, and can group two
  unusual commands together or apart when their shell syntax is beyond its scanner.
- The command log stores a fingerprint, which is twelve hex digits of a hash of the
  simplified command. It cannot be read back, but someone who can read the log and can
  guess a whole command could check the guess against it.
- Versions before 0.1.2 wrote more of each command to `telemetry/shapes.tsv`. This
  version does not read or change that file. Delete it after updating.
- The hooks are written for macOS and Linux shells.
- The size of the saving has not been measured. The table above says what changes, not
  how much you will save. Use `ctx-usage` before and after to see for yourself.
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
