---
name: mc-zone-build
description: "Design and build a Minecraft zone (spawn area, event arena, boss lair, market) like a skilled human builder with the Arffornia_Mods tools/build pipeline: Python DSL, generated structure tiles, automatic lighting, checks, in-game preview screenshots, and the op command to place it on a server. Use when asked to build or change a zone, the spawn, or any structure players walk in."
paths:
  - "**/tools/build/**"
  - "**/arffornia_zone/**"
  - "**/structure/zone/**"
---

# Build a zone

Pipeline in Arffornia_Mods (merged 2026-12-08, PR #148). First zone: `station` (the spawn,
"Arffornia Station": a spaceport at the foot of a Space Elevator tether, 5 branches).

## Loop

1. Read `tools/build/BUILD_RULES.md` (builder craft: wall depth, palette 3-5 blocks + accent,
   overhangs, framing, scale, hidden light) and the HUB rules of the `mc-ux-gate` rulebook
   (landmark in view from spawn, at most 5 branches, guide within 12 blocks, safe zone, walk
   distances).
2. Write or edit `tools/build/zones/<zone>.py` with the DSL (`tools/build/dsl.py`). Art direction:
   dark industrial (deepslate, blackstone, basalt, tuff, iron, dark glass) with orange accents
   (copper, orange terracotta, shroomlight) about 5 % of blocks. Vanilla blocks only.
3. `python3 tools/build/plan.py <zone>` for a quick top view without the game.
4. `make zone ZONE=<zone>`: generates, auto-lights until nothing can spawn, writes 48-block tiles
   and the manifest (spawn, slots, branches, cameras), runs `check.py` (exit 1 on P0).
5. `timeout 25m flock <lock> nix develop -c make zone-preview ZONE=<zone>` (see `mc-ux-gate` for
   the lock and display rules). Read every PNG in `build/<zone>-preview/` and `audit.txt`.
6. Hand the preview screenshots (every camera, the goal of the zone, Brian's reference picks)
   to the `arffornia:ux-evaluator` subagent; never grade the zone yourself. Pass: no P0 and
   7/10 or more. Two rounds below 7/10: stop, change the method, ask Brian with 2-3 options
   (`references/visual-evaluation.md`).
7. Keep v1 and final screenshots and the evaluator verdicts for the PR.

## Known limits (2026-12-08)

- `check.py` treats slabs and stairs as blocking light: trust the in-game `audit.txt`.
- Zone edges show as a square from the air: blend corners into terrain.
- Place on a server only with Brian's go: `/arffornia zone place arffornia:<zone> <x y z> [setspawn]`
  (op 3), then `/arffornia zone slots ...` for where the gate, NPCs, stalls and crates go.
  Take a world backup first.

Report per [references/reporting.md](references/reporting.md).
