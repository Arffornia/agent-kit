---
name: review
description: "Risk-routed code review of an Arffornia change by independent subagents: parallel finders, one verifier for all candidates, only confirmed findings, severity-ranked, counts first. High-risk changes are reviewed at the end of the task (the Stop hook asks for it, with a stamp per tree); everything else in one batch review of main, before a release or when the owner asks. Use for both, and whenever someone asks to review, look over, check or sanity-check a PR, a diff, a branch or their changes, even casually; also when the arffornia:reviewer agent runs."
argument-hint: "[batch | pr-number | base..head | path]"
---

# Review a change

Target: `$ARGUMENTS`. Empty means **in-session mode**: the current branch and work tree, the
mode the Stop hook asks for at the end of a high-risk task. `batch` means the batch review of `main`.
A PR number, range or path means PR mode.
Every command below works on the repo of the current directory. In a session started outside
the repo (the multi-repo root), or in a subagent whose shell does not keep its `cd`, prefix each
one with `cd <repo> &&`, and tell finders and verifiers the repo path.

This follows how Anthropic's Code Review works: several finders look in parallel, an
independent verifier checks the candidates against the code, only confirmed findings are
reported, deduplicated and ranked by severity, and the review never approves. Depth comes from
the risk of the change, not its size. Sources: [references/sources.md](references/sources.md).

**When.** The owner accepts a high error budget while nothing is in production (2026-12-28): not
every PR has to be perfect, and later bugs are found and fixed together.
- **High risk** (a `risk.yml` rule that is `deep` or `security: true`): one round before hand-back.
- **Everything else**: no review of its own. It waits for the batch review: `main` since the last
  batch, before a release or when the owner asks.

**Budget.** At most 4 review agents per change or batch, verifier included, and one round.

**Independence rule.** You (the session that runs this skill) may have written the code. You
do not judge it: finders and verifiers are fresh subagents that never saw the conversation, and
you only merge their verdicts by the rules below. Do not drop a confirmed finding because you
disagree; label it `wrong` with your reason after the report.

## 1. Scope

In-session mode (the default). `review_needed=batch`: stop here, the change waits for the batch,
unless the user asked for this review.
```bash
S="${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh"
bash "$S" status          # review_needed=now|batch|no, mode=full|delta, base, round r of max_rounds, batch_*
bash "$S" diff --stat     # what will be reviewed (untracked files included)
```
`mode=delta` (round ≥ 2): review only `bash "$S" diff` (what changed since the last review),
plus any earlier finding whose lines changed. `round` already at `max_rounds`: do not review
again; say so in your report.

Batch mode: `git fetch`, then `status` prints `batch_range=<from>..<to>` (what no batch review covers
yet), `batch_commits` and `batch_code_lines`. The diff is `git diff <batch_range>`; leave generated files and
lockfiles out. `batch_last=never`: the range starts at the last tag, or holds the whole history; then
ask the owner where to start, or take the last release. A range too big for two finders: give each one
half of the directories, and list what was only skimmed under "Not checked".

Stacked branch (its parent is another open PR): run `bash "$S" base origin/<parent>` first, so only
its own change is counted. Commits merged from the base since the last review are left out already.

Review forbidden by your brief, or given to the orchestrator: do not run this skill. Run
`bash "$S" defer --reason "<the rule, quoted>"` once and stop. `status` then prints `deferred=…` and
`reviewed=no`. The orchestrator reviews from inside that worktree and records the stamp, which ends
the deferral. Never record a stamp for a review that did not take place.

PR mode: `gh api repos/Arffornia/<repo>/pulls/<n> --jq '.title, .body, .html_url, .head.sha, .base.ref'`
and `gh pr diff <n>`. Skip when the PR is closed or merged, or only generated files changed.

Rules for every mode: the linked issue's acceptance criteria, `REVIEW.md` and `risk.yml` from
the **base** branch (`git show <base>:REVIEW.md`), never the change's own copy, and the
`AGENTS.md` / `.claude/rules/*.md` that apply to the changed paths. No `REVIEW.md`: use the
defaults here and say so.

## 2. Route by risk

```bash
python3 ${CLAUDE_SKILL_DIR}/scripts/risk.py --base <base>     # PR mode
python3 ${CLAUDE_SKILL_DIR}/scripts/risk.py $( { git diff --name-only <base>; git ls-files -o --exclude-standard; } | sort -u )   # in-session
```
It prints the level per file, the overall level and the plan. Raise the level when the diff
touches something the globs miss (a new packet handler in an odd path, a workflow that uses a
secret); state the level and why in one line.

| What | Finders (`arffornia:review-finder`, parallel) | Verifier (`arffornia:review-verifier`) |
|---|---|---|
| high or `security: true` | at most 3: correctness, security, rules + tests | 1 for all candidates, with `model: opus` |
| batch, whatever its paths | 2: correctness with the security brief, rules + tests | 1 for all candidates |
| medium, review asked for by the user | 2: correctness, rules + tests | 1 for all candidates |
| low, review asked for by the user | 1 combined lens | 1 for all candidates |

Never one verifier per finding. The `arffornia:security-reviewer` agent may take the place of the
security finder, never come on top of it.

## 3. Find (parallel, one message)

Launch every finder in **one** message and in the **foreground** (`run_in_background: false`):
a background subagent can let the turn, and a headless `claude -p` run, end before verification.
Each is an `arffornia:review-finder` subagent given only:
its lens brief from [references/pipeline.md](references/pipeline.md), the diff command (in-session:
`bash "$S" diff`), the base ref, the acceptance criteria, the rule file paths and the risk line.
Tell each: "Tools work; do not probe them. Report only; never edit, commit or push." When
subagents cannot be spawned, run the briefs yourself one after another, then verify in a
separate pass that starts from each claim, and say "sequential fallback" in the report.

## 4. Verify (independent, one call)

Give **all** candidates, numbered, to **one** `arffornia:review-verifier` in a single call, in the
foreground: for each the claim, the cited location and how to confirm, plus the change's intent,
nothing else. Merge obvious duplicates first. No candidate: no verifier. Keep `confirmed` only. An `unsure` that matters
becomes a QUESTION, never a finding. Drop the classes in
[references/false-positives.md](references/false-positives.md).

## 5. Rank, dedupe, report

Merge duplicates (same root cause = one finding, every location listed). Severity from
[references/severity.md](references/severity.md) (the verifier's).
Number findings `F1, F2, …` in this exact shape, counts first:

```
Findings: <N> (blocking <b>, major <m>, minor <k>, pre-existing <p>) · risk: <level> · confirmed <v>/<c> candidates · round <r>/<max>
Target: <branch @ short sha + "uncommitted" | PR URL> - <title>

BLOCKING
F1. <path:line, or blob URL with full SHA #Lx-Ly> - <what is wrong>. Evidence: <quote or command + output>. Fix: <concrete change>.
MAJOR / MINOR (max 3 style) / PRE-EXISTING
...
QUESTIONS
- <unsure items and what you could not verify>
Not checked: <what this review did not cover>
Verdict: ready | fix first | comment
```

## 6. Record (in-session mode)

Write the findings to a temp JSON file and stamp the tree you reviewed, **before** any fix:
```bash
cat > "${TMPDIR:-/tmp}/review-findings.json" <<'EOF'
[{"id":"F1","severity":"blocking","lens":"correctness","path":"src/x.ts:42","title":"one line"}]
EOF
bash "$S" record --level <level> --counts "<the Findings: line>" --findings "${TMPDIR:-/tmp}/review-findings.json"
```

Batch mode: `bash "$S" batch-done <to> --counts "<the Findings: line>"` with the `<to>` of the range you
reviewed, not today's `main`. Then fix the confirmed blocking and major findings together, in one
branch, each with a test that fails without the fix.

## 7. Act, then label every finding

Fix confirmed blocking and major findings (minor at your judgment), then `make check`. Label
each finding once you know what it was; labels feed `evals/` through the PR body:
```bash
bash "$S" label F1 fixed|wrong|intended|noise "<one line why>"
```
`wrong` = the finding is false; `intended` = true but deliberate; `noise` = true but not worth
saying. A label applies to that id in the latest round (the PR summary shows `R2.F1`). Fixes are not reviewed again: the batch covers them, and the PR block says the tree changed since its review.
A finding labelled `wrong` or `noise` twice for the same reason is harness feedback: record it
with `/arffornia:harness-feedback`.

In PR mode you never approve, push or merge; post comments only when the user asks.

## Convergence

- Never re-raise a finding the author refuted with evidence or Brian dismissed; if you still
  disagree, one QUESTION line with the new evidence.
- One round. A second one only when the user asks for it.
- Zero findings is a valid result: `Findings: 0`, plus what was checked.

Report links and grouping: [references/reporting.md](references/reporting.md).
