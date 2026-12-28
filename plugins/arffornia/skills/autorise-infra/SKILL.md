---
name: autorise-infra
description: "Owner only: allow gh pr merge on the infra repo in this session for 1 to 12 hours, or take it back. Use when the owner wants an agent to merge infra pull requests."
argument-hint: "<1 to 12>h | stop"
disable-model-invocation: true
---

# Infra merge grant

The owner typed `/arffornia:autorise-infra $ARGUMENTS`. A hook has already recorded or removed the
grant and says so in its message. Repeat that message in one line, with the end time.

- No hook message: nothing was granted. Say so and merge nothing.
- The grant only opens `gh pr merge` on infra, whose `main` goes straight to production. Merge only the
  pull requests the owner names, once their checks are green.
- Then continue the work in progress. This command alone is not a request to merge anything.
