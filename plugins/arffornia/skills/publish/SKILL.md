---
name: publish
description: "Publish the current branch as a pull request on an Arffornia repo after checking the branch, secrets, make check, the review of a high-risk change and evidence. Agents run it themselves at the end of a task (work-ticket step 10) once every check is green; Brian can also run /arffornia:publish [issue]."
argument-hint: "[issue-number]"
---

# Publish the branch as a PR
<!-- side-effect-approved: Brian, 2026-10-31 on the review stack (agent-kit card, decision "publish"): agents push their own feature branch and open the PR after every gate below; never merge, never push to the default branch -->

Agents open their own PRs (Brian's workflow, 2026-10-31: agent-kit `docs/WORKFLOW.md`). This
skill is the gate in front of that: every step must pass, in order. Stop at the first failed
step and report it; do not work around it. Pushing makes work public, which is why steps 4-6
are not optional.

1. **Branch.** `git branch --show-current` is not the default branch and follows
   `<type>/<n>-slug` (or `chore/…`, `docs/…` without a number). Otherwise stop.
2. **Clean tree.** `git status --porcelain` is empty. Uncommitted work: ask what to do.
3. **Up to date.** `git fetch origin` and report how far behind the base the branch is
   (`git rev-list --count HEAD..origin/<base>`). Do not rebase without asking.
4. **Secrets.** Scan what will be pushed:
   ```bash
   git diff origin/<base>...HEAD | grep -nEi '(api[_-]?key|secret|token|password|passwd|bearer|BEGIN [A-Z ]*PRIVATE KEY|ghp_[A-Za-z0-9]{20,}|xox[bp]-|AKIA[0-9A-Z]{16})' || true
   command -v gitleaks >/dev/null && gitleaks git --log-opts="origin/<base>..HEAD" --no-banner
   ```
   Also no `.env` content, personal paths or internal hostnames. A hit you cannot explain as
   a placeholder (`${CFG_*}`, `.env.example`): stop and show the line.
5. **Check.** `make check`; keep the last lines for the PR. Red: stop.
6. **Review and evidence.** Behaviour changes need the verify evidence (test names, screenshots,
   GameTest summary). The review depends on the risk:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh" status    # review_needed=, reviewed=, round=
   ```
   - `review_needed=batch`: publish without a review. The change waits for the batch review of `main`.
   - `review_needed=now`: a high-risk change. `round=0`: run `/arffornia:review` now (in-session mode).
     `round` at `max_rounds`: go on, the fixes made after the review are covered by the batch.
     `deferred=…`: go on, the orchestrator reviews; such a PR is not merged before a stamp.
   - Every finding of a review has a label (`review-stamp.sh label`). An open blocking finding: stop and fix.
     For a `security: true` change, note in the chantier card that `/code-review ultra` is available as
     an extra pass for Brian.

   When no review covers the tree, the `summary` block of step 7 opens with "Not reviewed". Keep it first
   and verbatim: the PR never claims a review that did not happen.
7. **Body.** Fill `.github/pull_request_template.md` (details:
   [references/pr-body.md](references/pr-body.md)): What, Why with `Closes #<n>` (from
   `$ARGUMENTS` or the branch name), How it was tested with real output, Risk & revert,
   Checklist (tick only what is true), then the in-session review block
   (`bash "${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh" summary`, which ends with the
   `<!-- arffornia-review v1 … -->` marker the weekly review-feedback run reads; keep it
   verbatim), then the footer the repo or session requires.
8. **Push and open the PR.** Ready for review when steps 1-7 all passed; draft when the work
   is deliberately partial (say why in the body). The only push of the task:
   ```bash
   git push -u origin HEAD
   gh api repos/Arffornia/<repo>/pulls -f title='<conventional title>' -f head=<branch> \
     -f base=<base> -f body="$(cat pr.md)" -F draft=<true|false> --jq .html_url
   gh api repos/Arffornia/<repo>/issues/<pr>/labels -f 'labels[]=type: …' -f 'labels[]=area: …'
   ```
9. **Report** per [references/reporting.md](references/reporting.md): the PR URL with a
   one-line summary and CI state, what to read first, open questions. Add the PR to its
   chantier (review-stack card, chantier issue). Never merge here: merging happens only for
   an approved chantier, through the orchestrator's merge plan.
