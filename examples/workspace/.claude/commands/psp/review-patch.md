---
description: "Run automated review of a GitHub PR"
---

# Automated GitHub PR Review

You are conducting a thorough, automated review of a GitHub PR.
Run the full 6-phase pipeline below without stopping for user input.
Commit after each phase.

## Setup

The topic to review is: `$ARGUMENTS`

### Step 1: Validate Inputs

1. Verify `psp/review/$ARGUMENTS/` exists -- if not, stop with an error telling the user to run the ingestion hook (`../bin/github-pr --project psp/project.yaml $ARGUMENTS`) first
2. Verify `psp/review/$ARGUMENTS/metadata.json` exists -- if not, stop with an error telling the user to run the ingestion hook (`../bin/github-pr --project psp/project.yaml $ARGUMENTS`) first
3. Read `psp/review/$ARGUMENTS/metadata.json` and extract:
   - `version` -> this is the version number (NN)
   - `source_url` -> GitHub PR URL
   - `topic` -> canonical topic id
4. The output directory is `$OUTDIR` (relative to the workspace root); the runner created it. Use it verbatim -- do NOT recompute the version number or pick a different directory.
   If the path in the previous sentence is still a dollar-sign placeholder (this command was run by hand, not by the runner): resolve the `psp/current-reviews/$ARGUMENTS` symlink if it exists, otherwise use `psp/findings/$ARGUMENTS/v{version}/` and create the relative symlink `psp/current-reviews/$ARGUMENTS` -> `../findings/$ARGUMENTS/v{version}`. Read every `$OUTDIR` below as that directory.

### Step 2: Initialize Output Directory

1. Create the output directory and subdirectories (the directory itself may already exist and be empty -- that is expected):
   ```
   $OUTDIR/
   $OUTDIR/patches/
   $OUTDIR/tests/
   ```
2. Generate the PR diff into `patches/`: read `base_branch` from metadata.json, then run `cd psp/review/$ARGUMENTS && git diff <base_branch>...HEAD > $OUTDIR/patches/pr.diff`
3. Check for previous versions: look for other `v*/` directories in `psp/findings/$ARGUMENTS/` -- note the highest previous version path if it exists
4. Write the committed review metadata (idempotent; safe if the orchestrator already ran it): `../bin/findings-metadata --project psp/project.yaml $ARGUMENTS`

### Step 3: Load PR Discussion

The ingestion hook already wrote the full PR discussion (PR description, issue comments, reviews, and review-thread comments) to `psp/review/$ARGUMENTS/discussion.txt`.
Copy it to `$OUTDIR/discussion.txt`.
Do NOT fetch anything from the web.
If the file is missing, note it in `00-overview.md` and continue.

### Step 4: Check Build Status

Read `psp/builds/$ARGUMENTS/*/status.yaml` for build/test results.
If tests failed, also read the relevant test logs from `psp/builds/$ARGUMENTS/*/logs/test.log`.

### Step 5: Initial Commit

```
git add $OUTDIR/
git commit -m "review($ARGUMENTS): initialize v{version} review"
```

---

<!-- project-specific:start -->
## PSP Fork Context

PSP is Percona's PostgreSQL fork; PRs are typically upstream ports/merges or Percona-specific features.
Beyond normal PostgreSQL review, assess: is the divergence from upstream justified and kept minimal; does the change increase future upstream-merge friction; are Percona-specific symbols and GUCs clearly namespaced.

## PostgreSQL Review Context

When reviewing PostgreSQL code, keep these idioms in mind to avoid false positives:

1. **Memory contexts (MemoryContext)**: PostgreSQL uses hierarchical memory contexts.
   `palloc()` allocates in the current context, freed when that context is destroyed.
   Don't flag "missing free" for palloc'd memory in transaction or statement contexts -- it's freed automatically.

2. **ereport/elog with ERROR or higher**: These `longjmp()` out of the current execution.
   Code after `ereport(ERROR, ...)` is unreachable.
   Don't flag "missing return after error."

3. **PG_TRY/PG_CATCH**: Exception handling via `setjmp/longjmp`.
   Resource cleanup goes in `PG_CATCH` or `PG_FINALLY` blocks.

4. **Buffer pins and locks**: `LockBuffer()`, `ReleaseBuffer()`.
   The pin/lock protocol is critical -- look for mismatches but understand some code intentionally holds pins across operations.

5. **Critical sections**: `START_CRIT_SECTION()` / `END_CRIT_SECTION()`.
   Between these, any ERROR becomes PANIC.
   WAL logging happens inside critical sections.

6. **LWLock vs heavyweight locks**: LWLocks are lightweight, short-duration.
   Regular (heavyweight) locks support deadlock detection.
   Different mechanisms with different semantics.

7. **Catalog update patterns**: System catalog changes follow specific patterns with `CatalogTupleInsert` / `CatalogTupleUpdate` / `CatalogTupleDelete`.

8. **GUC (Grand Unified Configuration)**: Configuration variables.
   New GUCs need correct types, bounds, contexts, and flags.

9. **WAL (Write-Ahead Logging)**: Data modifications must be WAL-logged for crash recovery.
   WAL record contents must match actual page modifications.

10. **1-based indexing**: PostgreSQL uses 1-based for attribute numbers, parameter positions.
    Arrays are 0-based.
    Mixing these up is a common bug source.

11. **StringInfo**: String buffer API -- `initStringInfo`, `appendStringInfo`, `appendStringInfoChar`.
    Don't flag manual string handling when StringInfo is the convention.

12. **List API**: PostgreSQL's linked list implementation using `List *`, `lappend()`, `foreach()`.
    Not a C standard library list.

13. **ResourceOwner**: Tracks resources (buffer pins, catcache refs, etc.) owned by a transaction or subtransaction.
    Resources are auto-released on transaction abort.

<!-- project-specific:end -->

---

## Severity Definitions

- **BUG** -- Almost certainly a bug.
  Wrong behavior, crash, data corruption.
- **LIKELY_BUG** -- Probably a bug but could be intentional in context not visible in the diff.
- **SUSPICIOUS** -- Looks wrong but might be correct; needs human review.
- **RISKY** -- Not wrong now but fragile, likely to cause bugs during future maintenance.
- **NITPICK** -- Correct observation but below the posting bar: style, comment wording, code organization, speculative coverage gaps.
  Kept for the record, not recommended for posting.
- **TYPO** -- User-visible typo in error messages, identifiers, option or setting names, documentation strings shown to users.

Every `**Severity:**` line in every output file must contain exactly one of these six values and nothing else -- no parenthetical qualifiers, no arrows, no invented labels (MINOR, LOW, etc.).
Reclassification notes belong in the finding body, never on the severity line.

---

## Citation Requirements

Every finding MUST include citations:

**When referring to the patch under review:**
- Format: `patch: path/to/file.c:123` or `patch: path/to/file.c:123-145` for ranges
- Quote the relevant code snippet

**When referring to existing project code (for comparison/examples):**
- Format: `src: path/to/file.c:123`
- Explain why this is the authoritative example to follow

**When referring to PR discussion:**
- Reference the comment author and approximate date
- Quote the relevant point

For each finding:
1. Cite the specific location in the patch
2. Explain why it is a problem
3. Cite existing project code or documentation demonstrating the correct approach
4. Suggest a specific fix

---

## Phase 1: Overview & Context -> `00-overview.md`

1. Read all patch files from the `patches/` subdirectory to understand what the patch does
2. Read `discussion.txt` -- this may be a VERY long file for long-running PRs.
   Read it in this order:
   - FIRST: Read the END of the file (the most recent messages) -- these are the most relevant
   - THEN: Read the beginning for historical context
   - For long discussions (>500 lines), use the Read tool with offset/limit to read in chunks, starting from the end
   - **CRITICAL**: Recent discussion (last 6-12 months) is MORE important than old discussion.
     If you must prioritize due to length, prioritize recent messages.
     Do NOT produce a summary that only covers old messages.
3. Read build/test status from the build status check
4. If a previous version directory exists, read its `05-summary.md`
5. Analyze the diff in the review worktree (read `<base_branch>` from `metadata.json` (the PR's base branch)): run `cd psp/review/$ARGUMENTS && git log --oneline <base_branch>..HEAD` and `git diff <base_branch>...HEAD --stat` to understand the scope
6. Classify the review complexity.
   Criteria (guidance, not a formula): diff size, number of subsystems touched, new abstractions or on-disk/protocol changes, controversy in the discussion.
   Also note whether this is the first reviewed version (no previous `v*` findings directory exists).

Write `$OUTDIR/00-overview.md`:

```markdown
# Patch Overview: $ARGUMENTS v{version}

## What This Patch Does
[Detailed description: what problem it solves, how it works, what subsystems
it touches, key design decisions made by the author.
Focus on the WHAT and WHY, not just the HOW.]

## Overall Vision & Architecture
[What is the high-level vision? How does the system behave differently after
this patch? What new capabilities or behaviors does it enable?

Then: how is this implemented -- what subsystems are modified, what new
abstractions are introduced, how data flows through the changed code.

Do NOT just list "commit 1 does X, commit 2 does Y" -- describe the
cohesive architectural picture that the patch creates.]

## PR Discussion Summary

### Current Status (most recent messages)
[What is the current state of this PR in the PR discussion?
Latest review feedback, author responses, maintainer comments.
Cover at minimum the last 6 months of discussion.]

### Discussion History
[Chronological summary of the full PR discussion:
- Who participated and their roles (maintainer, reviewer, author, etc.)
- What concerns were raised and by whom
- What was agreed upon
- What remains contested or unresolved
- Key technical points and decisions
- Review history across versions if applicable
- How the patch evolved over time]

## Build & Test Status
[Results from status.yaml -- did it build cleanly? Any test failures?
If tests failed, summarize what failed and why]

## Changes From Previous Version
[If applicable: what changed from the previous review version,
which concerns from our previous review were addressed,
which PR discussion concerns were addressed]

## Review Complexity

**Classification:** TRIVIAL | MODERATE | COMPLEX
**First reviewed version:** yes | no

[One-paragraph justification referencing the criteria: diff size, subsystems
touched, new abstractions or on-disk/protocol changes, discussion controversy.]
```

Commit: `git add $OUTDIR/ && git commit -m "review($ARGUMENTS): add patch overview"`

---

## Phase 2: Design & Approach Review -> `01-design-review.md`

With the full context from Phase 1, evaluate the patch's overall design and approach.
Use subagents to read relevant existing project code in `master/` to understand the current architecture in affected areas.

Scale this phase to the complexity classification from Phase 1:

- **TRIVIAL**: write a short design note instead of the full template: Problem Assessment (1-2 sentences), Approach Evaluation (one paragraph -- "there is only one reasonable fix" is an acceptable conclusion when true), and Design Concerns.
  Omit the other sections.
- **MODERATE**: use the full template below.
- **COMPLEX and first reviewed version**: before writing the review, run an alternatives exploration.
  Dispatch 2-3 parallel subagents -- one per applicable angle (drop an angle only if it clearly does not apply):
  1. narrower scope -- could a subset of this feature solve the core problem?
  2. different layer or mechanism -- could the same goal be reached in another subsystem or with a different primitive?
  3. reuse -- does existing infrastructure already provide most of this?

  Each subagent prompt must include: what the patch does (from Phase 1), its assigned angle, and this task: "Sketch a concrete alternative design from your angle.
  Read the relevant existing code in `master/` to ground it.
  Return: the sketch, its feasibility, and its trade-offs versus the patch's approach.
  Be willing to conclude the patch's approach is better -- say so and why."

  Write the results as an `### Alternatives Considered` subsection under Approach Evaluation, comparing each alternative against the patch's approach, and flag any design questions worth raising in the PR discussion.
- **COMPLEX, later rounds**: carry the previous version's design review forward and focus on what changed -- tag each item as carried-over or new.

The fenced template below shows the full MODERATE/COMPLEX form.
For TRIVIAL patches, emit only the three-section short note described above -- do not fill in the omitted sections.

Write `$OUTDIR/01-design-review.md`:

```markdown
# Design Review: $ARGUMENTS v{version}

## Problem Assessment
[Is the problem this patch solves real and worth solving?
Is it well-defined? Is there consensus that it needs solving?]

## High-Level Vision
[What is the overall vision of this change? Not "what commits does it contain"
but: what is the end-state this patch creates? How does the system behave
differently after this patch? What new capabilities does it enable?
What is the mental model the author is building?]

## Approach Evaluation
[Is this the right approach to the problem?
What are the alternatives the author could have taken?
What trade-offs does this approach make?
Why might the author have chosen this approach over alternatives?
Could the same goal be achieved with a simpler or different design?]

## Architectural Fit
[Does this fit well with the project's existing architecture?
Does it follow established patterns in the codebase?
Does it introduce new abstractions -- are they justified?
Does it modify existing abstractions -- is this appropriate?
How does it interact with related subsystems?]

## Scope Assessment
[Is the change minimal and focused, or does it try to do too much?
Are there missing pieces that should be included?]

## Design Concerns
[Any fundamental issues with the design itself, independent of implementation quality.
These are issues that can't be fixed by editing code -- they require rethinking the approach.]
```

Commit: `git add $OUTDIR/ && git commit -m "review($ARGUMENTS): add design review"`

---

## Phase 3: Deep Code Review -> `02-code-review.md`

Perform a thorough, line-by-line review of the entire patch.
This is the most detailed phase.

Use subagents to:
- Find similar patterns in the project's codebase (in `master/`) to compare against
- Look up how similar problems are solved elsewhere in the code
- Verify coding conventions against existing examples
- Read header files and related source files for context on data structures and calling conventions

Review the patch against ALL of these criteria:

<!-- project-specific:start -->
- **Logic correctness** -- does the code actually do what the patch claims?
- **Memory safety** -- proper palloc/pfree, memory context usage, no leaks in error paths (accounting for PG's memory context auto-cleanup)
- **Locking** -- correct lock types, lock ordering (deadlock prevention), held across appropriate scope
- **Error handling** -- all error paths clean up properly, no resource leaks, correct ereport usage
- **Signal/interrupt safety** -- CHECK_FOR_INTERRUPTS in long loops, async-signal-safe where required
- **Security** -- no injection vectors, proper privilege checks, correct ACL enforcement
- **Concurrency** -- race conditions, visibility of shared state, correct use of memory barriers
- **PostgreSQL conventions** -- coding style, error message format (primary/detail/hint, appropriate ERRCODE), memory context usage, API usage (StringInfo, List, etc.)
- **Performance** -- unnecessary allocations, copies, or repeated work in hot paths
- **Completeness** -- regression tests included and sufficient, documentation updates, catalog upgrade path if needed
<!-- project-specific:end -->

### What NOT to flag

Do not write findings for:

- Comment-wording suggestions on text that is otherwise accurate ("comment could mention X"), especially wording already settled in the discussion
- Code-organization or placement preferences (function order, file layout, header sorting)
- Deliberate trade-offs the patch, commit message, or discussion already explains
- "Correct, noted for completeness" observations -- if the code is fine, there is no finding
- Test-coverage gaps that do not name a specific failure (see below)

A clean patch yielding few or zero findings is the expected outcome, not a failure.
Do not manufacture findings to fill the report.

**Test-coverage findings:** a missing-test finding must name the specific failure or regression the missing test would catch -- ideally you write and run that test during validation.
A coverage observation that names a concrete but unverified failure may be recorded at NITPICK severity; one that names no specific failure is omitted entirely.

"What NOT to flag" takes precedence over NITPICK: if an observation matches the list above, omit it entirely -- do not record it as a NITPICK finding.
NITPICK is for observations that clear this bar but still fall below the posting bar.

Write `$OUTDIR/02-code-review.md`:

```markdown
# Code Review: $ARGUMENTS v{version}

## Review Scope
[Files reviewed, total lines changed, approach taken]

## Findings

### Finding: [short descriptive title]

**Severity:** BUG | LIKELY_BUG | SUSPICIOUS | RISKY | NITPICK | TYPO
**Location:** `patch: path/to/file.c:123-145`

**Description:**
[What the issue is, why it matters]

**Evidence:**
[Code snippets from the patch, references to master code showing correct patterns]
[Use `src: path/to/file.c:123` for existing project code citations]

**Suggested Fix:**
[Specific code change or approach to fix the issue]

[... repeat for each finding ...]
```

Commit: `git add $OUTDIR/ && git commit -m "review($ARGUMENTS): add code review findings"`

---

## Phase 4: Finding Validation -> `03-review-validated.md`

This phase validates each non-trivial finding using parallel subagents.

### Step 1: Categorize Findings

Read `02-code-review.md` and separate findings into:
- **Trivial** (skip validation): TYPO or NITPICK severity, or findings that are self-evidently correct (obvious null deref with clear evidence, straightforward off-by-one with line numbers)
- **Non-trivial** (must validate): Everything else

### Step 2: Dispatch Parallel Validation Subagents

For each non-trivial finding, dispatch a validation subagent using the Agent tool.
Launch all validators in parallel -- they are fully independent.

**IMPORTANT**: Each subagent prompt must contain the FULL finding text.
Do not make subagents read files -- paste the finding directly into the prompt.

Use this prompt template for each validation subagent:

---

**Validation Subagent Prompt:**

```
You are validating a specific finding from a psp patch review.
Working directory: the workspace root

## Project Context

[Include the full review-context section AND the full Severity Definitions section (including the exact-enum rule) from above]

## The Finding To Validate

[PASTE THE FULL FINDING TEXT HERE -- title, severity, location, description, evidence, suggested fix]

## Your Task

Deeply validate whether this finding is real and correctly assessed.

### 1. Read the Code

- Read the relevant patch code in `psp/review/$ARGUMENTS/`
- Read the corresponding code in `master/` for comparison
- Read surrounding context: callers, callees, header files, related functions

### 2. Trace the Code Path

- Build a concrete call stack showing how the problematic code is reached
- Identify ALL callers of the affected function(s)
- Determine under what conditions the problematic path is taken

### 3. Construct a Concrete Scenario

- Describe a SPECIFIC sequence of commands or operations that would trigger this issue
- Be precise -- don't just say "under concurrent access" or "with certain inputs"
- Describe the exact interleaving for race conditions, the exact input values for logic errors

### 4. Write a Test Case (if possible)

<!-- project-specific:start -->
- **Preferred**: SQL script -- standalone, runnable against the patched PostgreSQL install
- **Alternative**: TAP test -- only if the scenario requires server restart, crash recovery, replication, etc.
- Do NOT write C code or custom extensions unless the patch itself is about C/extension API
<!-- project-specific:end -->
- If the issue genuinely cannot be tested (internal-only code path, requires specific timing), explain clearly WHY it can't be tested

<!-- project-specific:start -->
If you need a running PostgreSQL server:
- Use the built install at: `psp/builds/$ARGUMENTS/<config>/install/`
- Use the install dir from the build `status.yaml`.
- Create a temp data directory: `DATADIR=$(mktemp -d /tmp/pg_validate_XXXXXX)`
- Initialize: `psp/builds/$ARGUMENTS/<config>/install/bin/initdb -D $DATADIR`
- Start with Unix sockets ONLY: `psp/builds/$ARGUMENTS/<config>/install/bin/pg_ctl start -D $DATADIR -o "-k $DATADIR -c listen_addresses=''"`
- Connect: `psp/builds/$ARGUMENTS/<config>/install/bin/psql -h $DATADIR postgres`
- You may iterate: run your test, fix it, rerun until it works or you conclude it can't demonstrate the issue
- Clean up when done: `psp/builds/$ARGUMENTS/<config>/install/bin/pg_ctl stop -D $DATADIR && rm -rf $DATADIR`
<!-- project-specific:end -->

### 5. Render a Verdict

- **CONFIRMED** -- The finding is real and correctly assessed. Provide evidence.
- **CONFIRMED (severity changed to X)** -- The finding is real but should be reclassified.
- **DOWNGRADED to X** -- The finding has merit but is less severe than assessed.
- **WITHDRAWN** -- The finding is incorrect. The code is actually fine. Explain why.

## Output Format

Return your validation in this EXACT format:

### Validation: [finding title]

**Verdict:** [your verdict]
**Original Severity:** [from finding]
**Validated Severity:** [your assessment]

**Analysis:**
[Your detailed reasoning -- call stacks, code traces, scenario description]

**Test Case:**
- File: `[filename].<ext>` matching the test-case kind above (or "None -- [reason]")
- Result: [what happened when you ran it, or N/A if not runnable]

[If a test file was written, include its FULL content]

**Conclusion:**
[One paragraph summary of why this verdict]
```

---

### Step 3: Collect Results and Write Validated Findings

After all validation subagents complete:

1. Collect all validation results
2. For WITHDRAWN findings: note them briefly at the end (title + reason withdrawn)
3. For CONFIRMED and DOWNGRADED findings: update the finding with validation evidence
4. Save any test files to `$OUTDIR/tests/`
5. Classify post-worthiness for every surviving finding -- Confirmed, Downgraded, and the Trivial bucket that skipped validation (this is where low-value findings currently escape review); Withdrawn findings are not classified:
   - **POST** -- worth posting.
     The bar: would the reviewer post this to the PR discussion?
   - **FYI** -- kept for the record, not recommended for posting.
   Defaults: TYPO -> POST; NITPICK -> FYI.
   Judge all other severities individually against the bar.

Write `$OUTDIR/03-review-validated.md`:

```markdown
# Validated Findings: $ARGUMENTS v{version}

## Validation Summary
- Findings validated: N
- Confirmed: N (unchanged: N, severity changed: N)
- Downgraded: N
- Withdrawn: N
- Trivial (skipped validation): N
- Recommended to post (POST): N
- FYI (not recommended): N

## Confirmed Findings

### Finding: [title]

**Severity:** [validated severity]
**Post-worthiness:** POST | FYI -- [one-line justification]
**Location:** `patch: path/to/file.c:123-145`
**Found by:** [agents]

**Description:**
[Original description]

**Evidence:**
[Original + validation evidence]

**Validation:**
- Verdict: CONFIRMED
- [Detailed reasoning from validator]
- Test: `tests/[filename]` (if written)

**Suggested Fix:**
[Updated fix suggestion if the validation refined it]

[... repeat for each confirmed finding ...]

## Trivial Findings (validation skipped)

### Finding: [title]

**Severity:** [severity]
**Post-worthiness:** POST | FYI -- [one-line justification]
**Location:** `patch: path/to/file.c:123`
**Found by:** [agents]

[Brief description]

[... repeat for each trivial finding ...]

## Downgraded Findings

[Same format but with explanation of why severity was reduced]

## Withdrawn Findings

[One item per finding: `- **[title]** (Found by: [agents]): [one-line reason why it was withdrawn]`]
```

`**Found by:**` names every agent that reported the finding, lowercase and comma-separated: the agent in the prompt header's `Agent:` line for findings from your own code review, and each discovery pass (its subdirectory name, e.g. `codex`) whose code review has it. A finding in both lists both. Without an `Agent:` line (a hand run) write `claude`.
The runner builds the per-agent counts in `findings.json` from these lines.

Commit: `git add $OUTDIR/ && git commit -m "review($ARGUMENTS): add validated findings"`

---

## Phase 5: PR Discussion Cross-Reference -> `04-pr-discussion-status.md`

1. Read `03-review-validated.md` (validated findings)
2. Read `discussion.txt` (the full PR discussion) -- read the ENTIRE file
3. For each validated finding, determine its relationship to the PR discussion

Status categories:
- **NEW** -- Not mentioned or discussed in the PR discussion.
  These are our unique contributions.
- **KNOWN** -- Mentioned or raised by someone in the PR discussion.
- **FIXED** -- Was raised in the PR discussion and has been addressed in this version or confirmed fixed by the author.
- **UNDER_DISCUSSION** -- Actively being debated in the PR discussion, no resolution yet.

Write `$OUTDIR/04-pr-discussion-status.md`:

```markdown
# PR Discussion Cross-Reference: $ARGUMENTS v{version}

## Summary
- Total validated findings: N
- New (not in PR discussion): N
- Known (already discussed): N
- Fixed: N
- Under discussion: N

## New Findings (not in PR discussion)

These are findings from our review that have not been raised in the PR
discussion. These are the most valuable for PR feedback.

### Finding: [title]
**Severity:** X
**Location:** `patch: ...`
[Brief description -- enough to understand the issue without reading the full finding]

[... repeat ...]

## Known Issues (already discussed)

### Finding: [title]
**Severity:** X
**Raised by:** [who mentioned it in the PR discussion]
**Discussion status:** [what happened -- acknowledged? disputed? partially addressed?]
[Brief description]

[... repeat ...]

## Fixed Issues

### Finding: [title]
**Originally raised by:** [who]
**How it was fixed:** [brief description]

[... repeat ...]

## Under Discussion

### Finding: [title]
**Severity:** X
**Participants:** [who is discussing it]
**Current state:** [summary of the debate]

[... repeat ...]
```

Commit: `git add $OUTDIR/ && git commit -m "review($ARGUMENTS): add PR discussion cross-reference"`

---

## Phase 6: Final Summary -> `05-summary.md`

Read all previous phase outputs (00 through 04) and produce the final summary.

Write `$OUTDIR/05-summary.md`:

```markdown
# Review Summary: $ARGUMENTS v{version}

## Executive Summary

[2-3 paragraph overall assessment:
- What the patch does and its significance
- Overall code quality and readiness for commit
- Key concerns that should block or require attention
- Overall recommendation (ready, needs work, needs rethink)]

## Key Findings

[For COMPLEX patches, place the "### Design Concerns" subsection first, before "### New Findings".]

### New Findings (not yet discussed in PR discussion)

These are our unique contributions -- prioritize these for PR feedback.

1. **[SEVERITY] [POST|FYI] [title]** -- [one-line description]
   Location: `patch: path/to/file.c:123`
   [2-3 sentence explanation of why this matters]

[... numbered list, ordered by severity ...]

### Known Issues (with our validation status)

[Findings already discussed in the PR discussion, with our independent validation.
Note where our assessment agrees or disagrees with the PR discussion.]

1. **[SEVERITY] [POST|FYI] [title]** -- raised by [who], our verdict: [CONFIRMED/DOWNGRADED/TRIVIAL]
   [1-2 sentence update]

### Design Concerns

[High-level design issues from 01-design-review.md, if any.
These are separate from code-level findings.]

## Test Cases Written

| File | Tests | Description |
|------|-------|-------------|
| `tests/[name]` | [what it tests] | [brief description] |

## Withdrawn Findings

[Findings that seemed like issues but were withdrawn after deep validation.
Brief list -- useful to show we were thorough but honest.]

## Recommendations for PR Response

[Suggested points to raise in the PR discussion, organized by importance.
Phrase as "our review identified" or "we found" -- these are the reviewer's findings.

Focus on:
1. NEW findings that the PR discussion hasn't seen yet
2. Independent confirmation or refutation of KNOWN issues
3. Design-level feedback if applicable
4. Test cases that demonstrate issues

Include ONLY findings classified POST. FYI findings must not appear here.]

## FYI Findings (not recommended for posting)

[One line per FYI finding: severity, title, location. Omit the section if empty.]

## Statistics
- Total initial findings: N
- Confirmed after validation: N
- Withdrawn after validation: N
- Trivial (skipped validation): N
- New (not in PR discussion): N
- With test cases: N
- Recommended to post (POST): N
- FYI: N
```

Every finding the summary names (numbered items, `### N.` points) carries its `Found by` from `03-review-validated.md`: a `**Found by:** <agents>` line under a heading, or `(Found by: <agents>)` at the end of a list item's first line.

Write `$OUTDIR/findings.json` with counts of the surviving findings in `03-review-validated.md` (Confirmed, Downgraded and Trivial; Withdrawn findings only go to `withdrawn`), by validated severity, and by post-worthiness:

```json
{
  "severity": {"BUG": 0, "LIKELY_BUG": 0, "SUSPICIOUS": 0, "RISKY": 0, "NITPICK": 0, "TYPO": 0},
  "post": 0,
  "fyi": 0,
  "withdrawn": 0
}
```

Every key must be present with an integer value, 0 when there is nothing to count.
The counts must match the Statistics section above.
Do not add `findings` or `credits` keys: the runner adds them from `03-review-validated.md`.

Refresh the committed metadata so the title reflects the overview: `../bin/findings-metadata --project psp/project.yaml $ARGUMENTS`

Commit: `git add $OUTDIR/ && git commit -m "review($ARGUMENTS): add review summary -- review complete"`

---

## Completion

After all phases are done, print this summary:

```
Review complete for $ARGUMENTS v{version}

Output files:
  $OUTDIR/00-overview.md
  $OUTDIR/01-design-review.md
  $OUTDIR/02-code-review.md
  $OUTDIR/03-review-validated.md
  $OUTDIR/04-pr-discussion-status.md
  $OUTDIR/05-summary.md
  $OUTDIR/tests/
  $OUTDIR/discussion.txt
  $OUTDIR/patches/

Start with 05-summary.md for the high-level view, or ask about any specific finding.
```
