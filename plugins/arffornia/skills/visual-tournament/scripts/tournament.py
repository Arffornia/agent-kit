#!/usr/bin/env python3
"""Pairwise visual tournament: blind schedule, isolated judge calls, Bradley-Terry ranking, bias and
calibration reports. Standard library only, deterministic with --seed.

  tournament.py schedule DIR [--reference REF] [--goal TEXT] [--criteria FILE] [--kind asset|ui] [--seed N] NAME=IMG ...
  tournament.py schedule DIR --calibration FILE [--workspace WS] [--only id,id] [--seed N]
  tournament.py judge DIR [--model opus] [--parallel 3] [--timeout 900]   # needs the claude CLI
  tournament.py rank DIR [--verdicts FILE] [--top 3] [--json]
  tournament.py agreement DIR [--verdicts FILE] [--threshold 0.8] [--min-pairs 10] [--json]
  tournament.py validate FILE [--workspace WS]

schedule writes DIR/key.json (who is who: the orchestrator's file, never shown to a judge) and one folder
per judge call, DIR/jobs/<random>/, holding the two images under random names, the optional reference and
prompt.md. Every pair is scheduled in both orders, each order a separate job.
judge copies each job folder alone into an empty temp dir and runs one fresh `claude -p --agent
arffornia:ux-evaluator` there, so no call sees another order, a candidate id or the key. Verdicts go to
DIR/verdicts-<model>.json ({job: "A" | "B" | "tie" | "unknown"}); a rerun only judges missing jobs.
rank and agreement read the key and a verdicts file and never call a model.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import itertools
import json
import math
import os
import random
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PLUGIN = Path(__file__).resolve().parents[3]
VERDICTS = ("A", "B", "tie")
CORE_CRITERIA = {
    "asset": [
        "Silhouette readable at normal game distance",
        "Material, palette and texture coherence (and with the reference, if any)",
        "Detail density: rich but not noisy",
        "No artifacts: melted shapes, stray text, broken perspective, leftovers",
    ],
    "ui": [
        "Clear hierarchy: the eye goes to the main action first",
        "Text readable, aligned and centred in its boxes; nothing cut or overlapping",
        "Consistent with the game's art direction (and with the reference, if any)",
        "Calm: no clutter, glow or decoration that competes with the content",
    ],
}
GOAL_CRITERION = "Fits the goal and the brief's acceptance criteria"
WINNER_RE = re.compile(r"^[\s>#*_`-]*(?:overall\s+)?winner\s*[*_`]*\s*[:\u2013\u2014-]\s*[*_`]*\s*(?:image\s+)?(A|B|tie)\b(?!\s*\|\s*B\b)",
                       re.I | re.M)
BIAS_LIMIT = 0.2


def die(msg: str) -> None:
    print(f"tournament: {msg}", file=sys.stderr)
    sys.exit(2)


def load_json(path: Path) -> dict:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        die(f"{path} not found")
    except json.JSONDecodeError as e:
        die(f"{path}: {e}")
    raise AssertionError


def write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data, indent=1, sort_keys=True) + "\n", encoding="utf-8")


# ---------------------------------------------------------------- schedule

def build_prompt(img_a: str, img_b: str, ref: str | None, goal: str, criteria: list[str]) -> str:
    lines = [
        "Mode: pair",
        "Two candidate images for the same brief. The file names and the order are random; the order means",
        "nothing, so do not favour the first image. Open every file with Read before judging.",
        f"Image A: {img_a}",
        f"Image B: {img_b}",
        f"Reference (an approved asset of the same kind, to anchor style and quality): {ref}" if ref
        else "Reference: none",
        f"Goal: {goal or 'not given: judge as the owner would judge a concept for this game'}",
        "Criteria:",
        *[f"- {c}" for c in criteria],
        "",
        "For each criterion answer A, B, tie or unknown with one line of visible evidence.",
        "Then end with exactly one line: `Winner: A`, `Winner: B` or `Winner: tie`.",
    ]
    return "\n".join(lines) + "\n"


def schedule_jobs(pairs: list[tuple[str, str, str]], images: dict[str, Path], ref: Path | None,
                  goal: str, criteria: list[str], out: Path, rng: random.Random) -> dict:
    """pairs: (pair_id, x, y). Each pair becomes two jobs, (x, y) and (y, x), in shuffled order."""
    jobs_dir = out / "jobs"
    jobs_dir.mkdir(parents=True, exist_ok=True)
    orders = [(pid, x, y) for pid, a, b in pairs for x, y in ((a, b), (b, a))]
    rng.shuffle(orders)
    used: set[str] = set()

    def token() -> str:
        while True:
            t = "%08x" % rng.getrandbits(32)
            if t not in used:
                used.add(t)
                return t

    jobs = {}
    for pid, first, second in orders:
        job = token()
        d = jobs_dir / job
        d.mkdir()
        names = []
        for name in (first, second):
            fn = token() + images[name].suffix.lower()
            shutil.copyfile(images[name], d / fn)
            names.append(fn)
        ref_fn = None
        if ref:
            ref_fn = token() + ref.suffix.lower()
            shutil.copyfile(ref, d / ref_fn)
        (d / "prompt.md").write_text(build_prompt(names[0], names[1], ref_fn, goal, criteria), encoding="utf-8")
        jobs[job] = {"pair": pid, "A": first, "B": second}
    return jobs


def resolve(entry: dict, workspace: str) -> Path:
    return Path(workspace) / entry["repo"] / entry["path"]


def workspace_for(calibration: str, given: str | None) -> str:
    """The folder holding the Arffornia repos: --workspace, else $ARFFORNIA_WORKSPACE, else the parent of the
    agent-kit checkout the calibration file sits in (evals/judge-pairs/<file>). Not the script's own location:
    the installed plugin lives in the plugin cache, far from the repos."""
    if given or os.environ.get("ARFFORNIA_WORKSPACE"):
        return given or os.environ["ARFFORNIA_WORKSPACE"]
    p = Path(calibration).resolve()
    if p.parent.name != "judge-pairs" or p.parents[1].name != "evals":
        die(f"{calibration} is not in <agent-kit>/evals/judge-pairs/: pass --workspace (the folder holding the repos)")
    return str(p.parents[3])


def cmd_schedule(a) -> int:
    out = Path(a.dir)
    if (out / "key.json").exists() or ((out / "jobs").exists() and any((out / "jobs").iterdir())):
        die(f"{out} already holds a round: use a new folder per round")
    seed = a.seed if a.seed is not None else secrets.randbits(32)
    rng = random.Random(seed)
    brief = [GOAL_CRITERION]
    if a.criteria:
        brief = [l.strip().lstrip("-* ").strip() for l in Path(a.criteria).read_text(encoding="utf-8").splitlines()
                 if l.strip()]
    criteria = brief + CORE_CRITERIA[a.kind]
    if a.calibration:
        if a.candidates or a.reference:
            die("--calibration takes no candidates and no --reference (each verdict carries its own)")
        cal = load_json(Path(a.calibration))
        a.workspace = workspace_for(a.calibration, a.workspace)
        errs = validate_calibration(cal, a.workspace)
        if errs:
            die("calibration set invalid:\n  " + "\n  ".join(errs))
        verdicts = [v for v in cal["verdicts"] if not a.only or v["id"] in a.only.split(",")]
        out.mkdir(parents=True, exist_ok=True)
        jobs = {}
        for v in verdicts:
            images = {"owner_pick": resolve(v["winner"], a.workspace), "other": resolve(v["loser"], a.workspace)}
            ref = resolve(v["reference"], a.workspace) if v.get("reference") else None
            crit = (v.get("criteria") or [GOAL_CRITERION]) + CORE_CRITERIA[v.get("kind", "asset")]
            jobs.update(schedule_jobs([(v["id"], "owner_pick", "other")], images, ref, v.get("goal", ""), crit, out, rng))
        key = {"mode": "calibration", "seed": seed, "source": str(Path(a.calibration).resolve()),
               "verdicts": [v["id"] for v in verdicts], "jobs": jobs}
    else:
        images = {}
        for spec in a.candidates:
            name, _, path = spec.partition("=")
            if not name or not path:
                die(f"candidate '{spec}' is not NAME=IMAGE")
            if name in images:
                die(f"duplicate candidate name {name}")
            p = Path(path)
            if not p.is_file():
                die(f"{p} not found")
            images[name] = p
        if len(images) < 2:
            die("need at least 2 candidates")
        ref = Path(a.reference) if a.reference else None
        if ref and not ref.is_file():
            die(f"{ref} not found")
        pairs = [(f"{x}|{y}", x, y) for x, y in itertools.combinations(sorted(images), 2)]
        jobs = schedule_jobs(pairs, images, ref, a.goal or "", criteria, out, rng)
        key = {"mode": "tournament", "seed": seed, "candidates": {n: str(p.resolve()) for n, p in images.items()},
               "reference": str(ref.resolve()) if ref else None, "jobs": jobs}
    write_json(out / "key.json", key)
    print(f"{len(jobs)} judge jobs ({len(jobs) // 2} pairs x 2 orders) in {out / 'jobs'}; key: {out / 'key.json'} (seed {seed})")
    if key["mode"] == "tournament" and not key["reference"]:
        print("no reference: give one approved asset of the SAME kind, or the judge has no anchor")
    return 0


# ---------------------------------------------------------------- judge

def parse_winner(text: str) -> str:
    found = WINNER_RE.findall(text or "")
    if not found:
        return "unknown"
    w = found[-1]
    return "tie" if w.lower() == "tie" else w.upper()


def claude_env() -> dict:
    env = dict(os.environ)
    env.pop("CLAUDECODE", None)
    env["CLAUDE_CODE_DISABLE_BACKGROUND_TASKS"] = "1"
    return env


def judge_one(job_dir: Path, model: str, timeout: int) -> tuple[str, str]:
    with tempfile.TemporaryDirectory(prefix="vt-judge-") as tmp:
        for f in job_dir.iterdir():
            shutil.copyfile(f, Path(tmp) / f.name)
        prompt = (Path(tmp) / "prompt.md").read_text(encoding="utf-8")
        cmd = ["claude", "-p", prompt, "--plugin-dir", str(PLUGIN), "--agent", "arffornia:ux-evaluator",
               "--output-format", "json", "--permission-mode", "dontAsk", "--allowedTools", "Read", "Glob", "Bash",
               "--settings", json.dumps({"disableAllHooks": True}), "--model", model]
        # Bash: the evaluator crops and zooms with ImageMagick; the temp dir holds only this job's copies.
        # No hooks: a Stop hook's follow-up turn replaces the verdict in `result` (seen on the first run).
        try:
            r = subprocess.run(cmd, cwd=tmp, capture_output=True, text=True, timeout=timeout, env=claude_env())
        except subprocess.TimeoutExpired:
            return "unknown", "timeout"
    try:
        text = json.loads(r.stdout).get("result", "")
    except json.JSONDecodeError:
        text = r.stdout + r.stderr
    return parse_winner(text), text


def cmd_judge(a) -> int:
    if not shutil.which("claude"):
        die("claude CLI not found")
    out = Path(a.dir)
    key = load_json(out / "key.json")
    vpath = out / f"verdicts-{a.model}.json"
    verdicts = load_json(vpath) if vpath.exists() else {}
    todo = [j for j in key["jobs"] if verdicts.get(j) not in VERDICTS]
    raw = out / f"raw-{a.model}"
    raw.mkdir(exist_ok=True)
    print(f"judging {len(todo)} of {len(key['jobs'])} jobs with {a.model}, {a.parallel} at a time")
    with concurrent.futures.ThreadPoolExecutor(max_workers=a.parallel) as pool:
        futs = {pool.submit(judge_one, out / "jobs" / j, a.model, a.timeout): j for j in todo}
        for f in concurrent.futures.as_completed(futs):
            j = futs[f]
            w, text = f.result()
            verdicts[j] = w
            (raw / f"{j}.md").write_text(text, encoding="utf-8")
            write_json(vpath, verdicts)
            print(f"  {j}: {w}")
    unknown = sum(1 for j in key["jobs"] if verdicts.get(j) not in VERDICTS)
    print(f"verdicts: {vpath}" + (f" ({unknown} unknown: rerun to retry)" if unknown else ""))
    return 1 if unknown else 0


# ---------------------------------------------------------------- analysis

def pair_orders(key: dict, verdicts: dict) -> dict[str, list[dict]]:
    by_pair: dict[str, list[dict]] = {}
    for job, j in sorted(key["jobs"].items()):
        by_pair.setdefault(j["pair"], []).append({"job": job, "A": j["A"], "B": j["B"], "verdict": verdicts.get(job, "unknown")})
    return by_pair


def winner_name(o: dict) -> str | None:
    return o[o["verdict"]] if o["verdict"] in ("A", "B") else None


def bias_report(by_pair: dict[str, list[dict]]) -> dict:
    """A pair is 'flipped' when the two orders each picked a different candidate: the judge followed the
    position, not the image. first_pick_rate is the share of decided verdicts that chose image A."""
    flipped, complete, decided, first = [], 0, 0, 0
    for pid, orders in sorted(by_pair.items()):
        vs = [o["verdict"] for o in orders]
        decided += sum(v in ("A", "B") for v in vs)
        first += vs.count("A")
        if len(orders) == 2 and all(v in VERDICTS for v in vs):
            complete += 1
            w = [winner_name(o) for o in orders]
            if w[0] and w[1] and w[0] != w[1]:
                flipped.append({"pair": pid, "position": "first" if vs == ["A", "A"] else "second"})
    rate = len(flipped) / complete if complete else 0.0
    return {"pairs_complete": complete, "flipped": flipped, "flip_rate": round(rate, 3),
            "first_pick_rate": round(first / decided, 3) if decided else None,
            "position_biased": rate > BIAS_LIMIT}


def bradley_terry(games: list[tuple[str, str, float]], cands: list[str], prior: float = 0.5,
                  iters: int = 500) -> dict[str, float]:
    """games: (i, j, score of i), score 1 win, 0.5 tie, 0 loss. MM algorithm (Hunter 2004). `prior` adds that
    many pseudo-games per candidate, drawn against a virtual opponent of strength 1, so an unbeaten candidate
    keeps a finite strength. Strengths are normalised to geometric mean 1."""
    wins = {c: prior / 2 for c in cands}
    n: dict[tuple[str, str], float] = {}
    for i, j, s in games:
        wins[i] += s
        wins[j] += 1 - s
        n[(i, j)] = n.get((i, j), 0) + 1
        n[(j, i)] = n.get((j, i), 0) + 1
    p = {c: 1.0 for c in cands}
    for _ in range(iters):
        new = {}
        for i in cands:
            denom = prior / (p[i] + 1.0)
            denom += sum(n.get((i, j), 0) / (p[i] + p[j]) for j in cands if j != i)
            new[i] = max(wins[i], 1e-9) / denom if denom else p[i]
        g = math.exp(sum(math.log(v) for v in new.values()) / len(new))
        p = {c: v / g for c, v in new.items()}
    return p


def games_of(by_pair: dict[str, list[dict]]) -> list[tuple[str, str, float]]:
    g = []
    for orders in by_pair.values():
        for o in orders:
            if o["verdict"] == "A":
                g.append((o["A"], o["B"], 1.0))
            elif o["verdict"] == "B":
                g.append((o["A"], o["B"], 0.0))
            elif o["verdict"] == "tie":
                g.append((o["A"], o["B"], 0.5))
    return g


def rank(key: dict, verdicts: dict, top: int = 3, boots: int = 1000, seed: int = 0) -> dict:
    by_pair = pair_orders(key, verdicts)
    cands = sorted(key["candidates"])
    games = games_of(by_pair)
    s = bradley_terry(games, cands)
    order = sorted(cands, key=lambda c: (-s[c], c))
    # Confidence: bootstrap the games within each pair (both orders) and count how often each candidate
    # lands first and in the top k.
    rng = random.Random(seed)
    per_pair = [games_of({pid: o}) for pid, o in by_pair.items()]
    first = {c: 0 for c in cands}
    in_top = {c: 0 for c in cands}
    ranks: dict[str, list[int]] = {c: [] for c in cands}
    for _ in range(boots):
        sample = [g[rng.randrange(len(g))] for g in per_pair if g for _ in g]
        bs = bradley_terry(sample, cands, iters=100)
        o = sorted(cands, key=lambda c: (-bs[c], rng.random()))
        first[o[0]] += 1
        for k, c in enumerate(o):
            ranks[c].append(k + 1)
            if k < top:
                in_top[c] += 1
    score = {c: 0.0 for c in cands}
    played = {c: 0 for c in cands}
    for i, j, x in games:
        score[i] += x
        score[j] += 1 - x
        played[i] += 1
        played[j] += 1
    rows = []
    for k, c in enumerate(order):
        r = sorted(ranks[c])
        rows.append({"rank": k + 1, "candidate": c, "strength": round(s[c], 3),
                     "score": f"{score[c]:g}/{played[c]}", "p_first": round(first[c] / boots, 2),
                     "p_top": round(in_top[c] / boots, 2),
                     "rank_90": [r[int(0.05 * (boots - 1))], r[int(0.95 * (boots - 1))]]})
    unknown = sorted(j for j in key["jobs"] if verdicts.get(j) not in VERDICTS)
    return {"ranking": rows, "top": top, "bias": bias_report(by_pair), "unknown_jobs": unknown,
            "pairs": {pid: [(o["A"], o["B"], o["verdict"]) for o in orders] for pid, orders in sorted(by_pair.items())}}


def wilson(k: int, n: int, z: float = 1.96) -> tuple[float, float]:
    if n == 0:
        return 0.0, 1.0
    p = k / n
    d = 1 + z * z / n
    c = p + z * z / (2 * n)
    m = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    return max(0.0, (c - m) / d), min(1.0, (c + m) / d)


def agreement(key: dict, verdicts: dict, threshold: float = 0.8, min_pairs: int = 10) -> dict:
    """Judge-owner agreement on calibration pairs. The judge's call on a pair is the candidate both orders
    picked; a tie, an unknown or a flip is not agreement. `agreement` counts those as misses, which is the
    number the trust gate uses; `decided_agreement` is over the pairs the judge decided."""
    by_pair = pair_orders(key, verdicts)
    rows, agree, decided = [], 0, 0
    for pid, orders in sorted(by_pair.items()):
        w = [winner_name(o) for o in orders]
        call = w[0] if len(w) == 2 and w[0] and w[0] == w[1] else None
        decided += call is not None
        agree += call == "owner_pick"
        rows.append({"id": pid, "judge": call or ("flip" if all(w) else "tie/unknown"),
                     "agrees": call == "owner_pick", "orders": [o["verdict"] for o in orders]})
    n = len(rows)
    rate = agree / n if n else 0.0
    lo, hi = wilson(agree, n)
    if n < min_pairs:
        trust = f"not trusted: {n} pairs, need {min_pairs}"
    elif rate < threshold:
        trust = f"not trusted: agreement {rate:.0%} < {threshold:.0%}"
    else:
        trust = "trusted"
    return {"pairs": n, "agree": agree, "agreement": round(rate, 3), "ci95": [round(lo, 3), round(hi, 3)],
            "decided": decided, "decided_agreement": round(agree / decided, 3) if decided else None,
            "threshold": threshold, "min_pairs": min_pairs, "trust": trust,
            "bias": bias_report(by_pair), "rows": rows}


def pick_verdicts(out: Path, given: str | None) -> dict:
    if given:
        p = Path(given)
        return load_json(out / p if not p.is_absolute() and (out / p).exists() else p)
    found = sorted(out.glob("verdicts-*.json"))
    if len(found) != 1:
        die(f"{len(found)} verdicts-*.json files in {out}: pass --verdicts")
    return load_json(found[0])


def cmd_rank(a) -> int:
    out = Path(a.dir)
    key = load_json(out / "key.json")
    if key["mode"] != "tournament":
        die("this is a calibration run: use `agreement`")
    r = rank(key, pick_verdicts(out, a.verdicts), a.top, seed=key.get("seed", 0))
    if a.json:
        print(json.dumps(r, indent=1))
        return 0
    for pid, orders in r["pairs"].items():
        print(f"{pid}: " + ", ".join(f"[{x} | {y}] -> {v}" for x, y, v in orders))
    b = r["bias"]
    print(f"\nposition bias: {len(b['flipped'])}/{b['pairs_complete']} pairs flipped with the order "
          f"(first image picked {b['first_pick_rate']}){' -> POSITION-BIASED, do not trust this ranking' if b['position_biased'] else ''}")
    for f in b["flipped"]:
        print(f"  flipped: {f['pair']} (picked the {f['position']} image both times)")
    if r["unknown_jobs"]:
        print(f"unknown verdicts: {len(r['unknown_jobs'])} (rerun judge)")
    print(f"\nBradley-Terry ranking (p_first / p_top{r['top']} / 90% rank range from 1000 bootstraps):")
    for row in r["ranking"]:
        lo, hi = row["rank_90"]
        print(f"  {row['rank']}. {row['candidate']}: strength {row['strength']}, score {row['score']}, "
              f"p_first {row['p_first']}, p_top{r['top']} {row['p_top']}, rank {lo}-{hi}")
    return 0


def cmd_agreement(a) -> int:
    out = Path(a.dir)
    key = load_json(out / "key.json")
    if key["mode"] != "calibration":
        die("this is a tournament run: use `rank`")
    r = agreement(key, pick_verdicts(out, a.verdicts), a.threshold, a.min_pairs)
    if a.json:
        print(json.dumps(r, indent=1))
        return 0
    for row in r["rows"]:
        print(f"  {'ok ' if row['agrees'] else 'MISS'} {row['id']}: judge {row['judge']} (orders {row['orders']})")
    print(f"\nagreement {r['agree']}/{r['pairs']} = {r['agreement']:.0%} (95% CI {r['ci95'][0]:.0%}-{r['ci95'][1]:.0%}); "
          f"on decided pairs {r['decided_agreement']}; flips {len(r['bias']['flipped'])}")
    print(f"judge: {r['trust']}")
    return 0


# ---------------------------------------------------------------- calibration set

def validate_calibration(cal: dict, workspace: str | None, need_images: bool = True) -> list[str]:
    errs = []
    if not isinstance(cal.get("verdicts"), list):
        return ["top level needs a 'verdicts' list"]
    ids = set()
    for i, v in enumerate(cal["verdicts"]):
        vid = v.get("id", f"#{i}")
        for k in ("id", "date", "subject", "source", "winner", "loser"):
            if k not in v:
                errs.append(f"{vid}: missing '{k}'")
        if v.get("kind", "asset") not in CORE_CRITERIA:
            errs.append(f"{vid}: kind must be one of {sorted(CORE_CRITERIA)}")
        if vid in ids:
            errs.append(f"duplicate id {vid}")
        ids.add(vid)
        for role in ("winner", "loser", "reference"):
            e = v.get(role)
            if e is None:
                continue
            if not isinstance(e, dict) or set(e) != {"repo", "path"}:
                errs.append(f"{vid}: {role} must be {{repo, path}}")
            elif need_images and workspace and not resolve(e, workspace).is_file():
                errs.append(f"{vid}: {role} image not found: {resolve(e, workspace)}")
    return errs


def cmd_validate(a) -> int:
    cal = load_json(Path(a.file))
    ws = workspace_for(a.file, a.workspace)
    ws = ws if Path(ws).is_dir() else None
    errs = validate_calibration(cal, ws, need_images=False)
    missing = validate_calibration(cal, ws) if ws and not errs else []
    for e in errs:
        print(e)
    n = len(cal.get("verdicts", []))
    print(f"calibration set: {n} verdicts, {len(errs)} problem(s)"
          + (f", {len(missing)} image(s) missing under {ws}" if missing else ""))
    return 1 if errs else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("schedule")
    s.add_argument("dir")
    s.add_argument("candidates", nargs="*", metavar="NAME=IMAGE")
    s.add_argument("--reference")
    s.add_argument("--goal")
    s.add_argument("--criteria", help="file, one acceptance criterion per line (from the brief)")
    s.add_argument("--kind", choices=sorted(CORE_CRITERIA), default="asset", help="core criteria set")
    s.add_argument("--calibration", help="owner verdicts JSON: schedule a calibration run instead")
    s.add_argument("--only", help="calibration ids to keep, comma-separated")
    s.add_argument("--workspace", help="folder holding the Arffornia repos (default: $ARFFORNIA_WORKSPACE, else "
                   "the parent of the agent-kit checkout holding the calibration file)")
    s.add_argument("--seed", type=int)
    j = sub.add_parser("judge")
    j.add_argument("dir")
    j.add_argument("--model", default="opus")
    j.add_argument("--parallel", type=int, default=3)
    j.add_argument("--timeout", type=int, default=900)
    r = sub.add_parser("rank")
    r.add_argument("dir")
    r.add_argument("--verdicts")
    r.add_argument("--top", type=int, default=3)
    r.add_argument("--json", action="store_true")
    g = sub.add_parser("agreement")
    g.add_argument("dir")
    g.add_argument("--verdicts")
    g.add_argument("--threshold", type=float, default=0.8)
    g.add_argument("--min-pairs", type=int, default=10)
    g.add_argument("--json", action="store_true")
    v = sub.add_parser("validate")
    v.add_argument("file")
    v.add_argument("--workspace")
    a = ap.parse_args()
    return {"schedule": cmd_schedule, "judge": cmd_judge, "rank": cmd_rank, "agreement": cmd_agreement,
            "validate": cmd_validate}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
