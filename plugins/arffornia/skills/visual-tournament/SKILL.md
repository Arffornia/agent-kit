---
name: visual-tournament
description: "Choose among visual candidates (machine or cosmetic concepts, mockups, GUI variants, renders) with a reviewed brief, divergent candidates and a blind pairwise tournament: every pair in both orders, one fresh isolated judge call per order, Bradley-Terry ranking with confidence, position-bias flags, a judge calibrated on the owner's past verdicts, then the top 2-3 to Brian with images. Use at the concept stage of any visual deliverable, when several options exist and one must be picked, or when asked whether the judge agrees with Brian."
---

# Visual tournament

Why (research: docs `research/visual-quality-pipeline-2026-12.md`): a VLM scores badly in absolute
terms (everything lands at 6-7/10) but compares two images well. Judges prefer the first image and
their own model's work, and recognise a swapped copy when both orders sit in one context. So: compare,
never score; both orders, each in its own fresh call; anchor on a same-kind reference; trust the judge
only as far as it agrees with Brian's past picks. Brian decides; the tournament filters.

Runner: `scripts/tournament.py` (standard library; `judge` needs the `claude` CLI). `T` below is
`python3 ${CLAUDE_SKILL_DIR}/scripts/tournament.py`.

## 1. Brief (before any image)

Write `brief.md` in the task folder:
- Goal and player context in one paragraph: what the player does here.
- References, 3 to 6 images, one line each (what to copy, what to avoid). At least one
  owner-approved Arffornia asset **of the same kind** (an Assembler for an Assembler, a welcome
  screen for a welcome screen). A reference of another kind anchors nothing: on 2026-12-16 a
  Smelter anchor lost every Assembler pair because the criteria did not apply to it.
- Hard constraints a script can check (palette, size, bounding box, GUI scales, FR/EN length).
- 5 to 8 acceptance criteria, each a yes/no question answerable from an image.
- Non-goals, open questions, the owner verdicts that shaped it (dated).

## 2. Separate critique (keep this step)

A fresh agent that did not write the brief gets only `brief.md` and the reference images and
returns: ambiguities, missing or wrong-kind references, criteria a picture cannot answer, conflicts
with the repo's rules and the decisions log, each tagged blocking or not. Fix every blocking item
(or write in the brief why it is overridden) before generating. On 2026-12-16 this caught 7
blocking issues in the Assembler brief.

## 3. Divergent candidates

4 to 6 at concept stage, 3 to 4 at mockup or model stage. Force real differences: silhouette,
mechanism, layout, era, taken from different references. Not colour swaps, not seeds alone. Drop
broken ones with the cheap checks first (lint, palette, text overflow, near-duplicates on a contact
sheet). Keep candidates cheap (images, mockups); build only the winner.

## 4. Tournament

```bash
T schedule out/tourney/r1 --reference refs/approved-same-kind.png --goal "<one line>" \
  --criteria brief-criteria.txt --kind asset \
  c1=cand/c1.png c2=cand/c2.png c3=cand/c3.png c4=cand/c4.png
T judge out/tourney/r1 --model opus --parallel 3   # one fresh claude -p per order, in an empty temp dir
T rank  out/tourney/r1                              # BT ranking, p_first / p_top3, rank range, bias
```

- `--kind ui` swaps the core criteria for screens and mockups. `--criteria` takes the brief's
  acceptance criteria, one per line.
- `schedule` writes `key.json` (who is who: yours, never shown to a judge) and one folder per judge
  call under `jobs/`, with random file names and a prompt that names no candidate. Every pair is
  judged in both orders, in separate calls. N candidates cost N(N-1) calls: above 6, split into
  pools and run the pool winners again.
- Never hand several jobs to one agent, never put the key or candidate names in a judge's context,
  never judge with the agent that made the images. If you cannot run `judge` (no CLI), spawn one
  `arffornia:ux-evaluator` subagent per job, each given only a copy of that job folder and its
  `prompt.md`, and write `verdicts-<model>.json` as `{job: "A" | "B" | "tie"}` yourself.
- To see whether candidates beat the approved asset, also pass it as a candidate (`anchor=...`).
- A second judge family (or model) is worth it when the top 2 are close: run `judge --model sonnet`
  and `rank --verdicts verdicts-sonnet.json`; disagreement between judges goes to Brian as such.

Read the output:
- `POSITION-BIASED` (more than 20% of pairs flipped with the order): the ranking is noise. Say so;
  change the prompt or the model, do not present it as a result.
- `p_first` below 0.6 for the leader, or overlapping rank ranges: the top is not separated. Show
  Brian the top 3, not a winner.

## 5. Calibration: may the judge be trusted?

Brian's past picks live in `evals/judge-pairs/owner-verdicts.json` in an agent-kit checkout (in the
workspace: `wt-agent-kit/`, or a clone of Arffornia/agent-kit next to the other repos; images resolve
against the folder holding that checkout, or `$ARFFORNIA_WORKSPACE`). Run it whenever the judge model,
prompt or criteria change, each time in a new folder:

```bash
CAL=$(mktemp -d)/cal
T schedule "$CAL" --calibration <agent-kit>/evals/judge-pairs/owner-verdicts.json
T judge "$CAL" --model opus; T agreement "$CAL"
```

`agreement` counts a pair as agreeing only when both orders picked Brian's choice (a tie or a flip
is a miss) and prints `trusted` only at 80% or more over at least 10 pairs. Not trusted: the
tournament may order candidates, never drop one Brian has not seen, and the report says
"judge not calibrated". Every new pick Brian makes between images goes into that file the same
day (images must stay on disk: copy them next to the concept round if they are build outputs).

## 6. To Brian

Hand the top 2 or 3 to whoever asked for the work (the orchestrator puts them on the status page's
"à décider" list; this skill publishes nothing): image paths side by side with the reference, each
with one line from the judges on why it won and where it lost, plus whether the judge is calibrated
and its agreement figure. Brian's pick is a new calibration verdict (step 5) and may change the
brief: write the new brief version.

Keep the round folder (`key.json`, verdicts, `raw-*/`) next to the concepts so the ranking can be
replayed with `T rank`. Two rounds where Brian rejects all finalists: stop, change the method
(brief, references, generator), and ask him with options.
