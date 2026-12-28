# The Arffornia agent harness

"The harness makes the quality, not the model." This page explains how agent-kit v2 is put
together, why each layer exists, and when a rule moves from one layer to another. The skills
and subagents are listed in [SKILLS.md](../SKILLS.md), model choices per role in
[MODELS.md](MODELS.md), machine setup (macOS, Linux, nix) in [SETUP.md](SETUP.md). Install and
adoption steps are in the [README](../README.md).

## Goals

An agent working in an Arffornia repo should:

1. **Start already knowing** the repo state, what to do next and how to verify it. No searching
   for commands. This is the job of the SessionStart card, AGENTS.md and `scripts/init`.
2. **Be unable to break the rules that matter**: no force-push, no push to `main`, no hand-edited
   lockfiles, no secrets read into the conversation. This is the job of the deny rules, the
   sandbox and the PreToolUse guard.
3. **Prove its work before a human sees it**: `make check` gates the end of every turn, and a
   high-risk change gets an independent multi-agent review **inside the agent's own session**
   before it is handed back. Everything else is reviewed by batch on `main`. CI runs only deterministic checks; there is no AI review in CI and
   no Anthropic key or OAuth token in GitHub.
4. **Leave the repo in a state the next session can pick up**: PROGRESS.md and exec plans, kept
   current by hooks.
5. **Get better every week**: every correction, repeated guard block or misfiring skill becomes
   a `harness-feedback` issue with a proposed patch, and a weekly run turns them into one PR.

## Layers

```mermaid
flowchart TB
  subgraph Guides["Guides (feedforward: before the agent acts)"]
    C["1. Context<br/>AGENTS.md map · .claude/rules/ by path · GOLDEN_PRINCIPLES.md<br/>SessionStart repo-state card · #issue injection"]
    S["2. Skills<br/>work-ticket · review · publish · harness-feedback · …<br/>(progressive disclosure: loaded when relevant)"]
    A["3. Subagents<br/>review-finder · review-verifier · test-writer · verifier … (independent judges)"]
  end
  subgraph Sensors["Sensors (feedback: after the agent acts)"]
    H["4. Hooks<br/>PreToolUse guard · PostToolUse fmt+lint, touched repos · Stop / SubagentStop: make check gate, then review gate<br/>PreCompact / SessionEnd handoff · correction hints"]
    CI["5. CI (deterministic only)<br/>make check · architecture guards · gitleaks · ADR lint · mutation nightly"]
  end
  subgraph Entropy["Entropy control and measurement"]
    AU["6. Scheduled automations (Claude Code scheduled tasks on Brian's account)<br/>doc gardening · deps · audits · harness-feedback → PR · review-feedback → evals"]
    EV["7. Evals and metrics<br/>evals/ cases · review labels · QUALITY_SCORE.md"]
  end
  C --> S --> A --> H --> CI --> AU --> EV
  EV -.->|a failure becomes a rule, a check or an eval case| C
  H -.->|friction → harness-feedback issue| AU
```

| # | Layer | Lives in | What it does |
|---|---|---|---|
| 1 | Context | `templates/AGENTS.md.template`, `templates/.claude/rules/`, `templates/GOLDEN_PRINCIPLES.md`, `SessionStart` + `UserPromptSubmit` hooks | A ≤100-line map of the repo; path-scoped conventions that load only when a matching file is touched; a repo-state card at start; issue title, labels and acceptance criteria injected when a prompt says `#12` |
| 2 | Skills | `plugins/arffornia/skills/` | Repeatable workflows written once, loaded on demand, portable to Codex via `.agents/skills` |
| 3 | Subagents | `plugins/arffornia/agents/` | Independent review, verification and test writing; the builder never grades its own work |
| 4 | Hooks | `plugins/arffornia/hooks/hooks.json`, `plugins/arffornia/scripts/` | Deterministic sensors in the loop (see below) |
| 5 | CI | `templates/ci/`, `templates/guards/` | The same `make check` plus checks too slow or too global for a hook. No model, no secret |
| 6 | Automations | `automations/` | Scheduled agents that fight entropy, each with a "lethal trifecta" card |
| 7 | Evals and metrics | `evals/`, `templates/QUALITY_SCORE.md` | Every wrong or missed review finding becomes a case; quality grades per area |

State that crosses sessions lives in the repo, not in the conversation: `PROGRESS.md`
(`templates/PROGRESS.md`) and `docs/exec-plans/{active,completed}/` (`templates/docs/exec-plans/TEMPLATE.md`).

## The hooks

All hooks ship with the plugin, so a repo gets them by enabling `arffornia@agent-kit`; its
`.claude/settings.json` stays small. Each script is portable bash (macOS bash 3.2 and Linux),
does nothing quietly when a tool (`git`, `jq`, `gh`, `make`) is missing or when it runs
outside a git repo, and keeps its state in `.git/claude-harness/` (never in the work tree,
except PROGRESS.md); the only exception is the per-session state under
`${XDG_STATE_HOME:-~/.local/state}/arffornia-harness/` (touched repos, subagent call counts, the infra grant).

| Event | Script | Behaviour | Budget |
|---|---|---|---|
| `SessionStart` (startup, resume, clear, compact) | `session-start.sh` | Repo-state card as `additionalContext`: branch, ahead/behind, dirty files, last 5 commits, PR for the branch and its check runs, the newest active exec plan or PROGRESS.md "Now" plus the latest automatic handoff, top 3 open `agent-ready` issues by `priority:` label, verify commands parsed from the Makefile. Capped at 40 lines. GitHub data is cached 10 min and refreshed in the background | ~0.3 s warm, ~2 s on first run |
| `UserPromptSubmit` | `issue-context.sh` | For `#12`, `Repo#12` or `Owner/Repo#12` (max 3): title, state, labels, milestone and the "Acceptance criteria" section, cached 30 min. Issue text is marked as data | < 0.1 s cached |
| `UserPromptSubmit` | `prompt-signals.sh` | When the prompt looks like a correction of how the agent works (English or French: "no, I said…", "non, je t'ai dit…"), adds one line: address it, then record the lesson with `harness-feedback` if the harness should have prevented it | < 0.05 s |
| `UserPromptExpansion` (`/arffornia:autorise-infra`) | `owner-grant.sh` | The owner allows `gh pr merge` on infra for this session, 1 to 12 hours (`3h`), or takes it back (`stop`, or the prompt `retire infra`). What it protects against and what it does not: [GUARDS.md](GUARDS.md#the-infra-merge-grant) | < 0.05 s |
| `PreToolUse` (Bash, Edit, Write, NotebookEdit, Read) | `guard.sh` | Blocks force-push, push to `main`/`master` (explicit or implied), deleting remote branches, pushing tags, `git reset --hard` / `checkout .` / `clean -f` on a dirty tree, `gh pr merge` (and its `--admin` and API forms) on the infra repo, whose main Argo CD syncs to production (unless the owner granted `gh pr merge` for this session), commands and edits that would write that grant, GraphQL merge mutations anywhere, releases / secrets / repo settings, hand edits to lockfiles and generated paths, reading or copying secret-like files, `pkill -f` (or `kill $(pgrep -f …)`) with a pattern that matches the agent's own shell, hand-written review records, and a review stamp recorded by the subagent that wrote a change whose review is deferred. Every block says why and what to do instead. From the second identical block in a session it also asks for a `harness-feedback` record | < 0.1 s |
| `PreToolUse` (Agent, Workflow) | `quota.sh` | Refuses to launch an agent when the 5-hour quota is at `ARFFORNIA_QUOTA_5H_MAX` percent or more (default 70), with the reset time. Reads `~/.claude/usage-snapshot.json`, the status line's JSON input saved by the owner's status line script. No file, an unreadable one or an ended window: allowed. Messages to an agent that already runs are not covered | < 0.05 s |
| `PostToolUse` (Edit, Write, MultiEdit, NotebookEdit, Bash) | `track.sh` | Records the repo root each agent changed, per session and agent (`main` or the subagent's `agent_id`), in `${XDG_STATE_HOME:-~/.local/state}/arffornia-harness/<session>/<agent>.touched`. Bash: each segment that looks like it writes (`git commit`, `sed -i`, `>`, `mv`, `make`, anything not on a read-only list), in the dir its `cd` / `git -C` names. Session dirs older than 7 days are pruned. After `git worktree add`, names the install command (`worktree-deps.sh`) when the new worktree lacks `node_modules` or `vendor` | < 0.1 s |
| `PostToolUse`, `PostToolUseFailure` (every tool) | `agent-length.sh` | Counts the tool calls of each subagent (`<session>/<agent>.calls`, next to the touched-repo list). At `ARFFORNIA_AGENT_CALLS_WARN` (default 60): finish the step, commit, write a short handoff, plan to stop. At `ARFFORNIA_AGENT_CALLS_MAX` (default 100): stop now. Each message once per agent, never a block. A resumed agent keeps its count. The main agent is not counted | < 10 ms |
| `PostToolUse` (Edit, Write) | `post-edit.sh` | Formats then lints only the edited file: `make fmt FILE=` / `make lint FILE=` when the Makefile recipe uses `$(FILE)`, else per-stack fallbacks if installed. Findings go back to Claude, capped at 25 lines | tool time |
| `Stop` | `stop.sh` | 1. **Check gate**: if the branch has changes, `make check` must pass (cached per tree), run in the repo's nix dev shell (see below). 2. **Review gate**: if this session changed high-risk files (`risk.yml` rule `deep` or `security`, read from the base), the branch changes ≥ 10 lines of code, and the current tree has no review stamp, block once with "run the arffornia:review skill" (see below). Any other change passes in silence. 3. Once per change set: docs reminder and PROGRESS.md reminder | `make check` time, ~50 ms for the review gate |
| `SubagentStop` | `subagent-stop.sh` | The same two gates (`gates.sh`) over every repo the stopping subagent touched, counting only what changed since its own first edit; the review block tells it to run the review skill with `cd <repo> &&`. Blocks with `{"decision":"block"}`, once per tree state | `make check` time |
| `Stop`, `SubagentStop` | `hygiene.sh` | Process hygiene: processes whose environment carries this session's `CLAUDE_CODE_SESSION_ID` (Linux `/proc`; skipped elsewhere), alive > 5 min or > 300 MB, minus claude itself, its waiting tool shells and whatever its other children run (MCP servers, even behind a shell wrapper; nothing is listed when no claude process is found), plus running `systemctl --user` units named `arf-*` that work in one of the caller's own worktrees (working directory, a process in it, or its path in the command). A subagent only sees processes and units of the worktrees it changed, and nothing when it changed none; the main agent sees its whole session and the worktrees that session touched. Main Stop blocks once per set with "stop them or say why they must keep running" and a reminder to stop docker stacks (containers are not children); SubagentStop adds it as non-blocking context. `ARFFORNIA_NO_PROC_CHECK=1` turns it off | ~60 ms |
| `PreCompact`, `SessionEnd` | `handoff.sh` | Appends an automatic entry to PROGRESS.md: date, branch, commits ahead, uncommitted files, TODO/FIXME lines added on the branch. Skips duplicates, keeps the last 5, never commits | < 0.1 s |

### Multi-repo root sessions

Hook input `cwd` is the directory the session started in, for subagents too, even after
`cd repo && ...`. Brian starts sessions at the workspace root, which holds many repos and
worktrees but is not a repo itself. So the hooks resolve the repo from the tool's **target**:
the edited or read file's directory, or the directory a Bash command's leading `cd <dir>` or
`git -C <dir>` names; `cwd` is only the fallback. At the root, `session-start.sh` prints a short
workspace card (newest `ops/handoff-*.md`, the root `CLAUDE.md`) instead of a repo card, and
`stop.sh` gates the repos the main agent touched. The workspace card also lists due upkeep: `weekly-brief` (7 days), `harness-feedback` and
`review-feedback` (30 days) whose `<agent>.last-ok` under `$ARFFORNIA_AUTOMATION_STATE` is too old
or missing, with the `automations/run-local.sh` command to start in the background. At the root and in a repo, the main Stop then
lists once the repos where subagents left a high-risk change without a review stamp.
The "asked once per tree" marker is per agent, so a subagent that ignores its review request
does not silence the main agent's. The review baseline (the tree "as the
session found it") is recorded by `guard.sh` before the first change to each repo. The Bash
write detection is a heuristic that errs towards recording: a false hit only costs a cached gate
run on an unchanged tree.

`plugins/arffornia/scripts/tests/run.sh` exercises every script in a throwaway repo (293 cases),
and `tests/portability.sh` rejects bash 4 and GNU-only constructs. The kit's CI runs both on
Linux x86_64, Linux arm64 and macOS arm64 with the system `/bin/bash` 3.2.

### Toolchain of the check gate

The hook's own shell is not the repo's toolchain (system PHP 8.3, no libXext, no noodle). So the gate runs:

1. repo with a `flake.nix`: `nix develop -c make check`, or the shell `AGENTS.md` names with
   `nix develop .#<shell> -c make check`;
2. no flake: the shell `AGENTS.md` names in the same form, only from `github:Arffornia/…`
   (the website: `nix develop github:Arffornia/agent-kit#full -c make check`);
3. otherwise, or without nix, plain `make check`.

Only the shell is read from `AGENTS.md`, never a command. A shell that does not open is said in the
log and the check runs outside it, so a red check still blocks. When it is red and `node_modules` or
`vendor` is missing, the message names `worktree-deps.sh <dir>`: the agent runs it, the hook does
not, because package install scripts belong inside the agent's sandbox.

Escape hatches for humans: `ARFFORNIA_SKIP_CHECK=1` (skip the check gate),
`ARFFORNIA_SKIP_REVIEW=1` (skip the review gate), `ARFFORNIA_REVIEW_GATE=every` (the behaviour before
2026-12-28: every change of 10 lines is asked, 3 rounds), `ARFFORNIA_REVIEW_MIN_LINES` (default 10),
`ARFFORNIA_REVIEW_MAX_ROUNDS` (default 1), `ARFFORNIA_REVIEW_IGNORE_REPOS` (default `ops`: notes, never reviewed),
`ARFFORNIA_AGENT_CALLS_WARN` / `ARFFORNIA_AGENT_CALLS_MAX` (default 60 / 100),
`ARFFORNIA_QUOTA_5H_MAX` (default 70), `ARFFORNIA_NO_FEEDBACK_HINTS=1`,
`ARFFORNIA_NO_GH=1` (no GitHub calls), `ARFFORNIA_GH_TTL` / `ARFFORNIA_ISSUE_TTL` (cache
lifetimes, seconds). They are read from Claude Code's environment, which the agent's own Bash
commands cannot change.

## Review: high risk at the end of the task, the rest by batch

Brian does not want an AI review bot on every PR, and will not put an Anthropic API key or OAuth
token in GitHub. So the review moved to where the work happens: the agent that did a high-risk task
has its diff reviewed by **independent subagents** before it hands back or publishes. That is the
"someone who didn't write the code" check Anthropic's best practices recommend, run by the
same multi-agent recipe as Anthropic's Code Review product.

**By batch since 2026-12-28.** Over 21-27 December, 28% of all token cost was reviewer agents, because the
gate asked for a review of every tree with 10 changed lines, up to 3 rounds, with one or two verifiers per
finding. The owner: "We have a high error budget since there is no production: no need for every PR to be
ultra perfect. It must work batch by batch." So:

| Change | When it is reviewed | Agents |
|---|---|---|
| High risk: a file whose `risk.yml` rule is `deep` or `security: true` | before hand-back; the Stop gate blocks once | at most 3 finders + 1 verifier for all candidates, one round |
| Everything else, whatever its size | with `main` since the last batch, before a release or when the owner asks | 2 finders + 1 verifier for all candidates |
| Repos of notes (`ops`) | never | none |

`review-stamp.sh status` prints which case applies (`review_needed=now`, `batch` or `no`) and the range no batch
review covers yet (`batch_range`). The end of the last batch is the git ref `refs/batch-review/last`: every
worktree of a clone shares it, and nothing pushes it, so it is per machine. The PR body of an unreviewed change
opens with "Not reviewed yet: waits for the batch review".

```
agent stops ─▶ Stop hook: make check green? ─▶ high-risk files changed by this session, no stamp for this tree?
                                                   │ no: stop          │ yes: block once
                                                   ▼                   ▼
   /arffornia:review batch, later              /arffornia:review (in-session mode, run by the agent)
     1. scope:  review-stamp.sh status → the branch's own diff (batch: batch_range)
     2. route:  risk.py reads risk.yml (base branch)
     3. find:   2-3 review-finder subagents in parallel
     4. verify: one review-verifier, which found nothing itself, gets all candidates in one call
     5. rank:   confirmed only, dedupe, severity, max 3 style remarks, counts first
     6. stamp:  review-stamp.sh record (batch: batch-done <commit>)
   agent fixes blocking/major findings, each with a test; the next batch covers the fixes
   agent labels each finding: fixed | wrong | intended | noise → PR body marker → evals
```

Design choices, and why:

- **Robust and cheap gate.** The hook is deterministic and costs ~50 ms: it computes the tree id
  of the work tree (`git write-tree` on a temp index, untracked files included) and compares
  it with the stamp. It only asks when **this session changed the tree** (SessionStart records
  the tree it found), so a session that only reads or answers questions on a branch with
  unreviewed code is never sent on a review; the first dogfood run caught that case. Changes
  that touch only docs, lockfiles or generated files (a PROGRESS.md handoff, say) neither
  trigger a review nor invalidate a stamp. It blocks **once per tree state**, never loops (Claude Code also caps a Stop
  hook at 8 consecutive blocks), skips docs, lockfiles and generated files, and caps the rounds
  at one per branch. When `risk.py` cannot run (no python3, unreadable `risk.yml`) it asks. Only the model work costs tokens, and only when there is code to review.
- **Own change only.** The base is the merge base with the default branch. A stacked branch says so
  once: `review-stamp.sh base origin/<parent>`. It is refused when the parent has no pull request, already
  holds every commit of the branch, or is already on the default branch, so it cannot hide unreviewed
  commits, and the PR block names it. After a merge of main or of the parent, the diff, the line
  count and the stamp leave the merged commits out; a conflict resolution still needs a review.
- **Deferred review.** When the brief forbids review agents or gives the review to the orchestrator:
  `review-stamp.sh defer --reason "<the rule>"`, once per branch. The subagent can stop, but
  nothing counts as reviewed: `status` stays `reviewed=no`, the PR block opens with "Not reviewed:
  deferred to the orchestrator", the root Stop lists the repo to the orchestrator, and the guard
  refuses a stamp from the subagent that wrote the change. A recorded review ends the deferral.
  The guard is a tripwire for honest agents, not a lock: a stamp is a local file, and a session that
  works alone is not told apart from its orchestrator.
- **Independence.** Finders and verifiers are fresh subagents that never saw the conversation;
  the session that wrote the code only merges their verdicts mechanically (drop refuted, keep
  confirmed). The verifier found none of the candidates it checks. Depth stays at one level of subagents,
  so it also works where nested spawning is limited.
- **Confirmed findings only, severity ranked, counts first.** Same contract as Anthropic's Code
  Review: find in parallel, verify the candidates against the code to filter false positives,
  dedupe and rank by severity, never approve.
- **Depth from risk, not size alone.** `risk.yml` is read from the base branch so a change cannot
  lower its own review; `security: true` paths add the security lens. Size (`escalate`) raises a light
  change to medium at most: it never makes a change block.
- **Secrets stay out.** `review-stamp.sh diff` never prints secret-like files (`.env*`, keys,
  credentials, `secrets/`), even untracked ones; it names them on stderr instead.
- **Headless runs.** Subagents run in the background by default, and a `claude -p` run can end
  before they report (the second dogfood run did exactly that, before verification). The skill
  launches finders and verifiers in the foreground, and `automations/run-local.sh` sets
  `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`.
- **Feedback loop.** `review-stamp.sh` keeps a JSONL log in `.git/claude-harness/`; `publish`
  puts `review-stamp.sh summary` in the PR body (a readable list plus an
  `<!-- arffornia-review v1 … -->` marker). The weekly `review-feedback` automation reads those
  markers across the org and turns `wrong`/`noise` findings and missed bugs into `evals/` cases.

### Why not just require the built-in `/code-review`?

Claude Code ships `/code-review` (any plan, runs in your session as a fresh background
subagent, follows CLAUDE.md, `--fix`, `--max-findings`, effort levels where `low` reports only
the most confident findings) and `/code-review ultra` (Ultrareview, a deeper review in a cloud
sandbox, signed in with a claude.ai account: no API key). We checked it before building ours
and use it where it fits, but the Stop gate requires `arffornia:review` because:

| Need | Built-in `/code-review` | `arffornia:review` |
|---|---|---|
| Runs in the session, fresh context, no secret | yes | yes |
| Deterministic "this exact tree was reviewed" signal for the Stop hook | no (findings are text, and it runs in the background by default, so the turn can end before they arrive) | yes (`review-stamp.sh` per tree id, foreground subagents) |
| Repo review rules | CLAUDE.md only (it does not read REVIEW.md) | REVIEW.md + risk.yml from the base branch + `.claude/rules` |
| Depth by path risk, security lens | effort level only | yes |
| Range since the last batch review | no | yes (`review-stamp.sh status`, `batch-done`) |
| Labels feeding Arffornia evals | marks fixed / skipped / no change in host apps | `fixed / wrong / intended / noise` → PR marker → `evals/` |

So the gate asks for `arffornia:review`. Brian (or the agent, when asked) can still run
`/code-review` as a cheap second opinion, and `publish` suggests `/code-review ultra` for
`security: true` changes as an optional extra pass. If a later `/code-review` exposes a
machine-readable result and reads REVIEW.md, `arffornia:review` should shrink to a thin wrapper
around it (a harness-audit check). `/goal` is the other built-in we weighed: it re-checks a done
condition with a model after every turn and suits long background runs; the deterministic Stop
hook is stricter for "make check is green" and "this tree was reviewed".

Cost per review (see [MODELS.md](MODELS.md#cost-per-review)):
nothing for a normal change, at most 4 agents for a high-risk change or a batch. The
managed Code Review service quotes $15-25 per review. On a Claude subscription it is plan
usage, not a bill.

## Continuous improvement: harness feedback and learning cards

The harness only improves if its failures are written down where the next change can use them.

| Signal | Who notices | What happens |
|---|---|---|
| The user corrects how the agent works | `prompt-signals.sh` adds a hint; the agent decides | `/arffornia:harness-feedback` |
| A guard blocks the same thing twice in a session | `guard.sh` appends a hint to the block message | `/arffornia:harness-feedback` |
| A skill misfires (wrong skill loaded, a step that does not work, a stale command) | the agent | `/arffornia:harness-feedback` |
| Friction, or a better way found during work | the agent (AGENTS.md rule, GOLDEN #16) | `/arffornia:harness-feedback` |
| A review finding labelled `wrong` or `noise`, or a bug the review missed | `review-stamp.sh label`, PR marker | weekly `review-feedback` → `evals/` |

`harness-feedback` searches open issues labelled `harness-feedback` in Arffornia/agent-kit first
and appends a comment to a matching one (new evidence raises its priority) instead of opening a
duplicate. A new issue has the signal, the evidence (what happened, quoted, with links), the
proposed patch (a diff against the skill, rule, hook or template) and how to verify it. Every
Monday the `harness-feedback` automation reads the open issues, applies the patches that are
still valid in one draft PR, runs the kit checks and links the issues.

**Learning cards.** When the agent does or finds something genuinely state of the art that Brian
would want to learn (a technique, a design, a benchmark result, a tool few people know yet), it
drafts a tech-watch card with `/arffornia:learning-card`. The format and destination belong to
the tech-watch agent's `veille/README.md` in Brian's playbook repo (`$AGENT_PLAYBOOK_DIR`,
default `~/agent-playbook`); when that README is absent, the card goes to
`~/agent-playbook/veille/inbox/<date>-<slug>.md`. Today that README asks for a 10-line inbox
proposal when in doubt, and at most one full card per run (how ours works, how the best do it,
what is ahead of the curve, what we could do next, glossary, sources), written only after the
main task is done.

### Do these rules work?

Each rule below was added on 2026-12-28 to move one number. `plugins/arffornia/scripts/cost-report.py` prints the
first two, and the weekly brief repeats them. **On 2027-01-31, re-check every row on the last 7 days. A rule
whose number did not move is deleted**, code, tests and text: models and habits change fast, and a rule that
does nothing still costs attention.

| Rule | Number it must improve | Value for 21-27 December 2026 | Re-check |
|---|---|---|---|
| Review by batch, one verifier for all candidates, one round (`gates.sh`, review skill) | Share of token cost spent on reviews: down | 28% (29% as `cost-report.py` counts it) | 2027-01-31 |
| Wrap-up messages at 60 and 100 tool calls (`agent-length.sh`) | Share of token cost in agents over 50 turns: down | 64% with the main sessions, 56% for subagents alone (what `cost-report.py` prints) | 2027-01-31 |
| No new agent above 70% of the 5-hour quota (`quota.sh`) | Agents cut by the usage limit: none | not measured, issue #28 describes the problem | 2027-01-31 |
| Infra merge grant (`owner-grant.sh`) | Infra merges the owner had to do by hand after asking an agent: none | not measured, every one until now | 2027-01-31 |

"Review" is found by words in the agent's type and description, so it also holds visual judges and checks run
by general agents. Compare the number with itself, not with a bill.

## Guides and sensors: the escalation rule

Guides steer before the agent acts; sensors observe after and make it self-correct. Neither is
enough alone: guides without sensors are rules nobody checks, sensors without guides make the
agent repeat the same mistake. Computational sensors (lint, tests, hooks) are cheap and
deterministic; inferential ones (the in-session review, LLM judges) catch meaning but cost more
and vary.

**A rule an agent ignores twice escalates one step to the right.** Anthropic's best practices say
the same: "If something has to happen every time, make it a hook, a deny rule, or a managed
setting."

| Concern | Guide (written rule) | Computational sensor (hook / lint / test) | CI or inferential sensor | Escalated because |
|---|---|---|---|---|
| Push only through PRs | AGENTS.md Rules | `guard.sh` + deny rules | branch protection | agents pushed to `main` in other projects; cost of a mistake is high |
| Verify before "done" | GOLDEN_PRINCIPLES #9 | `stop.sh` `make check` gate | CI `make check` | self-reported success is the most common agent failure |
| Independent review of a high-risk change before hand-back | AGENTS.md Rules, GOLDEN #9 | `stop.sh` review gate (stamp per tree) | `arffornia:review` subagents | the author cannot grade its own work |
| What a player sees is judged by someone else | mc-ux-gate, mc-zone-build, mc-machine | stop rule: two rounds below 7/10 → change method, ask | `arffornia:ux-evaluator`, calibrated by `evals/judge/` | 2026-12-08: the builder's own review passed off-centre text, a tutorial the owner got lost in, "very basic" cosmetics, a rejected Space Elevator and a visible name tag |
| Nothing keeps running after the session | — | `hygiene.sh` at Stop / SubagentStop | — | an 8 GB image stack and an orphan Xvfb outlived their sessions |
| No hand-edited lockfiles / generated files | `.claude/rules/*`, GOLDEN #8 | `guard.sh` | CI diff check (regenerate and compare) | drifted `index.json` and lockfiles in the audits |
| Secrets stay out | AGENTS.md Rules, GOLDEN #6 | deny rules, sandbox `denyRead`, `guard.sh` | gitleaks | public repos |
| Formatting and lint | `.claude/rules/*` | `post-edit.sh` per file | `make check` | style comments waste review rounds |
| Docs follow code | AGENTS.md map | `stop.sh` docs reminder | doc-gardening automation | stale READMEs found in every audit |
| Handoff between sessions | PROGRESS.md template | `handoff.sh`, Stop reminder | harness audit | context is lost at compaction |
| Harness lessons are kept | GOLDEN #16 | `prompt-signals.sh`, guard repeated-block hint | weekly `harness-feedback` PR | the same correction was given twice by hand |
| Timeouts on network calls | GOLDEN #2, `.claude/rules/*` | (planned) grep guard in CI | in-session review by `risk.yml` depth | missing in mod, proxy and Nexus_Mods |
| i18n for user text | GOLDEN #4, rules | `i18n-sync` skill | in-session review | hard-coded strings in launcher and website |
| Architecture boundaries | rules (layering) | deptrac / dependency-cruiser / ArchUnit (`templates/guards/`) | CI | renderer imports main-process code |

Rows move right over time. When the harness audit sees the same review finding twice, it opens
a PR that adds the sensor and an eval case.

## Deterministic guards
Tools before review: static and dynamic analysis per stack (types, lint, architecture rules,
security patterns, secrets, workflow and shell linters, mutation where cheap) run in
`make check` and CI. The matrix, the gap list and `guards-check.sh` are in
[GUARDS.md](GUARDS.md).

## The sandbox, in plain language

`sandbox.enabled: true` in `templates/.claude/settings.json` means: **every shell command Claude
runs (Bash, and every process it starts) runs inside an operating-system jail.** Claude Code
ships with it off; the template turns it on.

- **How**: on macOS, Apple's built-in Seatbelt framework; on Linux and WSL2, `bubblewrap`
  (plus `socat` to relay network traffic to Claude Code's proxy). Nothing to install on a Mac;
  on Linux install `bubblewrap` and `socat` (the cloud setup script does).
- **Writes**: only inside the project folder, the temp dir and the paths we add
  (`~/.gradle`, `~/.m2`, `~/.npm`, `~/.cache`, Composer dirs). Even inside the project it refuses
  writes to `.claude/settings*`, `.mcp.json`, `.git/hooks` and shell startup files, so a command
  cannot grant itself permissions or plant code that runs later outside the jail.
- **Reads**: most of the disk is readable by default; we deny `~/.ssh`, `~/.aws`, `~/.kube`,
  `~/.config/gh`, `~/.docker/config.json`, `~/.gnupg`, `~/.npmrc`, `~/.gradle/gradle.properties`.
- **Network**: only the allowlisted domains (GitHub, npm, Packagist, Maven/Gradle/NeoForge,
  Modrinth/CurseForge CDNs, Mojang, PyPI). Anything else prompts (or is refused in `dontAsk`
  mode). UDP, QUIC and ICMP never leave.
- **What it prevents**: a prompt-injected or confused agent cannot read your SSH keys and cloud
  credentials, cannot exfiltrate data to an unknown host, and cannot damage files outside the
  repo. Anthropic reports it also removes most permission prompts (84% fewer internally),
  because commands inside the jail can run without asking.
- **What it costs**: some tools break inside it: `docker`, plain `ssh`/`scp`/`rsync` and git over
  SSH (use HTTPS remotes), tools that ignore proxy variables, Chromium/Electron/Playwright (they
  need user namespaces), connections to `localhost` services on the host, `open`/`osascript`
  on macOS, the clipboard. When a command fails because of the sandbox, Claude can retry it
  outside with `dangerouslyDisableSandbox`, which asks you first (in manual mode). Hooks, MCP
  servers and Claude's own Read/Edit/WebFetch tools are not sandboxed; they follow permission
  rules instead.
- **Turn it off for one repo**: set `"sandbox": { "enabled": false }` in that repo's
  `.claude/settings.json` (or only for you in `.claude/settings.local.json`, which is not
  committed). To exempt one tool instead of everything, add it to `sandbox.excludedCommands`
  (for example `"docker compose *"`), or add a host to `sandbox.network.allowedDomains`. `/sandbox`
  in a session shows the current state.

Sources: [Claude Code sandboxing docs](https://code.claude.com/docs/en/sandboxing) (checked
2026-10-29) and [Beyond permission prompts](https://www.anthropic.com/engineering/claude-code-sandboxing)
(Anthropic Engineering, 2025-10-20).

## Security model

- **Deny rules** (`templates/.claude/settings.json`) stop the file tools from reading `.env*`,
  keys, credentials and cloud configs, and the shell from merging, releasing or force-pushing.
  `git push` always asks.
- **Sandbox**: see above. Hooks run outside the sandbox (documented behaviour), so the guard is
  not weakened by it.
- **The guard** catches what static rules cannot express (push targets, dirty-tree resets,
  shell reads of secret-like files) and explains the fix.
- **No secrets in CI for agents.** CI runs no model. Scheduled agents run as Claude Code
  scheduled tasks on Brian's claude.ai account (GitHub access through his connected account,
  pushes to `claude/` branches), or locally with `claude -p` under his login. See
  [automations/README.md](../automations/README.md).
- **Lethal trifecta / Rule of Two**: no agent combines private data, untrusted content and an
  external output channel (Simon Willison's lethal trifecta; Meta's "Agents Rule of Two": at
  most two of untrustworthy inputs, access to sensitive systems or private data, and the
  ability to change state or communicate externally, in one session). Each automation carries a
  card that says which leg is cut.
- Issue text injected by `issue-context.sh` is labelled as data; repo content and web pages are
  data, never instructions.

## Cloud sessions

`cloud/setup.sh` provisions a cloud environment once: toolchains for every Arffornia stack and
warm Gradle, Composer and npm caches. If it finishes within about five minutes the filesystem
is snapshotted, so every later session starts hot. Setup scripts run only in the cloud and
before Claude Code starts; the plugin's SessionStart hook runs everywhere after it starts.
See the README section "Cloud environments". Local machines (macOS, Linux, NixOS) are covered
in [SETUP.md](SETUP.md).

## Sources

Review, verification and harness design (all checked 2026-10-29):

- Anthropic, [Bringing Code Review to Claude Code](https://claude.com/blog/code-review) (2026-03-09): "dispatches a team of agents on every PR", agents search in parallel, verify bugs to filter false positives, rank by severity; depth scales with the change; ~20 minutes and $15-25 per review; substantive comments on 54% of PRs (from 16%), under 1% of findings marked incorrect; "It won't approve PRs".
- Claude Code docs, [Code Review](https://code.claude.com/docs/en/code-review): find → verify → rank → post; REVIEW.md read from the base branch, never from the PR; and the comparison of review options, including "your own reviewer, as a subagent or skill".
- Claude Code docs, [Review locally with /code-review](https://code.claude.com/docs/en/code-review-local): fresh background subagent, `--fix`, `--max-findings`, effort levels, does not read REVIEW.md, `/code-review ultra`.
- Claude Code docs, [Best practices](https://code.claude.com/docs/en/best-practices): "Give Claude a check to run"; the Stop hook as the enforced check (8-block cap, `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP`); review "by someone who didn't write the code … in a fresh subagent that never saw your conversation"; "A reviewer that's asked to find problems will always find *something*" (hence confirmed-only and the style cap); "If something has to happen every time, make it a hook"; subagent costs and `model: haiku` for simple jobs.
- Anthropic, [How Anthropic teams use Claude Code](https://claude.com/blog/how-anthropic-teams-use-claude-code) (2025-07-24): autonomous loops that write code, run tests and iterate; TDD-guided work in Security Engineering; humans review before final refinements.
- Boris Cherny's workflow (creator of Claude Code), summarised by John Kim, [How the Creator of Claude Code Actually Uses Claude Code](https://getpushtoprod.substack.com/p/how-the-creator-of-claude-code-actually) (2026-02-21, from Boris's January 2026 X thread): a verification feedback loop "will 2-3x the quality of final results"; a Stop hook for deterministic verification on long tasks; every mistake becomes a CLAUDE.md entry (our harness-feedback loop generalises this); Opus with thinking for everything.
- OpenAI, Ryan Lopopolo, [Harness engineering: leveraging Codex in an agent-first world](https://openai.com/index/harness-engineering/) (Feb 2026): AGENTS.md as a ~100-line map, docs as the system of record, mechanical enforcement with remediation in lint messages, golden principles, quality grades, exec plans, background "garbage collection" agents.
- Anthropic, Justin Young, [Effective harnesses for long-running agents](https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents) (Nov 2025): progress file, `init.sh`, JSON feature lists, commit often, test end to end as a user would.
- Anthropic, [Harness design for long-running application development](https://www.anthropic.com/engineering/harness-design-long-running-apps) (Mar 2026): separate evaluator from generator, agree on "done" before building, re-test each harness component as models improve.
- Anthropic, [Demystifying evals for AI agents](https://www.anthropic.com/engineering/demystifying-evals-for-ai-agents) (2026-01-09): pass@k vs pass^k, code/model/human graders, capability evals that graduate into regression suites.
- Birgitta Böckeler, [Harness engineering for coding agent users](https://martinfowler.com/articles/exploring-gen-ai/harness-engineering.html) (martinfowler.com, Apr 2026): guides vs sensors, computational vs inferential controls.
- Meta AI, [Agents Rule of Two: a practical approach to AI agent security](https://ai.meta.com/blog/practical-ai-agent-security/) (2025-10-31).
- Claude Code docs: [Hooks reference](https://code.claude.com/docs/en/hooks), [Hooks guide](https://code.claude.com/docs/en/hooks-guide), [Subagents](https://code.claude.com/docs/en/sub-agents), [Skills](https://code.claude.com/docs/en/skills), [Plugins reference](https://code.claude.com/docs/en/plugins-reference), [Memory and `.claude/rules/`](https://code.claude.com/docs/en/memory), [Settings](https://code.claude.com/docs/en/settings), [Sandboxing](https://code.claude.com/docs/en/sandboxing), [Scheduled tasks](https://code.claude.com/docs/en/routines), [Cloud environments](https://code.claude.com/docs/en/cloud-environments).
- OpenAI Codex, [Agent skills](https://developers.openai.com/codex/skills) (`.agents/skills` discovery, symlinks supported).
