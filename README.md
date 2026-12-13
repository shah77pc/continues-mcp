# Continues MCP

[![Dart CI](https://github.com/shah77pc/continues-mcp/actions/workflows/dart-ci.yml/badge.svg?branch=main)](https://github.com/shah77pc/continues-mcp/actions/workflows/dart-ci.yml)

Continues provides three Dart MCP entry points for working in a shared UIDE workspace: `continues` for background edits, `parallel` for concurrent file writers, and `super` for coordinated Claude Code agents. Each mode returns progress through later tool results so the lead can keep working while edits run.

## Architecture at a glance

- **Shared editor hub:** file reads come from a local copy updated by hub events. Changes from other agents appear in subsequent tool results.
- **Ordered edits:** `type`, `rewrite`, and `edit` enqueue work by file. Failed jobs block later jobs on that file until the failure is observed.
- **Parallel writers:** separate Claude Code sessions can write whole files or patch blocks, with concurrent jobs limited by `--jobs`.
- **Agent coordination:** `super` adds named agents, file ownership, messages, status, and lead-defined checks. Sub-agents can work inside an agent's assigned files.

**Hub library:** `packages/uide_server/` supplies the local hub client and server code used by the MCP tools and tests. `dart pub get` resolves it from this repository.

## Detailed behavior and commands

An MCP server that lets Claude Code work in a uide workspace the way a person works at a
shared editor: it keeps typing while it goes on thinking, and it sees what others type
without asking.

- `type`, `rewrite` and `edit` return at once. The text is typed into the file in the
  background at `--cps` characters per second (default 300), live in the IDE.
- Jobs on one file run in the order they were queued, so a line number means the file after
  the agent's earlier jobs. A failed job skips the jobs queued behind it on that file until
  the agent has seen the failure.
- Every tool result ends with `[since your last call]`: jobs that finished or failed, what
  other agents changed in followed files (with the changed lines), and messages. A file is
  followed once the agent reads or writes it, or when someone else starts typing into it.
- `read` answers from a local copy kept current by hub events, so it costs no wait. It
  shows `\r\n` line breaks as `\n`, so text copied from it fits `edit`.
- `edit` matches each `old` in that copy first, so an edit of a followed file sends one
  request and no read; the hub still applies the batch atomically. In a CRLF file `\n` in
  `old` and `new` becomes `\r\n`, and `type` and `rewrite` break lines the same way. An
  `old` that differs from the file only in trailing whitespace or line endings, at exactly
  one place, is applied there; indentation and everything else must be exact. A failed
  edit names which one failed and how to fix it: the closest lines, numbered, with the
  first line that differs, or the line of each match when `old` is not unique. A copy
  that is behind the hub gets one fresh read and another try.
- `wait` blocks until something happens or `ms` pass (max 30000).

Updates from other agents arrive with the next tool result after the current reply.

## Build and run

```
dart pub get
dart test
dart compile exe bin/continues.dart -o build/continues.exe
```

It needs a running uide hub for the folder: `UIDE_URL`, else the nearest `.uide/hub.json`
whose hub still answers. If this folder's hub is stopped, that is a parent folder's hub, so
the first tool result names the root that paths are relative to.
A local `.mcp.json` can register it for Claude Code sessions opened here; the tools show up as
`mcp__continues__<name>`. It can run next to the `uide` server.

```
continues [--name <agent>] [--cps <n>]
```

`--name` is its name on the hub (default `claude-continues`); `--cps 0` types each write in
one go. Every CLI takes a value after a space or after `=` (`--cps=0`), prints its usage for
`--help` or `-h`, and for a bad command line names what is wrong (`continues: --cps takes a
whole number, not "x"`), prints the usage to stderr and exits 64. stdout carries only MCP.

## The parallel version

`parallel` is the same server, except that the agent no longer types the text itself. It
writes the way `parrlael.py` does: the agent sets a shared contract, and one Claude Code
writer per file streams that file into the workspace while the others write theirs.

- `write {task, contract, files: [{path, purpose, provides?, uses?}], model?}` queues one writer
  per file. Each writer sees the task, the contract and the list of files in the call, never
  the other writers' output, so every name the files share belongs in the contract.
- `edit {files: [{path, change}], task?, contract?, model?}` queues one writer per file. When its
  turn comes it reads the file as it is, makes the change and streams the whole new file back.
- `model` runs every writer in that call on another model, such as a faster one for simple
  mechanical changes; without it they run on `claude-opus-5-5`.
- A file over 150 lines or 8000 characters is changed in patch mode instead, so a small change
  costs a small reply. The writer gets the file raw and answers with search/replace blocks
  (`<<<<<<< SEARCH`, the exact current lines, `=======`, their replacement, `>>>>>>> REPLACE`),
  which are applied as one atomic batch: `done #n: edited <path> (3 replacements, v9)`. While
  they come in, `read` shows the characters received. `NO CHANGES` leaves the file as it was.
  A reply with no blocks, a broken block, or a block that does not match falls back once to a
  whole-file writer: `wrote <path> (patch failed: <reason>; rewrote 1234 chars, v9)`. `write`
  always writes whole files.
- `read`, `files`, `say` and `wait` are the same as in `continues`; `type` and `rewrite`
  are not offered.
- Both return at once. At most `--jobs` writers (default 8) stream at a time. Jobs on one
  file still run in order, and a failed job still skips the jobs queued behind it.
- A writer replaces its file through an overwrite stream, so a failure (a refusal, a reply cut
  off, a Claude Code error) rolls the file back. One outer ``` fence around a reply is stripped.
  In patch mode nothing changes until the whole reply is in, and fence lines outside the blocks
  are ignored.
- Checking the result is the agent's step: read the files or run the build, then send the
  broken ones back through `edit` with the error.

Each writer is one `claude -p --output-format stream-json --include-partial-messages` run,
so it uses your Claude Code login and counts against your Claude Code usage; no API key is
needed. It runs on `claude-opus-5-5`. It runs in the temp folder with no tools, no MCP servers, no settings
files (so no plugins or hooks), no slash commands and no saved session, and gets the prompt
on stdin. `claude` must be on the `PATH` the server starts with.

```
dart compile exe bin/parallel.dart -o build/parallel.exe
parallel [--name <agent>] [--jobs <n>]
```

A local `.mcp.json` can register it as `parallel`; the tools show up as `mcp__parallel__<name>`.

## The super version

`super` is `parallel` plus full Claude Code agents. Writers are the fastest way to produce whole
files from a contract; agents are for work that needs looking around or many small edits.

- `agents {task, contract?, agents: [{name, goal, model?, owns?}], checks?: [{name, run, cwd?}], tools?}`
  starts one agent per goal, up to `--jobs` at once (apart from the writers). Each is a `claude -p`
  session in the workspace root that reads and searches the project and changes files through the
  hub, so every edit lands at once and the others see it live. It sees the others' changes and
  messages in its tool results, and messages the others or the lead with `say`. Agents run on
  `claude-opus-5-5`; `model` picks another one for an agent.
- `tools` gives every agent the call starts, and its sub-agents, any of `Bash`, `WebFetch` and
  `WebSearch` on top of `Read`, `Glob` and `Grep`. `Bash` runs any command with no permission
  prompt, so leave it out unless the work needs it. Only the lead sets `checks` and `tools`.
- `checks` are the commands the agents may run: `run` is the program and its arguments
  (`["dart", "test"]`), `cwd` a repo-relative folder (default the workspace root). Every agent the
  call starts, and its sub-agents, gets a `check {name}` tool and is told to run them before it
  reports. `check` waits for the command and returns `exit <code> in <time>` with the last 80 lines
  (8000 characters) of its output, stdout and stderr, without `\r` redraws or ANSI escapes. An
  agent can only run these; it can never add or change one. On Windows the command runs through
  the shell, so `.bat` and `.cmd` shims such as `flutter` work. A check is killed with everything
  it started after 10 minutes. Only one check runs in a folder at a time, across every agent: a
  lock file in the system temp folder, keyed by the folder, holds the others until it is done.
- `owns` lists the repo-relative files and folders (a folder ends with `/`) an agent may change.
  Its `type`, `rewrite` and `edit` anywhere else fail with
  `not_yours: <path> is <owner>'s part; ask <owner> with say`, or `nobody's part`; the most specific
  owner across the team wins, so a file given to one agent is out of bounds for the agent that
  owns its folder. Paths match without regard to case. An agent without `owns` may change any file.
- When an agent is done, the lead's next result carries `done #n: agent <name> finished` with its
  report; a failure comes as `failed #n`.
- `say` to an agent's name reaches it while it works; `stop {name}` ends a running or queued agent.
- `status` shows every agent started so far, one line each: queued, running, done, failed or
  stopped, for how long, how many tool calls it made, and its latest tool call (`edit lib/a.dart`,
  `say to ui`) or line of text, e.g. `ui: running 2m10s, 14 tool calls, now: edit web/app.js`.
- `write`, `edit`, `read`, `files`, `say` and `wait` are the same as in `parallel`.
- Agents can split their own part among sub-agents. With `--depth 1` (the default) each agent's
  server also has `agents`, `stop` and `status`, and runs up to `--sub-jobs` sub-agents at once
  (default 2). A sub-agent is named `<agent>-<name>` on the hub, works under the same rules,
  reports to its agent, and cannot start agents of its own unless `--depth` is higher (at most 3).
  It gets its agent's checks. Its `owns` must lie inside its agent's; one given none gets all of
  them. While it runs, its agent keeps off the files it gave it.
  Every level multiplies the agents that can run at once: 8 agents with 2 sub-agents each is up
  to 24 Claude Code sessions. `--depth 0` turns sub-agents off.
- Agents end with the session that started them: when the lead's session closes, or an agent
  finishes, every agent it started that is still running is stopped.

Each agent has only `Read`, `Glob` and `Grep` among the built-in tools (plus its `tools`), and one MCP server,
`continues` (tools `mcp__continues__<name>`), which is this same program run with `--agent`:
`continues` with every write applied at once, plus the agent tools while `--depth` is above 0,
and `check` when it has checks. It finds its checks, its `owns` and the team's owners as JSON in
the `CONTINUES_AGENT` environment variable, which the server that starts the agent sets for this
server alone, in the `env` of its MCP config; a bad one makes it exit 64 naming the variable.
Only that server's tools (and its `tools`) are allowed; anything else that would ask for
permission is denied, so an agent without `Bash` runs no commands but its checks. It loads no
settings files (so no plugins or hooks) and saves no session. An agent that sits in a tool call,
such as a long check, may stay silent for up to 30 minutes, otherwise for 10. The lead still
checks the whole: run the build or the tests, then send fixes back through `edit` or a new agent.

```
dart compile exe bin/super.dart -o build/super.exe
super [--name <agent>] [--jobs <n>] [--depth <d>] [--sub-jobs <k>]
super --agent --name <agent> [--depth <d>] [--jobs <k>]
```

`--jobs` is at least 1 and `--depth` from 0 to 3. The second form is the agent's server, which
the lead starts itself: `--name` is required, `--jobs` is how many sub-agents run at once
(default 2), `--depth` defaults to 0, and `--sub-jobs` is refused. The lead starts it with the
same program: the compiled executable, or `dart` with the script or snapshot when run with
`dart run`.

A local `.mcp.json` can register it as `super`; the tools show up as `mcp__super__<name>`.
