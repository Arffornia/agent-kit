---
name: mc-ux-gate
description: "Prove an in-game player experience (onboarding, tutorial, cinematic, HUD, screen, spawn zone) works and meets the UX rulebook before it reaches Brian: player-path playthrough, screenshots at several GUI scales, rule-by-rule verdict, evidence. Use after changing anything a player sees or does in Arffornia_Mods, before publishing such a PR, or when asked whether a tutorial or screen is good."
paths:
  - "**/client/tutorial/**"
  - "**/client/screen/**"
  - "**/client/playthrough/**"
  - "**/arffornia_tutorial/**"
  - "**/assets/arffornia/lang/**"
  - "**/tools/build/**"
---

# In-game UX gate

Brian's rule: nothing reaches him untested. "Technically possible" is not enough: show that a
player who only sees the screen can do it, and that it looks right. Tonight's lesson (2026-12-08):
the server-side `TutorialBot` passed every step while a real player was stuck, because the
viewer page used `tutorial/first_power` and the tutorials `first_power`. Only the player-path
playthrough found it. Same night, second lesson: a GUI restyle that passed its own lint and a
screenshot review moved the Space Elevator under a tip toast, whose click-to-dismiss ate the
Launch click. Only re-running both playthroughs on the final main after the merge series caught
it. Re-run them before every release tag; bisect with a detached worktree if one fails.
Staging (the viewer page) sleeps 03:00-07:00 Europe/Paris (offhours-guard): no playthrough then.

## 1. Machine limits first

- One game at a time on the workstation (no swap). Wrap every Gradle or game run:
  `timeout 25m flock /home/brian/Documents/arffornia/ops/night-2026-12-08/mc.lock nix develop -c <cmd>`.
  The `timeout` matters: a hung client keeps the lock and blocks every other agent.
- Never take Brian's screen: unset `WAYLAND_DISPLAY` and `DISPLAY`, run under `xvfb-run`.
- Client `-Xmx4G` at most, never the full 332-mod `run/` folder.

## 2. Evidence to produce (all of it, in Arffornia_Mods)

| What changed | Command | Pass when |
|---|---|---|
| A tutorial, its texts, the engine, the welcome card | `make playthrough TUT=<id>` for every shipped tutorial touched | every step passes with no skip; `report.md` attached |
| The arrival camera or any `camera_path` | same run, camera section of `report.md` | hand frames 0, no frame where the camera stops or jumps back |
| A tutorial screen or HUD | `make tutorial-screens` | you looked at every PNG |
| Any screen | `make gui-lint` (once Mods feat/gui-design-system is merged) | P0 checks pass at GUI scales 1-4 and 4K |
| A zone or the spawn | `make zone ZONE=<z>` then `make zone-preview ZONE=<z>` | `check.py` exit 0, `audit.txt` 0 dark spots, you looked at every camera |
| A milestone key in a tutorial | JUnit tutorial lint against the model snapshot | key exists in the website model |

A step the harness cannot reach (no website account in dev, vanilla mining) is marked
"non vérifié" with the reason; never claim it.

## 3. Rule-by-rule verdict

Read `references/ux-rulebook.md`. For the P0 subset (listed at its end) write one line each:
rule id, pass/fail/n.a., evidence (screenshot path or report line). Advisory rules: only the
ones that fail. The verdict goes in the PR body.

Questions to answer for every flow, from the screenshots only:
- Can the player always name their next action? (REC-02)
- Can every screen or card be reopened after Esc, in at most 3 inputs from what is visible? (REC-01, REC-03)
- Does a skipped step leave the next one possible? (no dead end)
- Is every instruction next to its target, and shown once? (TUT-05, TUT-06)

## 4. Look at the pictures yourself

Read every PNG you cite. Compare with the previous run and with the reference Brian picked.
Things only a human eye catches: text cut, vanilla font next to TTF, a hand or player in a
cinematic, a panel half empty, colours off the website tokens.

## 5. Report

Follow `references/reporting.md`. In the PR: per-step table, camera numbers, P0 verdict table,
before/after screenshots, and "for Brian" (feel, taste, decisions) in at most 5 bullets.
Record harness friction with `/arffornia:harness-feedback`.
