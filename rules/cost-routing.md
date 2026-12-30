# Cost-routing rules

Operating rules for Claude Code sessions that use the `cost-routing` plugin.
A project's own `CLAUDE.md` overrides this file: if a repo contradicts something here,
the repo wins.

---

## 1. Context budget — the dominant cost

A session's bill is `requests × context carried`, not bytes fetched. Every tool call
re-sends the whole conversation. In the sessions this setup was measured on, 97% of all
tokens were cache re-reads and output was 0.14% of the total.

Two consequences, and they govern everything below:

- **Reading one big file once is cheap. Carrying it for 500 more calls is not.**
- **Fewer, fatter tool calls beat many small ones**, even when the small ones each look cheap.

### Rules

- Prefer one batched call over N probing calls. One `grep -rn` beats find→ls→grep→cat.
- Never `cat` a file to "check" it. Read the part you need (`sed -n '40,80p'`), or grep it.
- Never read a generated artifact (dump, build output, JSON blob) into context to inspect
  it. Query it in the shell and read the answer.
- **Subagents are context firewalls.** A subagent's tool output never enters the parent
  context. Dispatch wide reading and searching to one and consume only its summary.
  Four reading calls in a row in the main session is the shape that should have been a
  dispatch.
- When a task needs many files, write findings to disk as you go and work from the file.
  Do not accumulate them in the conversation.
- **Stay in the current session.** Do not hand work off to a new session, and do not offer
  or start one, unless the user asks for it.

A 1M-token context window is **opt-in per session**, never a default. Use it only when a
task genuinely cannot be split, and expect several times the cost of the same work at 200K.

---

## 2. Script-first

**If you have done it twice, script it.** Scripts run in the shell at zero context cost.

The contract, which matters more than the rule:

> **Scripts write files. Agents read digests.**

A script whose output you then read into context has saved nothing — it has raised your
context floor for the rest of the session. A script must write to a path and print a
summary or a path, never a body.

Script it when the work is deterministic, repeated, and the agent is only plumbing
(fetch → transform → filter → render). Do **not** script a one-off judgment call, and do
not write a script the agent must then debug and repair — that costs more than doing it
inline once.

Put reusable scripts in the project's `.claude/scripts/`, not in a scratch dir. The
plugin's `script-candidate` hook points out a command shape once it has repeated;
`ctx-usage --shapes` lists them.

---

## 3. Bulk data — dump first

Tickets, design files, pull requests, logs and other large remote data are **written to a
file first**, never pulled straight into the conversation in bulk.

- Fetch in the shell (a script, a CLI) and write to a path. Print the path and a one-line
  summary, never the body.
- Read a distilled version, or grep and query the file, instead of loading the raw result.
- A direct tool call is fine for a small targeted lookup: one ticket's status, one
  screenshot.
- When only a tool call can fetch it, have a worker make the call so the raw result stays
  out of the main session.
- Never re-fetch what a dump already holds.

---

## 4. Code navigation

- **Language server** (`goToDefinition`, `findReferences`, `workspaceSymbol`,
  `incomingCalls`) where one is available: use it instead of grep→read→grep chains. It
  returns a location and a signature instead of pulling whole files into context, which
  is what actually compounds. Never let a cold index be the blocking path; if it stalls,
  fall back to grep and move on.
- **One grep over an index** for work across many repositories at pinned commits. Build
  the index once, right after checkout, and query it from the shell.

---

## 5. Reporting

Report what happened, not what was supposed to happen. If tests fail, say so with the
output. If a step was skipped or unverified, say which and why. No hedging on work that
is done and checked.

---

## 6. Model and effort routing

**The first question is not which model — it is whether a model is needed.** Section 2
governs: deterministic and repeated → script it; a deterministic tool answers it (a
language server, `grep`/`jq`) → use that; waiting on a build or deploy →
background it and watch, rather than paying a request per poll. A subagent does **not**
belong on that list: it burns its own tokens and only keeps the parent's context flat.
Route to a model once judgment is genuinely required.

**A session cannot change its own model mid-turn.** So the main session is the *router*:
it keeps the judgment and hands executable work down. Routing happens at dispatch.

The workers named below come from the plugin. Each is dispatched as
`cost-routing:<name>`.

Three questions, answered in a second, not deliberated:

1. Is the acceptance criterion machine-checkable — test, compiler, linter, grep count?
2. Is there one obvious way to do it, with no design choice?
3. Is the blast radius local and reversible?

All three yes → **Sonnet**. All three yes and it is pure retrieval → **Haiku**. Any no →
**Opus**.

**Fable is for a subagent only, and only when it deserves it.** Dispatch
`oracle` for one question when at least one of these is true — decide it yourself, the
user does not have to name Fable:

1. **Opus already failed.** It went in circles, or its fix did not hold.
2. **The decision is expensive to undo.** A mistake costs days, not minutes.
3. **The problem has to be held in mind all at once.** Many interacting parts, where
   missing one makes the whole answer wrong.

Otherwise never Fable: not for a clear task however large, not when a test or the compiler
would catch the mistake, not for reading, searching or coordination. One question per
consult, then carry on with the model you were on. Say in one line which test applied when
you dispatch it.

Dispatch to the pinned worker instead of doing it inline. Installed from the plugin, each
is dispatched as `cost-routing:<name>`:

| Worker | Model | Use it for |
|---|---|---|
| `scout` | Haiku | locate and extract |
| `digest` | Haiku | compress an artifact already on disk |
| `grunt` | Sonnet | a decided mechanical edit plus the command that proves it |
| `builder` | Sonnet | a bounded, specified piece with tests as the judge |
| `architect` | Opus | one hard judgment call, escalated *upward* from a cheaper session |
| `oracle` | Fable | one question that passes one of the three tests above |

Review what a worker hands back; never relay it unchecked.

**Multi-task work gets a table before it gets a dispatch.** For a spec or a backlog, the
`orchestrate` skill prints task / files owned / depends on / model / effort / acceptance
criterion and stops for approval; parallel dispatch only where the file sets are disjoint.
**One writer per file, always** — the plugin's `dispatch-guard` hook denies a second
concurrent writer dispatch until file ownership has been recorded.

**Effort tracks ambiguity, not importance.** The bill is `requests × context`, and
thinking is output, a tiny share of spend. What effort really changes is the number of
requests: a bad plan on an ambiguous task buys ten more tool calls, each re-sending the
whole conversation. So low effort on hard work *costs* money. Low for mechanical, medium
for spec'd, high for debugging, design and review. The highest effort levels only when the
user asks for them, never on your own judgment.
