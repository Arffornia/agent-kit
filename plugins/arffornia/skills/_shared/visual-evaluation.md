# Independent evaluation of what a player sees

<!-- Canonical copy: plugins/arffornia/skills/_shared/visual-evaluation.md. Each skill that
     produces something a player sees carries its own copy in references/visual-evaluation.md.
     Edit the canonical file, then run plugins/arffornia/skills/_shared/sync.sh. -->

The agent that made a screen, step, zone, model or cosmetic never grades it. On 2026-12-08 the
builder's own lint and screenshot review passed a GUI whose text all sat too high, a tutorial
where the owner got lost at two steps, cosmetics he called "very basic", a stone-and-metal
Space Elevator he rejected and a cinematic that still showed a name tag. The harness proved the
steps could be done, not that a player understands them.

## Hand-off

Spawn `arffornia:ux-evaluator` (fresh, read-only, Opus) in the foreground with:

| Give | Never give |
|---|---|
| The screenshot folder (absolute path): every GUI scale and language you rendered; for an asset front, side, back and one at game distance (8-16 blocks) | Source code, diffs, build scripts, logs |
| The stated goal of the screen, step or asset in one sentence | Your reasoning, your own score, "I think it is good because" |
| The on-screen text dump when you have one (lang values, toast text) | The previous evaluator verdicts on this artefact |
| Reference images: Brian's picks, the art-direction set, the last accepted version | |

Copy the screenshots into a folder of their own if they sit next to code or notes.

## What comes back

- UX or tutorial step: "next action" in one sentence, confidence, P0 count and blockers, each
  tied to a screenshot. If the next action differs from the goal, the step fails.
- Visual: a score /10 over the rubric (readability at game distance, silhouette from 3 angles,
  palette and style vs references, detail density vs references, pixel-level alignment,
  leftovers), P0 count, top 3 changes.

Pass = no P0 and, for visuals, a score of 7 or more. The PR quotes the evaluator's verdict
verbatim; you may add your plan to fix, never a higher score.

## Stop rule

Two evaluator rounds below 7/10 (or with a P0) on the same artefact: stop iterating. Change the
method (new reference, different modelling or texturing approach, ask a different question of
the concept), and ask Brian with 2-3 concrete options, each with the screenshots and the
evaluator's top changes. A third round with the same method is not allowed: the robot fox sat
at 5-6/10 for five loops.

## Calibration

`evals/judge/` in agent-kit holds Brian's verdicts as cases; `python3 evals/run.py judge --run`
checks the evaluator still catches them. A verdict of Brian's that the evaluator missed becomes
a new case.
