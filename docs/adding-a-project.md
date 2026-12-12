# Adding a Project

Each reviewed project lives at the workspace root, `<name>/`, described by `<name>/project.yaml`.
Shared tooling (`bin/`, `.claude/`) lives at the workspace root too, and is reused across projects; a project only supplies config and, optionally, its own hooks.

This doc covers the hook contracts, `project.yaml` schema, and the steps to add a project - both from-scratch and GitHub-PR-flavored.
It does not cover the workspace repo's overall layout (see [workspace.md](workspace.md)) or runtime setup (see [setup.md](setup.md)).

## project.yaml

```yaml
name: <name>
base_branch: <branch>          # branch patches are diffed/built against
clone_url: <url>               # optional; upstream to seed master/ (task init-master)
ingestion: { hook: <name> }    # ingestion hook (project dir, workspace bin/, or infra bin/)
build:
  hook: <name>                 # build hook (project dir, workspace bin/, or infra bin/)
  default_config: <config>     # config file under <name>/configs/
  queue_configs: [<config>...] # configs the orchestrator builds per topic
review:
  command: <name>:review-patch # slash command, see .claude/commands/<name>/
  phases: <name>               # phase dir under .claude/review-phases/ (see Review phases)
  route: single                # route in its phases.yaml: single (default in the examples), findings or full
  agent: claude                # optional; claude (default), codex, agy, alternate, all or both (see Review agent)
  agents: [claude, agy]        # optional; alternate/all only: the agents taking part, default all three
  primary: claude              # optional; all/both only: the agent that validates and summarizes
  discovery_on: [major, redesign] # optional; all/both only: triage classes that get the discovery passes, default every review
  max_paused: 1                # optional; all/both only: go on without this many paused agents, default 0
  repro_timeout: 300           # optional; seconds per finding reproducer in the runner pre-pass (format 2 routes), default 300
  max_changed_lines: 5000      # optional; skip topics with more changed lines (checked after ingest, before build); 0 = off
  triage: true                 # optional; format 2 routes: classify a later version against the previous one before the agents run, default true (see setup.md, Findings format)
  claude:                      # optional; overrides the phases.yaml model/effort of every phase
    model: opus
    effort: high
  codex:                       # optional; defaults shown
    model: gpt-6.2-astra
    effort: xhigh
  agy:                         # optional; defaults shown
    model: gemini-4-neon
    effort: xhigh
prune:
  days: 2                      # optional; overrides REVIEW_PRUNE_DAYS for this project (0 disables)
```

`review.phases` is required for the headless runner.
A project without it is still launched as an interactive claude session running `review.command`, with a warning in the queue log.
`review.route` defaults to `full` when unset.

### Review agent

`review.agent` picks the agent that runs the review sessions.
Without it every review runs on claude, as before.

- `claude` - every phase runs as `claude -p`.
- `codex` - every phase runs as `codex exec`.
- `agy` - every phase runs as `agy --print` (Antigravity CLI).
- `alternate` - each review runs on one agent of `agents`, taking turns between versions.
- `all` - every agent of `agents` on one review: the others run a discovery pass each, `primary` validates and summarizes; needs `route: single` or `findings`, any other route fails the review.
- `both` - the old name of `all` with `agents: [claude, codex]`; an explicit `agents` list wins.

`agents` lists the agents `alternate` and `all` use, in any order; they always go claude, codex, agy.
Without it they use all three.
It is ignored for a single-agent mode.
`primary` defaults to claude, or to the first agent of the list when claude is not in it; it must be in the list.

The phases.yaml models are claude names.
`review.claude.model` and `effort` override them for every phase; codex and agy ignore them and use their own `model` and `effort` (codex default `gpt-6.2-astra`, `xhigh`; agy default `gemini-4-neon`, `xhigh`).
An agy model name with an effort suffix (`gemini-4-neon-high`) gets no `--effort` unless `review.agy.effort` is set.

`alternate` picks the agent of a review:

1. A review already started keeps its agent; else the agent after the one that reviewed the previous version (claude when its `usage.json` names none); else the topic number modulo the number of agents (with two: even the first, odd the second; a topic without digits uses a stable hash of its name).
2. If that agent is paused by a usage limit, the next one that is not runs.
3. A usage limit during the review hands the rest of it to the next agent that is not paused, at once; with all paused the runner waits for the earliest reset and goes on with that agent.

`all` runs the route's one phase once per agent; a route with more phases fails the review:

1. `discovery-<agent>` on each agent that is not `primary`, one after another.
   The prompt is the single prompt with `$OUTDIR` and the header's output directory set to `<outdir>/<agent>/`, plus a header note to stop after the overview, design review and code review.
   The runner commits that subdir after the session.
2. The route's phase (`review`) on the primary, with a header note listing the finished discovery subdirs: add their code findings missing from its own code review as candidates before validation, marked with the pass that found them, and weigh their design concerns in the summary.
   A skipped discovery, or one that wrote no `<agent>/02-code-review.md`, is left out of the note; with none left there is no note.

`all` needs a review prompt that writes every output under `$OUTDIR`, as the example commands do; an older prompt that hardcodes `findings/<topic>/vNN/` paths writes outside the subdir during discovery and fails the check below.

However a discovery ends (done, failed, or skipped on a limit), the runner checks the version dir: a change outside that discovery's `<agent>/` (committed since its first try started, staged or untracked) fails the review, naming the files.
`metadata.json`, `usage.json` and the paths already uncommitted when the first try started are exempt, and nothing is reverted.
The commit before the first try stays in `usage.json` as `discovery_base` until that discovery is done, with those paths as `discovery_dirty`, so a resumed discovery still catches what an earlier try wrote; remove or revert those files and commit before rerunning.
A resumed review does not rerun a finished or skipped discovery, and a review whose route phase is already done runs no discovery (unless an earlier discovery try is pending, so its check still runs).
`--agent` (below) runs a plain one-agent review, with no discovery.

`discovery_on` keeps the discovery passes of `all` for big changes.
It lists the triage classes (`cosmetic`, `minor`, `major`, `redesign`, see [setup.md](setup.md#findings-format)) that get them; the first reviewed version of a topic always does.
A later version whose class is not in the list runs on the primary alone, and so does one whose triage fell back or gave no result.
Triage runs on claude, so while claude is paused it falls back and later versions run on the primary alone.
Its discovery phases are in `usage.json` as `skipped` with the reason (`triage minor`, `triage fallback`, `no triage`), and the review is not degraded.
An empty list keeps discovery to first versions.
Without triage (a format 1 route, `review.triage: false`, a replay) the key does nothing: every review gets the discovery passes.
A review that already ran a discovery keeps the rest of them on resume.

A usage limit is short when its reset is within 12 hours, long when it is further out:

| mode | short limit | long limit |
|---|---|---|
| `claude` / `codex` / `agy` | wait for the reset and retry | same, plus a tmux notice window naming the agent and the reset time |
| `alternate` | the next agent takes over | the next agent takes over |
| `all` / `both` | wait for the reset (keep every model), or degrade within `max_paused` | degrade, below |

`max_paused` lets `all` go on without short-limited agents too.
A paused agent is dropped when its limit is long, or when no more than `max_paused` agents of `agents` are paused, short or long; a dropped agent is handled as on a long limit.
With more of them paused a short-limited agent is waited for.
A pause that ends within 15 minutes is always waited for and is not counted.
The default 0 waits for every short limit.
The count is taken when the agent is needed: before its phase, and again when it hits a limit during it.

`all` with a dropped agent (a long limit, or a short one within `max_paused`):

- discovery agent dropped, before or during its discovery: that discovery is skipped and left out of the note; what a cut-short discovery wrote in the subdir is committed as the record.
- primary dropped: the first other agent of the list that is not dropped runs the review phase; its own discovery is not fed back, the others are.
- all dropped: the runner waits for the earliest reset and goes on with that agent.

A degraded review has `"degraded": true` in `usage.json`, a skipped discovery a `skipped` entry.

A provider can refuse the content: codex `flagged for possible cybersecurity risk` (no Daybreak access on the account), agy `blocked by content safety filters`.
A refusal pauses nothing, it is about this patch:

- `all` discovery pass: skipped, with reason `refused: <message>` and the try's tokens; what it wrote stays in its subdir and is left out of the note.
- `all` review phase: a `refused` entry, then the next agent of primary and the list that has not refused it runs the phase.
- `alternate`: a `refused` entry, then the next agent that has not refused it takes over.
- `claude`, `codex`, `agy` or `--agent`: the review fails, as any session error does.

A review where an agent refused or was dropped is degraded.

Every session's prompt header names its agent (`Agent: codex`).
The review commands have each finding in `03-review-validated.md`, and each finding the summary names, carry `**Found by:** <agents>`: the header's agent for its own findings, plus the discovery pass (its subdir name) for findings that pass reported.
`bin/findings-metadata` turns those lines into per-finding and per-agent credits in `findings.json` (see [workspace.md](workspace.md)); a custom review command should keep the line.

`claude`, `codex` and `agy` never switch: a limit waits for the reset, and one more than 12 hours away also opens a tmux window `LIMIT-<agent>`.
`bin/review-run --agent claude|codex|agy` forces one agent for a run, whatever the mode, with no switching; an `all` project then takes any route.
codex and agy need their CLI logged in (see [setup.md](setup.md)); add them to a project only after that.
An `OPENAI_API_KEY` or `CODEX_API_KEY` in the environment gets a warning, like `ANTHROPIC_API_KEY`: codex may bill it; so does `GEMINI_API_KEY` for agy.

## Hook resolution

A hook is referenced by bare name.
It is resolved in this order:

1. `<name>/<hook>` (project-local, in the workspace)
2. `workspace/bin/<hook>` (shared across this workspace's projects)
3. the infra repo's `bin/<hook>` (shipped with autoreviewer itself)

So project-specific hooks (e.g. postgres's `ingest`, `pg-build`) live in the project dir or workspace `bin/`; hooks reusable across any workspace (e.g. `github-pr`) live in the infra repo's `bin/` or the workspace's `bin/`.

## Hook contracts

### Ingestion hook

Invoked: `<hook> --project <name>/project.yaml <topic>`

Must populate `<name>/review/<topic>/` with the patch/diff files and a normalized `metadata.json`:

```json
{"project": "<name>", "topic": "<topic>", "version": <int>,
 "source_url": "<url>", "base_branch": "<branch>"}
```

The review command reads only this normalized file, so it is agnostic to the source (mailing list vs GitHub PR).

### Build hook

Invoked: `<hook> --project <name>/project.yaml <topic> <config>`

Must build `<topic>` using `<config>` (a file under `<name>/configs/`) into `<name>/builds/<topic>/<config>/` and write a `status.yaml` summarizing setup/build/install/test.

## Steps to add a project

1. `task new-project NAME=<name>` - copies `_template/` to `workspace/<name>/` (substituting `CHANGEME` for `<name>` in `project.yaml`), generates `workspace/.claude/commands/<name>/review-patch.md` from the `_git-pr` spine template (substituting `<PROJECT>`), and copies `workspace/.claude/review-phases/_git-pr/` to `workspace/.claude/review-phases/<name>/` (substituting `<PROJECT>`).
2. Edit `workspace/<name>/project.yaml`: `base_branch`, `ingestion.hook`, `build.hook`/`default_config`/`queue_configs`, `review.command`, `review.phases`, `review.route`.
   For a GitHub-PR project also add `source: <owner/repo>` and `topic_prefix: pr` (see below).
3. Add build configs under `workspace/<name>/configs/`.
4. Provide the build hook: reuse a `bin/` hook or add a project-local one.
5. Fill in the review command's marked regions (review context, review criteria, test-case kind, validation environment), and the same regions in the phase files - see drift check below for GitHub-PR projects; mailing-list-style projects hand-edit `.claude/commands/<name>/review-patch.md` directly.
6. Seed the master checkout. GitHub-PR projects create `master/` automatically at ingest time (see the github-pr contract below), so skip this. Mailing-list projects (postgres-style) need it before the first ingest: set `clone_url` in `project.yaml` and run `task init-master PROJ=<name>` - a one-shot, idempotent clone into `workspace/<name>/master`.
7. `task claude` - opens an interactive claude session in the workspace, cwd `workspace/`.
   Use it to develop and verify the build hook against a real topic before wiring it into the queue.
8. Enqueue work: `task enqueue -- <name> <topic>`, or for a GitHub-PR project bootstrap every currently-open PR at once with `../bin/enqueue-open-prs <name>` (run inside the container, e.g. via `task shell`, which lands you in `workspace/`).

### Completion signal (auto-close)

The orchestrator runs each review in a tmux window and arms a watcher that closes the window ~120s after a sentinel file appears.
The window runs `bin/review-run --done-file <sentinel> ...`, and the runner touches the sentinel when it ends, success or failure.
Each launch gets its own sentinel path, and the watcher closes the window by its tmux id, so re-queueing a topic while an older run of it finishes is safe.
A new review command or phase needs no completion step of its own.

The workspace `Stop` hook in `workspace/.claude/settings.json` touches `$REVIEW_DONE_FILE` only when that variable is set.
That is the case just for the interactive fallback (a project without `review.phases`).
Phase sessions run without it, so one finished phase never closes the window.
Phase sessions have `REVIEW_RUN=1` instead; a hook that should act in every review session, like the `PermissionRequest` auto-allow, checks `[ -n "$REVIEW_DONE_FILE$REVIEW_RUN" ]`.

A usage-limit hit does not end the review: the runner waits for the reset and retries (see [setup.md](setup.md#usage-limit-pause)).
With `review.agent: alternate` the other agent takes over instead, and with `both` a long limit leaves the review to one agent (see [Review agent](#review-agent)).

## Review phases

The runner reads the phase definitions from `workspace/.claude/review-phases/<name>/`, where `<name>` is `review.phases`:

- `phases.yaml` - the manifest.
- `shared.md` - text prepended to the prompt of every phase with `shared: true` (review context for the project).
- numbered phase files, `01-overview.md` ... - one prompt per phase.

Each phase runs as its own headless agent session, `claude -p` or `codex exec` (see [Review agent](#review-agent)).
The prompt is a header (project, topic, version, phase, output directory, review worktree, previous reviewed version) followed by `shared.md` (if the phase asks for it) and the phase file.
Phase files may start with frontmatter, which is dropped.
`$ARGUMENTS` (the topic), `$OUTDIR` (the findings dir) and `$PROJECT` are replaced in the text.
The header tells the phase to run only that phase, not to start background agents or background tasks, and to wait for every subagent before it ends.

### phases.yaml

```yaml
default_model: opus            # optional; per-phase `model` overrides
default_effort: high           # optional; per-phase `effort` overrides
routes:
  single:                      # the old one-session command, run headless
  - name: review
    prompt: "../../commands/<name>/review-patch.md"
    output: 05-summary.md
  full:                        # one session per phase
  - name: overview
    prompt: 01-overview.md     # relative to this dir
    output: 00-overview.md     # file in the findings dir
  - name: design
    prompt: 02-design.md
    output: 01-design-review.md
    shared: true               # prepend shared.md
  findings:                    # one-session route writing findings/F<n>.md files
  - name: review
    prompt: "../../commands/<name>/review-patch-findings.md"
    output: 05-summary.md
    format: 2                  # per-finding files, see setup.md
```

Phase keys: `name` and `prompt` (required, `name` unique within a route), `output`, `model`, `effort`, `shared`, `skip_if` (`file` in the findings dir plus a `match` regexp), `format`.
`format: 2` on a route marks the per-finding file format: the runner carries findings of the previous version before the session (see [setup.md](setup.md#findings-format)).
A missing prompt file, a duplicate phase name or an unknown route fails the run before any session starts.

After a phase ends, `output` must exist in the findings dir, or the phase fails.
The runner commits it if the phase did not.
A failed phase stops the review.
The runner calls `bin/findings-metadata` (which writes `metadata.json` in the findings dir) at the start and the end of the run.

### Routes

- `single` - the existing review command run as one headless session.
  The phase's `prompt` points at the command file, so the review behaves as before, and the run still gets logs and `usage.json`.
- `findings` - one headless session like `single`, with `format: 2`: it writes one file per finding and `bin/findings-build` generates `findings.json` and `05-summary.md`.
- `full` - one session per phase, each with a focused prompt.
  The examples set `route: single` until replays on `full` hold up against `single` reviews (see [setup.md](setup.md#replaying-a-review)).

Switch a project by changing `review.route`.
To try a route on an already reviewed topic without touching the workspace repo, replay it: `bin/review-replay <project> <topic> <vN> full` (see [setup.md](setup.md#replaying-a-review)).
`bin/review-run --render <phase> <project> <topic>` shows the exact prompt a phase gets.

## Git-PR projects (psp, pg_tde, ...)

Projects reviewed from GitHub PRs use the shared `bin/github-pr` ingestion hook and set two extra `project.yaml` fields:

- `source: <owner/repo>` - the GitHub repo (used by `gh`).
- `topic_prefix: pr` - bare numeric topics are prefixed with `pr` (e.g. `enqueue psp 123` -> `psp pr123`).
  Postgres keeps the default `t`.

`base_branch` in `project.yaml` is only a default/fallback.
The real review base is **the PR's base branch**, fetched from GitHub at ingest time and written into `metadata.json` (`base_branch`).
All diff/build/review logic reads it from there.

### github-pr ingestion contract

Invoked `bin/github-pr --project <project.yaml> pr<N>`.
It:
- fetches the PR base branch and `pull/<N>/head` into `master/`,
- creates `review/pr<N>/` as a detached worktree at the PR head,
- writes `review/pr<N>/discussion.txt` (PR body + comments + reviews + review threads, via `gh`),
- writes normalized `metadata.json` (`project, topic, version, source_url, base_branch, pr_number, head_sha`); `version` = max existing `findings/pr<N>/v*` + 1.

Requires `gh` authenticated (`gh auth login` or `GH_TOKEN`).

### Reviewing a fork branch before a PR exists

A git-PR project also reviews a branch of any fork of its `source`, with the same command, phases and build configs:

```bash
task enqueue -- pg_tde alice:fix/leak
```

`<owner>:<branch>` is the branch `fix/leak` of `https://github.com/alice/<repo>`, `<repo>` being the repo name of the project's `source` (a fork that was renamed is not found).
It is queued as topic `br-<owner>__<branch>`, with every character of the branch name outside `[A-Za-z0-9._-]` replaced by `-`: here `br-alice__fix-leak`.
That topic names `review/`, `builds/` and `findings/` directories like a `pr<N>` topic does, and can be enqueued as is to review the branch again.

`bin/github-pr` hands every `br-*` topic to `bin/github-branch`, so `ingestion.hook` stays `github-pr`.
It:
- lists the fork's branches and takes the one whose name maps to the topic (it fails when none or several do, e.g. `fix/leak` and `fix-leak`),
- fetches the project's `base_branch` and the branch head into `master/` (no `gh`, no token: the fork must be public and the branch pushed),
- fails when the branch has no commit that is not in `base_branch`,
- creates `review/<topic>/` as a detached worktree at the branch head,
- writes `review/<topic>/discussion.txt`: there is no PR discussion, so it holds the commit messages and says so,
- writes normalized `metadata.json` (`project, topic, version, title, source_url, base_branch, branch_owner, branch, head_sha`); `source_url` is the GitHub compare page, `title` the commit subject for a single commit, else `<owner>:<branch>`.

The review base is always the project's `base_branch`, as there is no PR to say otherwise.

By default the poller does not watch branches: enqueue again after a push.
To have reviewed branches re-reviewed when they get new commits, add `branches: true` to the `poll` block:

```yaml
poll:
  enabled: true
  branches: true
```

A branch is watched while `<name>/findings/br-<owner>__<branch>/` exists: the first review is always enqueued by hand, and removing the findings ends the watch.
Each cycle the poller lists the branches of every watched fork (`git ls-remote`, no token) and enqueues a topic once its head has changed and stayed the same for `debounce_minutes`, as for a PR.
A head reviewed by hand meanwhile, or already waiting in the queue, is not enqueued again.
A branch that was deleted, or a fork that cannot be listed, is skipped.
The state is in `state/branch-poll.state`, apart from the PR poll state.

Once the PR is opened it is a separate `pr<N>` topic; the two are not linked.
A watched branch whose head is the head of an open PR of the project (a draft included) is not enqueued: the review happens on the PR.
Remove the `br-` topic then (`findings/`, `review/` and `builds/`), or keep its findings for the record: it costs one `git ls-remote` per cycle.

### Command template and drift check

The per-project review commands under `workspace/.claude/commands/<name>/review-patch.md` are hand-maintained copies of `workspace/.claude/commands/_git-pr/review-patch.md`.
The phase dirs `workspace/.claude/review-phases/<name>/` are copies of `workspace/.claude/review-phases/_git-pr/` and follow the same rules.
Only the regions between `<!-- project-specific:start -->` and `<!-- project-specific:end -->` markers may differ per project; everything else - the spine - must match the template with `<PROJECT>` substituted.

There are **four** marked regions, in file order:

1. **R1 - review context.**
   Project idioms the reviewer must know to avoid false positives.
2. **R2 - Phase 3 review criteria.**
   The bullet list the code review is run against.
3. **R3 - Phase 4 test-case kind.**
   What a validation subagent should write (SQL/TAP for Postgres projects; a shell script driving the binary, or C, for a non-Postgres project).
4. **R4 - validation environment.**
   How to get a runnable artifact - a PG server for the Postgres projects; a built binary plus scratch setup for others.

The template holds placeholders in all four; each project holds the real content.

`bin/check-command-drift` verifies this (exit 1 + diff on drift).
It derives the list of projects to check by scanning `workspace/*/project.yaml` for `ingestion.hook: github-pr` - no hardcoded project list to maintain.
It compares each against the spine template at `workspace/.claude/commands/_git-pr/review-patch.md`.
It also compares every file in the project's phase dir against the same file in `review-phases/_git-pr/` (spine only, `<PROJECT>` substituted), and reports a missing phase dir or file (`MISSING`) and a file the template does not have (`EXTRA`) as drift.
The check runs automatically (non-fatal, warning only) at `review-queue` startup, so drift surfaces without a separate CI step.

When editing the review pipeline, edit the templates first (the command and the phase files), propagate to each project, and rerun the check (`bin/check-command-drift`).

The postgres commands (`postgres/review-patch.md`, `postgres/review-commits.md`), the postgres phase dir and the mailing-list skeleton (`_template/review-patch.md`) are hand-maintained and outside the check - mirror spine changes into them manually.

### Cross-project build dependency (pg_tde -> PSP)

Some extension projects build against another project's install rather than standing alone.
`pg_tde` is the worked example: its build hook (`pg_tde-build`) builds and tests pg_tde against a Percona Server for PostgreSQL (`psp`) install, resolved by convention from each config's `psp_branch`/`psp_config`: `psp/builds/<psp_branch>/<psp_config>/install`.
If that install is missing, the hook builds it first via `bin/pg-build`, then builds pg_tde with `-Dpg_config=<install>/bin/pg_config` and runs `meson test` against it.
The PSP install must be a full meson install so `pgxs/src/test/{regress,perl}` are present for pg_tde's TAP tests.

`psp/master/` must exist first - seed it with `task init-master PROJ=psp` (or clone it by hand) before running a pg_tde build or review.
Both `pg_tde` and `psp` ship as reference projects in `examples/workspace/`.

### Automatic PR polling

Add a `poll` block to `project.yaml` to opt in to automatic re-review when a PR's head commit changes:

```yaml
poll:
  enabled: true
```

When `review-queue` starts and at least one project has polling enabled, it spawns `bin/review-poll` in a tmux window named `poller` (in the `reviews` session).

The poller wakes every `REVIEW_POLL_INTERVAL` seconds (default: 180) and, for each enabled project with a `source`, checks all open PRs via `gh`.
If a PR's `head_sha` changed since it was last enqueued, the PR is re-enqueued.
Only new commits trigger a re-review - comments and review threads are ignored.

To re-review only PRs you have already reviewed, add `only_reviewed: true` to the `poll` block.
A changed or new PR is then enqueued only if `<name>/findings/<topic>/` exists; otherwise its head is recorded and skipped.
Once you review such a PR by hand (`task enqueue`), its later pushes are polled like any other.

To leave draft PRs alone, add `skip_drafts: true` to the `poll` block.
A draft's head is not recorded (the poller keeps it under `drafts` in the state only to log it once), so when the PR is marked ready for review it is polled as a new PR, even without a new push.
A draft can still be reviewed by hand with `task enqueue`.

A changed or new PR is not enqueued right away: the poller waits until its head has stayed the same for `debounce_minutes` (default 120), so a burst of pushes gets one review of the last one.
A newer push restarts the wait.
When the wait ends, a PR already in the queue (e.g. enqueued by hand meanwhile) or whose review worktree is already at that head is recorded and not enqueued again.
Set `debounce_minutes: 0` in the `poll` block to enqueue on the first cycle that sees the change.
The wait applies to GitHub-PR projects only; hackorum topics are enqueued as before.
While waiting, the poller logs `<name>: <topic> new commits <sha>, waiting for quiet (<n> min)` and keeps the pending head in `state/poll.state`.

On first run the poller silently baselines: it records the current head shas for all open PRs and enqueues nothing.
Only subsequent new commits or brand-new PRs are picked up from that point on.

### Bootstrapping a project's existing open PRs

Because the poller baselines silently, PRs that were already open when a project is added are never enqueued automatically.
Queue them once with:

```bash
../bin/enqueue-open-prs <project> [--dry-run]
```

(run inside the container - `task shell` lands you in `workspace/`, then `../bin/enqueue-open-prs ...`).
It reads `source` and `topic_prefix` from the project's `project.yaml`, lists open PRs via `gh`, and enqueues each one.
Safe to run before or after the poller's first cycle - the baseline enqueues nothing either way, so there is no double-processing.

This is deliberately a one-shot command rather than a `project.yaml` flag: a declarative "enqueue existing on baseline" option would re-enqueue every open PR whenever the poll state file is lost or corrupted.

State is tracked in `state/poll.state` at the infra repo root (override with `REVIEW_POLL_STATE`).
This file is gitignored (it lives under `state/`, not in the workspace).

### Hackorum polling (postgres)

Mailing-list projects can be fed from the [hackorum](https://hackorum.dev/help/api) event feed instead of manual `task enqueue`:

```yaml
poll:
  enabled: true
  hackorum: true
  only_reviewed: false   # optional
```

Each poll cycle reads `branch.created` events from `https://hackorum.dev/api/v1/events` (`HACKORUM_API` overrides the API base URL, default `https://hackorum.dev/api/v1`).
Hackorum emits one per patchset version on its first apply attempt; rebases are not re-reported, so they never trigger a review.
A branch `t<id>_<N>` that applied and was pushed to GitHub enqueues topic `t<id>` (version `N`).
Branches that failed to apply are skipped.
Applied but not yet pushed branches are kept pending and rechecked each cycle for up to 24h.

A version is skipped when `findings/t<id>/v<N>` already exists or a version `>= N` was already enqueued by the poller.
A topic that is already waiting in the queue (a line after the one currently being processed) is not enqueued again, and neither is one enqueued earlier in the same cycle: ingest always takes the latest patchset, so one queued review covers every version that arrived meanwhile.
With `only_reviewed: true`, only topics that already have `findings/t<id>/` are enqueued.

On first run the poller baselines at the current time and enqueues nothing: the backlog is never processed.
If the stored cursor is older than hackorum's 90-day retention (`cursor_expired`), it re-baselines the same way.
API errors skip the hackorum step for that cycle; the cursor only advances after a page is fully processed.

State lives in `state/poll.state` under `<project>.hackorum` (`cursor`, `pending`, `enqueued`).

### Base-branch refresh

Each poll cycle, before checking PRs, `review-poll` refreshes every poll-enabled project's base branch(es): `git fetch origin <base>` then force the local ref to `origin/<base>` - `reset --hard` when that branch is checked out (e.g. postgres `master/`), `branch -f` when the checkout is detached (e.g. the GitHub-PR host).
The base is treated as a canonical upstream mirror; local edits on it are discarded.

- GitHub-PR projects refresh the distinct set of open-PR base branches (from `baseRefName`) unioned with `base_branch`.
- A project with `poll.enabled: true` and **no** `source` (e.g. postgres) is *refresh-only*: its base is refreshed every cycle, but it polls no PRs and stores no PR state.
  `state/poll.state` still holds its commit-review and hackorum state when those are enabled.

Because of this, `poll.enabled` only requires a `base_branch`; `source` is optional.

### Commit review (optional)

A project may add a `commit_review` section to `project.yaml` to get triage reviews of new `base_branch` commits.
Requires `poll.enabled: true`.

```yaml
commit_review:
  command: <name>:review-commits
  window: "02:00-05:00"   # local-time enqueue window (default shown)
  max_batch: 10           # max commits per session (default shown)
  agents: [claude, agy]   # optional: each listed agent reviews every batch
```

When the base-branch refresh pulls in new commits, the poller checks whether to enqueue a batch: only if the current local time falls inside the configured `window` AND at least 20 hours have passed since the last batch was enqueued (use `REVIEW_POLL_COMMITS_NOW=1` to bypass both for testing).
On first enablement, the poller baselines to `HEAD~20`, so the first batch covers up to 20 existing commits.

Each batch enqueues `<project> commits <from>..<to>` with at most `max_batch` commits per session.
The queue launches `bin/review-run --commits <project> <from>..<to>`, which runs the `command` (a slash command like `<name>:review-commits`) as one headless session on the refreshed base checkout - no ingest and no build step.
Without `agents`, commit reviews run on the project's `review.agent` (`all` / `both` pick one agent like `alternate`, switching on a usage limit) and log to `state/logs/<project>-commits-<from>-<to>/commits.jsonl`.
With `agents`, each listed agent runs the command on the batch, one after another, logging to `commits-<agent>.jsonl`; the queue holds the batch while a listed agent has a short usage limit, and an agent with a long one (over 12h, also when hit mid-run) is skipped for that batch, logged with status `skipped`; the batch fails when every agent is skipped.
`--agent` forces one agent and ignores the list.
Claude runs on opus; per-agent `review.<agent>` model and effort settings apply.
Commit reviews have no phases and log usage to `state/usage.log`.
The command gets the running agent as `$AGENT`.

Flagged commits are written to `<name>/findings/c<sha>/v1/`, one `00-commit-review-<agent>.md` per agent that flagged it (older reviews: `00-commit-review.md`).
The webapp lists `c<hex>` topics of a project with a `commit_review` section as a separate project, `<name>-commits`.

The ledger `<name>/commit-reviews.log` (gitignored) records each reviewed commit: one line per commit, format `<timestamp> <sha> CLEAN|FLAGGED <agent> <subject>` (older lines have no agent).
The poller's own progress is tracked in `state/poll.state`.

## Generic build hooks (reference, from the example workspace)

These live in `examples/workspace/bin/` and are worth knowing about before writing a new build hook from scratch.

### Generic PGXS extension builds (`ext-build`)

`bin/ext-build` is a reusable hook for **standalone PGXS extensions** - those whose `meson.build` only works in-tree (it references `contrib_mod_args` &c.) but whose `Makefile` builds standalone via `make PG_CONFIG=<pg_config>`.
Like `pg_tde-build` it resolves a PSP install by convention from each config's `psp_branch`/`psp_config` (auto-building it via `bin/pg-build` if missing) and installs the module into that PSP install.
It exports the checked-out tree (PR head or master tip) into the build dir via `git archive` so the review worktree stays clean.

Config keys (`<name>/configs/<config>.yaml`): `psp_branch`, `psp_config` (required), `make_args` (extra make vars), `run_tests` (run `make installcheck` - needs a running server; default false).

**C++ caveat:** a meson-built PSP install ships an empty `CXX`/`CXXFLAGS` in its pgxs `Makefile.global` (PG's meson build doesn't export C++ vars for PGXS), so a C++ extension won't compile unless the config passes them explicitly.

### Stable-branch base builds (`pg-build`)

`bin/pg-build` builds three source kinds: `master`, a review topic (`review/<topic>`), or a **branch name** - the latter creates a detached worktree under `<name>/branches/<branch>` and builds into `builds/<branch>/<config>/`.
This is how a stable-branch install (e.g. a psp stable branch that pg_tde consumes) gets built without being a review topic itself.

Test limits (config keys): `test_timeout` (per test, default 300s; meson scales PG's 1000s test timeout via `--timeout-multiplier`, make arms an `alarm()` in each TAP script through `PERL5OPT`) and `test_wall_timeout` (whole test step, default 1800s; the step's process group is killed and `status.yaml` records `test: timeout`). `null` disables either.
pg_regress suites under make have no per-test limit, only the wall limit.
