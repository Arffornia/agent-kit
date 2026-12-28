# Deterministic guards

Rule: whatever a tool can check, a tool checks, in `make check` (so the Stop hook enforces it in
every agent session) and in CI. The AI review (high-risk changes at the end of the task, the rest by batch on `main`: [HARNESS.md](HARNESS.md))
looks only for what tools cannot see.
All tools here are free and open source (CodeQL is free on public repos, which Arffornia's are).
Generic pattern: agent-playbook `runbook/patterns/deterministic-guards.md`.

## What each stack must run

| Stack | Static analysis | Architecture | Security / supply chain | Dynamic |
|---|---|---|---|---|
| Every repo | `make check`; formatter check | — | gitleaks (pre-commit + CI), CodeQL (`security.yml`), Dependabot | — |
| GitHub Actions + shell | actionlint, zizmor, shellcheck (`templates/ci/workflow-lint.yml`) | — | zizmor (injection, permissions, unpinned actions) | — |
| PHP / Laravel (Website) | PHPStan + Larastan with a baseline; Pint `--test` | deptrac (`templates/guards/laravel`) | `composer audit`, Trivy image scan | Pest/PHPUnit, Playwright E2E, Infection nightly on critical modules |
| Electron + Vue (Launcher) | ESLint 9 flat config; `vue-tsc`/`tsc --noEmit` where typed | dependency-cruiser + preload exposure check (`templates/guards/electron`) | `npm audit --omit=dev` | Playwright-for-Electron, Stryker nightly |
| TypeScript libraries (Nexus_*) | ESLint, `tsc --noEmit` (strict) | dependency-cruiser optional | `npm audit`, trusted publishing (no token) | unit tests, fast-check properties on paths and parsers |
| NeoForge mod, Velocity proxy (Java) | SpotBugs (or Error Prone) with an exclude file for today's findings | ArchUnit with a frozen store (`templates/guards/neoforge`) | Dependabot (Gradle) | GameTests, PIT nightly, jqwik on packet handlers |
| Kubernetes / Helm (infra, charts) | `helm lint`, kubeconform `-strict` on rendered manifests | — | Trivy config scan, kube-linter | — |

`plugins/arffornia/scripts/guards-check.sh <repo> [--strict]` reads a repo (no network) and
prints which expected guards are wired and which are missing, with the fix. The harness audit
runs it monthly on every repo; `--strict` can gate CI once a repo is complete.

Adopting a tool in an existing repo: add it with a baseline (today's findings frozen), fail only
on new findings, shrink the baseline over time. Make the failure message say what to do.

## The infra merge grant

`guard.sh` blocks every merge on infra, because its `main` goes straight to production. The owner can open
`gh pr merge` there, and nothing else, by typing in the session:

```
/arffornia:autorise-infra 3h      (1h to 12h)
/arffornia:autorise-infra stop    (or the prompt: retire infra)
```

The grant holds for that session id, its subagents included, until it expires. Each merge that uses it says so.

Why a command and not a sentence: `UserPromptSubmit` also fires on scheduled prompts, messages from another
session and background agents' reports ([hooks reference](https://code.claude.com/docs/en/hooks#userpromptsubmit),
read 2026-12-28), and its input does not say which. An agent could schedule the sentence and grant itself
the right. `UserPromptExpansion` fires when a typed command expands. Commands in a message from another
session arrive as plain text, and `disable-model-invocation: true` keeps the skill away from Claude, its
subagents and scheduled tasks.

| Protects against | How |
|---|---|
| An agent that calls the skill, schedules it or sends it to another session | Claude Code does not expand it (the Skill tool refusal was tested on 2.1.357; the other two are documented) |
| An agent that writes the grant with Edit or Write, or names the grant, its directory, `owner-grant.sh` or the command in a Bash command that may write | `guard.sh` |
| A grant left open | expiry, one session |

**What it does not protect against**: an agent that sets out to get around it. The grant is a plain file of the
same user. A script written to disk and then run, a path built from pieces, or `claude -p --resume` started from
such a script, are not seen by a guard that reads command text. It is a tripwire for honest agents, like the review
stamp. The real lock is on GitHub: branch protection on infra with a required review, or a token without merge rights.

## Gap list (2026-10-31)

Measured with `guards-check.sh` on each repo's default branch. Most "missing" rows on `main`
are already in the open foundation PRs of chantiers C2-C7 (Makefile `check`, gitleaks, CI); the
list below is what stays missing after those merge.

| Gap | Repos | Fix | Where |
|---|---|---|---|
| actionlint + zizmor + shellcheck on workflows and scripts | all product repos | copy `templates/ci/workflow-lint.yml` | one PR per repo, next foundation pass |
| deptrac / dependency-cruiser / ArchUnit | Website, Mods; Launcher in its pilot PR | templates in `templates/guards/` | pilots: Launcher #68, Mods #51; Website after C4 |
| SpotBugs (Java static analysis) | Arffornia_Mods, Arffornia_Proxy | Gradle plugin + exclude file | new issue per repo |
| `composer audit` in CI | Arffornia_Website | one CI step | with the deptrac PR |
| ESLint on Nexus_Mods (check after its foundation PR #20 merges) | Nexus_Mods | flat config like the other Nexus libs | new issue if still missing |
| kubeconform on the website chart | Arffornia_Website (`chart/`), minecraft-server-charts | rendered-manifest validation as in infra #42 | new issue per repo |
| Property tests / fuzzing | Nexus_Mods paths, Mods packet handlers | fast-check, jqwik | tech-watch card 01 proposal 5 |
| Mutation on changed lines in the verify step | Website, Launcher, Mods | `make mutate-diff` | tech-watch card 01 proposal 1 |
