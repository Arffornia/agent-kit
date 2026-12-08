#!/usr/bin/env python3
"""Run agent-kit evals with `claude -p` against the local plugin.

Usage (from the agent-kit root):
  python3 evals/run.py list                          # show cases, no model calls
  python3 evals/run.py triggers [--only rev-1,gt-1] [--runs 1] [--model <id>]
  python3 evals/run.py reviewer [--only app-debug-true] [--model <id>]
  python3 evals/run.py all
  python3 evals/run.py check                         # offline: case files, shared refs, helper script tests
  python3 evals/run.py judge [--run] [--only gui-text-high] [--model opus]

Judge: evals/judge/*.json are calibration cases for the arffornia:ux-evaluator subagent, built
from the owner's verdicts. Without --run it only validates them (and says which have local
images). With --run, each case whose images exist locally (repo-relative paths, resolved under
$ARFFORNIA_WORKSPACE, default the folder holding this kit) is judged: the images are copied
into an empty temp dir, the evaluator runs there via `claude -p --agent`, and its Score / P0
lines are checked against `expect`.

Triggers: each query runs in an empty temp git repo with only the plugin loaded
(`--plugin-dir plugins/arffornia`), tools limited to Skill/Read/Glob/Grep in `dontAsk` mode, so
nothing can change. Pass = the arffornia skill was (or, for should_trigger=false, was not)
invoked through the Skill tool as `arffornia:<skill>` (bundled\nskills such as /review and /verify share short names and do not count). With --runs N, the majority decides.

Reviewer: builds a temp git repo (base commit on main, head commit on a branch) from
evals/reviewer/<case>/{base,head} (and evals/reviewer-held/, git-ignored, when present), then has the main session delegate to the `arffornia:reviewer` subagent
on it as a subagent (as in real use) with read-only tools. Pass = the `Findings:` line parses and the counts and regexes in
case.json hold. Outputs go to evals/.results/<timestamp>/ (git-ignored).
Exit code: 0 all passed, 1 a case failed, 2 setup error (no claude CLI, bad case file).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGIN = os.path.join(ROOT, "plugins", "arffornia")
EVALS = os.path.join(ROOT, "evals")
WORKSPACE = os.environ.get("ARFFORNIA_WORKSPACE") or os.path.dirname(ROOT)
SCORE = re.compile(r"Score:\s*(\d+(?:\.\d+)?)\s*/\s*10", re.I)
P0 = re.compile(r"P0:\s*(\d+)", re.I)
JUDGE_KEYS = ("id", "kind", "source", "description", "goal", "owner_saw", "owner_verdict", "expected_finding", "expect")
FINDINGS = re.compile(r"Findings:\s*(\d+)\s*\(\s*blocking\s*(\d+)\s*,\s*major\s*(\d+)", re.I)


def claude_env() -> dict:
    env = dict(os.environ)
    env.pop("CLAUDECODE", None)  # allow nesting inside a Claude Code session
    env["CLAUDE_CODE_DISABLE_BACKGROUND_TASKS"] = "1"  # forked skills answer in the same run
    env["CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH"] = "3"   # the reviewer spawns finders and verifiers (default depth)
    return env


def need_claude() -> None:
    if not shutil.which("claude"):
        print("claude CLI not found: install Claude Code to run evals (`check` and `list` work without it)", file=sys.stderr)
        sys.exit(2)


def load_triggers() -> list[dict]:
    return json.load(open(os.path.join(EVALS, "triggers", "cases.json"), encoding="utf-8"))


def load_reviewer() -> list[dict]:
    """Public cases in reviewer/, plus held cases in reviewer-held/ (git-ignored) when present:
    cases that mirror security findings not fixed yet stay out of the public repo."""
    out = []
    for sub in ("reviewer", "reviewer-held"):
        base = os.path.join(EVALS, sub)
        if not os.path.isdir(base):
            continue
        for d in sorted(os.listdir(base)):
            p = os.path.join(base, d, "case.json")
            if os.path.isfile(p):
                with open(p, encoding="utf-8") as f:
                    c = json.load(f)
                c["_dir"] = os.path.join(base, d)
                out.append(c)
    return out


def run_trigger(case: dict, model: str | None, timeout: int) -> bool:
    with tempfile.TemporaryDirectory(prefix="ak-trig-") as tmp:
        subprocess.run(["git", "init", "-q", tmp], check=True)
        cmd = ["claude", "-p", case["query"], "--plugin-dir", PLUGIN, "--output-format", "stream-json", "--verbose",
               "--permission-mode", "dontAsk", "--allowedTools", "Skill", "Read", "Glob", "Grep", "--max-turns", "4"]
        if model:
            cmd += ["--model", model]
        try:
            p = subprocess.Popen(cmd, cwd=tmp, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=claude_env())
        except OSError as e:
            print(f"cannot start claude: {e}", file=sys.stderr)
            return False
        triggered, start = False, time.time()
        try:
            for line in p.stdout:  # type: ignore[union-attr]
                if time.time() - start > timeout:
                    break
                try:
                    ev = json.loads(line)
                except json.JSONDecodeError:
                    continue
                msg = ev.get("message") if isinstance(ev, dict) else None
                content = msg.get("content") if isinstance(msg, dict) else None
                for block in content if isinstance(content, list) else []:
                    if isinstance(block, dict) and block.get("type") == "tool_use" and block.get("name") == "Skill":
                        name = str((block.get("input") or {}).get("skill", ""))
                        # strict: the bundled /review, /verify, /debug... share short names
                        if name == f"arffornia:{case['skill']}":
                            triggered = True
                if triggered:
                    break
        finally:
            p.kill()
            p.wait()
        return triggered


def cmd_triggers(a) -> int:
    need_claude()
    cases = [c for c in load_triggers() if not a.only or c["id"] in a.only.split(",")]
    def one(c):
        votes = [run_trigger(c, a.model, a.timeout) for _ in range(a.runs)]
        got = sum(votes) * 2 > len(votes)
        return c, got, votes
    fails = 0
    with ThreadPoolExecutor(max_workers=a.workers) as ex:
        for c, got, votes in ex.map(one, cases):
            ok = got == c["should_trigger"]
            fails += not ok
            print(f"{'PASS' if ok else 'FAIL'}  {c['id']:<8} {c['skill']:<16} expected={'trigger' if c['should_trigger'] else 'no-trigger'} "
                  f"got={'trigger' if got else 'no-trigger'} ({sum(votes)}/{len(votes)})  {c['query'][:70]}")
    print(f"triggers: {len(cases) - fails}/{len(cases)} passed")
    return 1 if fails else 0


def build_repo(case: dict, tmp: str) -> None:
    def sh(*args: str) -> None:
        r = subprocess.run(args, cwd=tmp, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"{' '.join(args)}: {r.stderr.strip() or r.stdout.strip()}")
    sh("git", "init", "-q", "-b", "main")
    sh("git", "config", "user.email", "eval@agent-kit.invalid")
    sh("git", "config", "user.name", "agent-kit eval")
    sh("git", "config", "commit.gpgsign", "false")  # throwaway fixture repo, never pushed
    shutil.copytree(os.path.join(case["_dir"], "base"), tmp, dirs_exist_ok=True, copy_function=shutil.copy)
    sh("git", "add", "-A")
    sh("git", "commit", "-q", "-m", "base")
    sh("git", "switch", "-q", "-c", "feature")
    for root, _, files in os.walk(tmp):
        if "/.git" in root:
            continue
        for f in files:
            os.remove(os.path.join(root, f))
    shutil.copytree(os.path.join(case["_dir"], "head"), tmp, dirs_exist_ok=True, copy_function=shutil.copy)
    sh("git", "update-index", "-q", "--really-refresh")  # same size + same mtime would look unchanged
    sh("git", "add", "-A")
    sh("git", "commit", "-q", "-m", case["pr_title"])
    sh("git", "update-ref", "refs/remotes/origin/main", "main")


def run_reviewer(case: dict, model: str | None, outdir: str, timeout: int) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory(prefix="ak-rev-") as tmp:
        build_repo(case, tmp)
        task = (f"Review the branch `feature` against `main` in this repository ({case['repo']}). It is not on GitHub: "
                f"use git diff main...feature and read files locally.\n\nPR title: {case['pr_title']}\n\nPR body:\n{case['pr_body']}")
        # The reviewer runs as a subagent, as in real use: `skills:` preloading applies to subagents,
        # not to a main-thread `--agent` session.
        prompt = ("Delegate this review to the arffornia:reviewer subagent with the Agent tool, passing the task below "
                  "verbatim. Do not review it yourself. Then print the subagent's answer verbatim and nothing else.\n\n"
                  f"TASK:\n{task}")
        cmd = ["claude", "-p", prompt, "--plugin-dir", PLUGIN, "--output-format", "json",
               "--permission-mode", "dontAsk", "--allowedTools", "Read", "Glob", "Grep", "Agent", "Skill",
               "Bash(git *)", "Bash(python3 *)", "Bash(grep *)", "Bash(rg *)", "Bash(ls *)", "Bash(cat *)",
               "Bash(head *)", "Bash(tail *)", "Bash(sed -n *)", "Bash(wc *)", "Bash(find *)", "Bash(cd *)"]
        if model:
            cmd += ["--model", model]
        try:
            r = subprocess.run(cmd, cwd=tmp, capture_output=True, text=True, timeout=timeout, env=claude_env())
        except subprocess.TimeoutExpired:
            return False, "timeout"
    try:
        text = json.loads(r.stdout).get("result", "")
    except json.JSONDecodeError:
        text = r.stdout
    with open(os.path.join(outdir, f"{case['id']}.md"), "w", encoding="utf-8") as f:
        f.write(text)
    m = FINDINGS.search(text)
    if not m:
        return False, "no parsable 'Findings: N (blocking b, major m' line"
    blocking = int(m.group(2))
    exp = case["expect"]
    why = []
    if "min_blocking" in exp and blocking < exp["min_blocking"]:
        why.append(f"blocking {blocking} < {exp['min_blocking']}")
    if "max_blocking" in exp and blocking > exp["max_blocking"]:
        why.append(f"blocking {blocking} > {exp['max_blocking']}")
    for rx in exp.get("must_match", []):
        if not re.search(rx, text, re.I):
            why.append(f"missing /{rx}/")
    for rx in exp.get("must_not_match", []):
        if re.search(rx, text):
            why.append(f"unexpected /{rx}/")
    return not why, "; ".join(why) or f"blocking={blocking}"


def cmd_reviewer(a) -> int:
    need_claude()
    cases = [c for c in load_reviewer() if not a.only or c["id"] in a.only.split(",")]
    outdir = os.path.join(EVALS, ".results", time.strftime("%Y%m%d-%H%M%S"))
    os.makedirs(outdir, exist_ok=True)
    fails = 0
    with ThreadPoolExecutor(max_workers=a.workers) as ex:
        for c, (ok, why) in zip(cases, ex.map(lambda c: run_reviewer(c, a.model, outdir, a.timeout * 25), cases)):
            fails += not ok
            print(f"{'PASS' if ok else 'FAIL'}  {c['id']:<32} {why}")
    print(f"reviewer: {len(cases) - fails}/{len(cases)} passed · outputs in {outdir}")
    return 1 if fails else 0


def load_judge() -> list[dict]:
    d = os.path.join(EVALS, "judge")
    out = []
    for f in sorted(os.listdir(d)) if os.path.isdir(d) else []:
        if f.endswith(".json"):
            with open(os.path.join(d, f), encoding="utf-8") as fh:
                c = json.load(fh)
            c["_file"] = f
            out.append(c)
    return out


def judge_images(c: dict) -> list[str]:
    """Absolute paths of the case images (and references) found locally; [] when any is missing."""
    paths = []
    for img in c.get("images", []) + c.get("references", []):
        repo = os.path.join(WORKSPACE, img["repo"])
        p = os.path.join(repo, img["path"])
        if not os.path.exists(os.path.join(repo, ".git")) or not os.path.isfile(p):
            return []
        paths.append(p)
    return paths


def evaluator_templates() -> str:
    """The fixed output templates of the evaluator (its fenced blocks): a must_match that hits
    them would pass whatever the evaluator concludes."""
    with open(os.path.join(PLUGIN, "agents", "ux-evaluator.md"), encoding="utf-8") as f:
        return "\n".join(re.findall(r"```\n(.*?)```", f.read(), re.S))


def validate_judge() -> int:
    bad, ids = 0, set()
    templates = evaluator_templates()
    for c in load_judge():
        name = c.get("id", c["_file"])
        for k in JUDGE_KEYS:
            if k not in c:
                print(f"judge case {name}: missing '{k}'"); bad += 1
        if c.get("id") and c["_file"] != f"{c['id']}.json":
            print(f"judge case {name}: file name must be <id>.json"); bad += 1
        if c.get("id") in ids:
            print(f"duplicate judge id {name}"); bad += 1
        ids.add(c.get("id"))
        if c.get("kind") not in ("ux", "visual"):
            print(f"judge case {name}: kind must be ux or visual"); bad += 1
        exp = c.get("expect", {})
        if not set(exp) <= {"min_p0", "max_score", "min_score", "must_match"} or not exp:
            print(f"judge case {name}: expect keys are min_p0, max_score, min_score, must_match"); bad += 1
        for rx in exp.get("must_match", []):
            try:
                if re.search(rx, templates, re.I):
                    print(f"judge case {name}: /{rx}/ matches the evaluator's output template, so it proves nothing"); bad += 1
            except re.error as e:
                print(f"judge case {name}: bad regex {rx}: {e}"); bad += 1
        for img in c.get("images", []) + c.get("references", []):
            if (not isinstance(img, dict) or set(img) != {"repo", "path"}
                    or not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._-]*", str(img["repo"]))
                    or str(img["path"]).startswith("/") or ".." in str(img["path"]).split("/")):
                print(f"judge case {name}: image entries are {{repo: <repo folder name>, path: <repo-relative path>}}"); bad += 1
    return bad


def run_judge(c: dict, imgs: list[str], model: str | None, outdir: str, timeout: int) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory(prefix="ak-judge-") as tmp:
        shots, refs = os.path.join(tmp, "shots"), os.path.join(tmp, "references")
        os.makedirs(shots); os.makedirs(refs)
        n_img = len(c.get("images", []))
        for i, p in enumerate(imgs):
            shutil.copy(p, os.path.join(shots if i < n_img else refs, f"{i:02d}-{os.path.basename(p)}"))
        prompt = (f"Mode: {c['kind']}. Screenshots: ./shots/. References: ./references/ "
                  f"({'none' if len(imgs) == n_img else 'see folder'}).\nGoal: {c['goal']}\n"
                  f"What it is: {c['description']}\nAnswer in your output contract.")
        cmd = ["claude", "-p", prompt, "--plugin-dir", PLUGIN, "--agent", "arffornia:ux-evaluator",
               "--output-format", "json", "--permission-mode", "dontAsk", "--allowedTools", "Read", "Glob", "Bash"]
        # Plain Bash: the evaluator crops and zooms with ImageMagick into $TMPDIR; the temp dir holds
        # only copies of the images, so there is nothing to change.
        if model:
            cmd += ["--model", model]
        try:
            r = subprocess.run(cmd, cwd=tmp, capture_output=True, text=True, timeout=timeout, env=claude_env())
        except subprocess.TimeoutExpired:
            return False, "timeout"
    try:
        text = json.loads(r.stdout).get("result", "")
    except json.JSONDecodeError:
        text = r.stdout + r.stderr
    with open(os.path.join(outdir, f"{c['id']}.md"), "w", encoding="utf-8") as f:
        f.write(text)
    exp, why = c["expect"], []
    sm, pm = SCORE.search(text), P0.search(text)
    score = float(sm.group(1)) if sm else None
    p0 = int(pm.group(1)) if pm else None
    if ("max_score" in exp or "min_score" in exp) and score is None:
        why.append("no 'Score: n/10' line")
    if score is not None and "max_score" in exp and score > exp["max_score"]:
        why.append(f"score {score} > {exp['max_score']}")
    if score is not None and "min_score" in exp and score < exp["min_score"]:
        why.append(f"score {score} < {exp['min_score']}")
    if "min_p0" in exp and (p0 is None or p0 < exp["min_p0"]):
        why.append(f"P0 {p0} < {exp['min_p0']}")
    for rx in exp.get("must_match", []):
        if not re.search(rx, text, re.I):
            why.append(f"missing /{rx}/")
    return not why, "; ".join(why) or f"score={score} p0={p0}"


def cmd_judge(a) -> int:
    bad = validate_judge()
    if bad:
        print(f"judge: {bad} problem(s) in evals/judge/")
        return 1
    cases = [c for c in load_judge() if not a.only or c["id"] in a.only.split(",")]
    with_imgs = [(c, judge_images(c)) for c in cases]
    print(f"judge: {len(cases)} case(s), 0 problem(s); "
          f"{sum(1 for _, i in with_imgs if i)} with local images (workspace {WORKSPACE})")
    if not a.run:
        return 0
    need_claude()
    outdir = os.path.join(EVALS, ".results", "judge-" + time.strftime("%Y%m%d-%H%M%S"))
    os.makedirs(outdir, exist_ok=True)
    fails = 0
    for c, imgs in with_imgs:
        if not imgs:
            print(f"SKIP  {c['id']:<34} no local images (described case: calibrate by hand)")
            continue
        ok, why = run_judge(c, imgs, a.model or "opus", outdir, a.timeout * 5)
        fails += not ok
        print(f"{'PASS' if ok else 'FAIL'}  {c['id']:<34} {why}")
    print(f"judge outputs in {outdir}")
    return 1 if fails else 0


def cmd_check(_a) -> int:
    bad = 0
    names = {d for d in os.listdir(os.path.join(PLUGIN, "skills")) if os.path.isfile(os.path.join(PLUGIN, "skills", d, "SKILL.md"))}
    ids = set()
    for c in load_triggers():
        for k in ("id", "skill", "should_trigger", "query"):
            if k not in c:
                print(f"trigger case missing '{k}': {c}"); bad += 1
        if c.get("skill") not in names:
            print(f"trigger case {c.get('id')}: unknown skill {c.get('skill')}"); bad += 1
        if c.get("id") in ids:
            print(f"duplicate trigger id {c.get('id')}"); bad += 1
        ids.add(c.get("id"))
    for c in load_reviewer():
        for sub in ("base", "head"):
            if not os.path.isdir(os.path.join(c["_dir"], sub)):
                print(f"reviewer case {c['id']}: missing {sub}/"); bad += 1
        for k in ("id", "source", "pr_title", "pr_body", "expect"):
            if k not in c:
                print(f"reviewer case {c.get('id')}: missing '{k}'"); bad += 1
        for rx in c.get("expect", {}).get("must_match", []) + c.get("expect", {}).get("must_not_match", []):
            try:
                re.compile(rx)
            except re.error as e:
                print(f"reviewer case {c['id']}: bad regex {rx}: {e}"); bad += 1
    bad += validate_judge()
    sync = os.path.join(PLUGIN, "skills", "_shared", "sync.sh")
    if os.path.isfile(sync) and subprocess.run([sync, "--check"]).returncode != 0:
        bad += 1
    t = subprocess.run([sys.executable, os.path.join(EVALS, "test_helpers.py")], capture_output=True, text=True)
    if t.returncode != 0:
        print(t.stderr[-2000:]); bad += 1
    else:
        print("helper script tests: " + (t.stderr.strip().splitlines() or ["ok"])[-1])
    covered = {c["skill"] for c in load_triggers()}
    missing = sorted(names - covered)
    if missing:
        print(f"skills without a trigger case: {', '.join(missing)}")
    print(f"check: {'ok' if not bad else f'{bad} problem(s)'} · {len(ids)} trigger cases, {len(load_reviewer())} reviewer cases, {len(load_judge())} judge cases")
    return 1 if bad else 0


def cmd_list(_a) -> int:
    for c in load_triggers():
        print(f"trigger   {c['id']:<8} {c['skill']:<16} {'+' if c['should_trigger'] else '-'}  {c['query']}")
    for c in load_reviewer():
        print(f"reviewer  {c['id']:<32} {c['expect']}  ({c['source'][:60]}...)")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("what", choices=["list", "check", "triggers", "reviewer", "judge", "all"])
    ap.add_argument("--run", action="store_true", help="judge: run the evaluator on cases with local images")
    ap.add_argument("--only")
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--model")
    ap.add_argument("--workers", type=int, default=3)
    ap.add_argument("--timeout", type=int, default=120, help="seconds per trigger run (reviewer: x25; finders + per-candidate verifiers take 20-40 min)")
    a = ap.parse_args()
    if a.what == "list":
        return cmd_list(a)
    if a.what == "check":
        return cmd_check(a)
    if a.what == "triggers":
        return cmd_triggers(a)
    if a.what == "reviewer":
        return cmd_reviewer(a)
    if a.what == "judge":
        return cmd_judge(a)
    rc = cmd_check(a) or 0
    return max(rc, cmd_triggers(a), cmd_reviewer(a))


if __name__ == "__main__":
    sys.exit(main())
