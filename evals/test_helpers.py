#!/usr/bin/env python3
"""Offline tests for the deterministic skill helpers (no network, no model calls).

  python3 evals/test_helpers.py        # or: python3 -m unittest evals/test_helpers.py
Network-backed commands (modpack.py resolve, prio.py, merged_prs.py, timeline.py) are tested on
their offline paths only.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SK = os.path.join(ROOT, "plugins", "arffornia", "skills")


def run(script: str, *args: str, cwd: str | None = None) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, os.path.join(SK, script), *args], cwd=cwd, capture_output=True, text=True)


def write(base: str, rel: str, text: str) -> None:
    p = os.path.join(base, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as f:
        f.write(textwrap.dedent(text))


class Tmp(unittest.TestCase):
    def setUp(self) -> None:
        self.d = tempfile.mkdtemp(prefix="ak-test-")

    def tearDown(self) -> None:
        shutil.rmtree(self.d, ignore_errors=True)


class RiskRouter(Tmp):
    def test_risk_yml_levels_and_skip(self):
        write(self.d, "risk.yml", """\
            levels:
              high: {paths: ["**/network/**"], why: "client input"}
              medium: {paths: ["src/**"]}
            low: ["docs/**"]
            skip: ["**/*.lock"]
            """)
        r = run("review/scripts/risk.py", "--json", "src/a/network/P.java", "src/x.js", "docs/a.md", "y.lock", cwd=self.d)
        out = json.loads(r.stdout)
        levels = {f["path"]: f["level"] for f in out["files"]}
        self.assertEqual(levels, {"src/a/network/P.java": "high", "src/x.js": "medium", "docs/a.md": "low", "y.lock": "skip"})
        self.assertEqual(out["overall"], "high")

    def test_defaults_without_risk_yml(self):
        r = run("review/scripts/risk.py", "--json", "docs/readme.md", cwd=self.d)
        out = json.loads(r.stdout)
        self.assertIn("built-in", out["source"])
        self.assertEqual(out["overall"], "low")

    def test_template_shape_first_match_and_security(self):
        write(self.d, "risk.yml", """\
            version: 1
            default: standard
            rules:
              - {name: network-boundary, depth: deep, security: true, paths: ["**/network/**"]}
              - {name: generated, depth: light, paths: ["package-lock.json"]}
              - {name: docs, depth: light, paths: ["**/*.md", "docs/**"]}
            escalate: {lines_changed: 400}
            """)
        out = json.loads(run("review/scripts/risk.py", "--json", "docs/network/a.md", "src/Foo.java", "package-lock.json", cwd=self.d).stdout)
        levels = {f["path"]: (f["level"], f["rule"]) for f in out["files"]}
        self.assertEqual(levels["docs/network/a.md"], ("high", "network-boundary (security)"))  # first match wins
        self.assertEqual(levels["src/Foo.java"], ("medium", "(default)"))
        self.assertEqual(levels["package-lock.json"][0], "low")
        self.assertTrue(out["security"])

    def test_only_skipped_files(self):
        r = run("review/scripts/risk.py", "--json", "composer.lock", cwd=self.d)
        self.assertEqual(json.loads(r.stdout)["overall"], "skip")


    def test_template_risk_yml_needs_no_pyyaml(self):
        write(self.d, "yaml.py", "raise ImportError('no PyYAML here')\n")
        r = subprocess.run([sys.executable, os.path.join(SK, "review/scripts/risk.py"), "--gate", "--risk-file",
                            os.path.join(ROOT, "templates", "risk.yml")], cwd=self.d, capture_output=True, text=True,
                           input="k8s/app/x.yaml\nsrc/Foo.java\nREADME.md\napp/shop/Buy.php\n",
                           env={**os.environ, "PYTHONPATH": self.d})
        self.assertEqual(r.stdout.splitlines(), ["k8s/app/x.yaml [infra (security)]", "app/shop/Buy.php [money-and-rewards]"], r.stderr)

    def test_parser_agrees_with_pyyaml(self):
        try:
            import yaml
        except ImportError:
            self.skipTest("PyYAML missing")
        sys.path.insert(0, os.path.join(SK, "review", "scripts"))
        import risk
        block = "a:\n- x\n- 'y # z'\nrules:\n  - name: n\n    security: true\n    paths:\n      - \"**/a\"\n      - b/*  # c\n  - {name: m, paths: [\"{x,y}\", z]}\nn: 400\n"
        with open(os.path.join(ROOT, "templates", "risk.yml"), encoding="utf-8") as f:
            template = f.read()
        for text in (block, template):
            self.assertEqual(risk.parse_yaml(text), yaml.safe_load(text))

    def test_unreadable_risk_yml_fails_loudly(self):
        write(self.d, "risk.yml", "rules: &anchor\n  - {name: x\n")
        r = run("review/scripts/risk.py", "--json", "a.py", cwd=self.d)
        self.assertEqual(r.returncode, 2)
        self.assertIn("cannot read risk.yml", r.stderr)

    def test_size_alone_never_raises_to_high(self):
        write(self.d, "risk.yml", "default: standard\nrules:\n  - {name: d, depth: deep, paths: [auth/**]}\nescalate: {lines_changed: 5}\n")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]
        subprocess.run(["git", "init", "-q", "-b", "main"], cwd=self.d, check=True)
        subprocess.run([*git, "add", "-A"], cwd=self.d, check=True)
        subprocess.run([*git, "commit", "-qm", "a"], cwd=self.d, check=True)
        write(self.d, "big.py", "x = 1\n" * 50)
        subprocess.run([*git, "add", "-A"], cwd=self.d, check=True)
        subprocess.run([*git, "commit", "-qm", "b"], cwd=self.d, check=True)
        out = json.loads(run("review/scripts/risk.py", "--json", "--base", "HEAD~1", cwd=self.d).stdout)
        self.assertEqual((out["lines_changed"], out["overall"]), (50, "medium"))


class CostReport(Tmp):
    def turn(self, mid: str, model: str, day: str = "2026-12-22", **usage) -> str:
        return json.dumps({"timestamp": f"{day}T10:00:00Z", "message": {"id": mid, "model": model, "usage": usage}}) + "\n"

    def report(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, os.path.join(ROOT, "plugins/arffornia/scripts/cost-report.py"), *args],
                              capture_output=True, text=True, env={**os.environ, "CLAUDE_CONFIG_DIR": self.d})

    def test_shares_dedupe_and_period(self):
        opus = "claude-opus-5-6"
        base = "projects/-home-x-arffornia/s1"
        # $2 main session; its message is copied into the subagent file and must count once.
        main = self.turn("m1", opus, input_tokens=500_000)
        write(self.d, f"{base}.jsonl", main)
        # $1 review: the same message logged twice, the last line has the final output count.
        write(self.d, f"{base}/subagents/agent-r.jsonl", main + self.turn("r1", opus, output_tokens=1) + self.turn("r1", opus, output_tokens=50_000))
        write(self.d, f"{base}/subagents/agent-r.meta.json", '{"agentType": "arffornia:review-finder", "description": "lens"}')
        # $5 long builder: 51 turns, 1 h cache writes at $8/M; one turn outside the period.
        turns = "".join(self.turn(f"b{i}", opus) for i in range(50))
        turns += self.turn("b50", opus, cache_creation_input_tokens=625_000, cache_creation={"ephemeral_1h_input_tokens": 625_000})
        write(self.d, f"{base}/subagents/agent-b.jsonl", turns + self.turn("old", opus, day="2026-12-01", output_tokens=9_000_000))
        write(self.d, f"{base}/subagents/agent-b.meta.json", '{"agentType": "general-purpose", "description": "Build it"}')
        write(self.d, "projects/other/s2.jsonl", self.turn("x", opus, output_tokens=9_000_000))
        r = self.report("--since", "2026-12-21", "--until", "2026-12-27")
        self.assertIn("total: $8\n", r.stdout, r.stderr)
        self.assertIn("reviews: 12% (1 agents)", r.stdout)
        self.assertIn("agents over 50 turns: 62% (1 agents)", r.stdout)
        self.assertIn("general-purpose | Build it", r.stdout)

    def test_unknown_model_is_reported_not_guessed(self):
        write(self.d, "projects/arffornia/s.jsonl", self.turn("a", "claude-next-9", output_tokens=10))
        r = self.report("--since", "2026-12-21", "--until", "2026-12-27")
        self.assertEqual(r.returncode, 0)
        self.assertIn("no price for claude-next-9: 1 turns", r.stderr)


class I18nParity(Tmp):
    def test_vue_missing_placeholder_plural(self):
        loc = "src/renderer/src/i18n/locales"
        write(self.d, f"{loc}/en.json", '{"a": {"b": "Hi {name}", "c": "one | many"}, "d": "x"}')
        write(self.d, f"{loc}/fr.json", '{"a": {"b": "Salut", "c": "un"}, "e": "old"}')
        r = run("i18n-sync/scripts/i18n_parity.py", "--root", self.d, "--json")
        self.assertEqual(r.returncode, 1)
        res = json.loads(r.stdout)[0]
        self.assertEqual(res["missing"], ["d"])
        self.assertEqual(res["extra"], ["e"])
        self.assertEqual({p["key"] for p in res["placeholders"]}, {"a.b", "a.c"})

    def test_minecraft_positional_count(self):
        lang = "src/main/resources/assets/arffornia/lang"
        write(self.d, f"{lang}/en_us.json", '{"k.a": "%s of %s", "k.b": "Done"}')
        write(self.d, f"{lang}/fr_fr.json", '{"k.a": "%s", "k.b": "Fait"}')
        res = json.loads(run("i18n-sync/scripts/i18n_parity.py", "--root", self.d, "--json").stdout)[0]
        self.assertEqual([p["key"] for p in res["placeholders"]], ["k.a"])

    def test_parity_ok(self):
        lang = "src/main/resources/assets/arffornia/lang"
        write(self.d, f"{lang}/en_us.json", '{"k": "Energy: %s"}')
        write(self.d, f"{lang}/fr_fr.json", '{"k": "Énergie : %s"}')
        self.assertEqual(run("i18n-sync/scripts/i18n_parity.py", "--root", self.d).returncode, 0)

    @unittest.skipUnless(shutil.which("php"), "php not installed")
    def test_laravel_php_case_insensitive_placeholders(self):
        write(self.d, "lang/en/m.php", "<?php return ['w' => 'Hi :name', 'n' => ['x' => 'X']];")
        write(self.d, "lang/fr/m.php", "<?php return ['w' => 'Salut :Name'];")
        res = json.loads(run("i18n-sync/scripts/i18n_parity.py", "--root", self.d, "--json").stdout)[0]
        self.assertEqual(res["missing"], ["n.x"])
        self.assertEqual(res["placeholders"], [])


class ModpackDupes(Tmp):
    def test_dupes_and_candidate(self):
        ml = {"mods": {"curseforge": [{"displayName": "AE2", "projectId": "1", "fileId": "10"},
                                      {"displayName": "Rich Presence", "projectId": "2", "fileId": "20"},
                                      {"displayName": "Rich Presence (Forge)", "projectId": "2", "fileId": "20"}],
                       "modrinth": [], "github-releases": []}}
        srv = {"mods": {"curseforge": [{"displayName": "AE2", "projectId": "1", "fileId": "11"}], "modrinth": [], "github-releases": []}}
        write(self.d, "config/launcher/modList.json", json.dumps(ml))
        write(self.d, "config/server/modList.json", json.dumps(srv))
        r = run("modpack-change/scripts/modpack.py", "dupes", cwd=self.d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("cf:2 listed twice", r.stdout)
        self.assertIn("MISMATCH cf:1", r.stdout)
        r = run("modpack-change/scripts/modpack.py", "dupes", "--name", "Brand New Mod", cwd=self.d)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("PRE-EXISTING", r.stdout)
        r = run("modpack-change/scripts/modpack.py", "dupes", "--project", "1", cwd=self.d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("PRESENT launcher/curseforge", r.stdout)

    def test_not_provisioning(self):
        self.assertEqual(run("modpack-change/scripts/modpack.py", "dupes", cwd=self.d).returncode, 2)


class McLangLint(Tmp):
    def test_errors_and_warnings(self):
        a = "src/main/resources/assets/arffornia"
        write(self.d, f"{a}/lang/en_us.json", '{"gui.arffornia.crafter.energy": "Energy", "gui.arffornia.crafter.go": "Go: %s"}')
        write(self.d, f"{a}/lang/fr_fr.json", '{"gui.arffornia.crafter.energy": "Énergie disponible maintenant", "gui.arffornia.crafter.go": "Aller: %s"}')
        write(self.d, "src/main/java/x/S.java", '''\
            class S { void f() {
              Component.translatable("gui.arffornia.crafter.missing");
              Component.literal("Hello there player");
              Component.literal("/arffornia shop claim_reward");
            } }
            ''')
        r = run("mc-ui-check/scripts/mc_lang_lint.py", "--json", cwd=self.d)
        self.assertEqual(r.returncode, 1)
        out = json.loads(r.stdout)
        msgs = " | ".join(o["msg"] for o in out)
        self.assertIn("missing from en_us.json", msgs)
        self.assertIn("Hello there player", msgs)
        self.assertNotIn("claim_reward", msgs)
        self.assertIn("overflow risk", msgs)
        self.assertIn("no no-break space before ':'", msgs)


class SkillLint(Tmp):
    def test_flags_unquoted_hash_and_side_effects(self):
        write(self.d, "plugins/p/skills/bad/SKILL.md", """\
            ---
            name: bad
            description: Push the branch and close #12 when asked
            bogus: 1
            ---
            Run `git push -u origin HEAD`. See [ref](references/missing.md).
            """)
        write(self.d, "plugins/p/skills/good/SKILL.md", """\
            ---
            name: good
            description: "Explain a module. Use when asked how something works."
            ---
            Read [the format](references/format.md).
            """)
        write(self.d, "plugins/p/skills/good/references/format.md", "x")
        r = run("harness-audit/scripts/skill_lint.py", "--json", cwd=self.d)
        self.assertEqual(r.returncode, 1)
        out = json.loads(r.stdout)
        bad = " | ".join(o["msg"] for o in out if "bad" in o["path"])
        self.assertIn("contains ' #'", bad)
        self.assertIn("unknown front-matter key 'bogus'", bad)
        self.assertIn("without disable-model-invocation", bad)
        self.assertIn("broken link", bad)
        self.assertFalse([o for o in out if "good" in o["path"] and o["level"] == "ERROR"])

    def test_side_effect_approval_marker(self):
        body = "Open it: `gh api -X POST repos/o/r/issues -f title=x`.\n"
        write(self.d, "plugins/p/skills/noted/SKILL.md", "---\nname: noted\ndescription: \"Record a lesson. Use when friction.\"\n---\n"
              "<!-- side-effect-approved: owner approved issue creation in o/r only -->\n" + body)
        write(self.d, "plugins/p/skills/vague/SKILL.md", "---\nname: vague\ndescription: \"Record a lesson. Use when friction.\"\n---\n"
              "<!-- side-effect-approved: -->\n" + body)
        r = run("harness-audit/scripts/skill_lint.py", "--json", cwd=self.d)
        out = json.loads(r.stdout)
        self.assertFalse([o for o in out if "noted" in o["path"] and "side effect" in o["msg"]])
        self.assertTrue([o for o in out if "vague" in o["path"] and "side effect" in o["msg"]])

    def test_kit_itself_is_clean(self):
        r = run("harness-audit/scripts/skill_lint.py", cwd=ROOT)
        self.assertEqual(r.returncode, 0, r.stdout)


class Drift(Tmp):
    def test_gone_unmatched(self):
        try:
            import yaml  # noqa: F401
        except ImportError:
            self.skipTest("PyYAML missing")
        s = os.path.join(self.d, "architecture", "arffornia")
        write(s, "model.yaml", """\
            elements:
              - {id: web, kind: backend, matches: ['k8s:web/deployment/web', 'k8s:web/deployment/old']}
            connections: []
            """)
        write(s, "discovered/k8s-web.yaml", """\
            elements:
              - {id: 'k8s:web/deployment/web', kind: backend}
              - {id: 'k8s:web/deployment/redis', kind: database}
            connections: []
            """)
        out = json.loads(run("noodle-arffornia/scripts/drift.py", s, "--json").stdout)
        self.assertEqual([g["matches"] for g in out["gone"]], ["k8s:web/deployment/old"])
        self.assertEqual([u["id"] for u in out["unmatched"]], ["k8s:web/deployment/redis"])


class Prio(Tmp):
    def test_offline_scoring(self):
        issues = [
            {"number": 1, "title": "sec", "labels": [{"name": "type: security"}, {"name": "priority: P0"}, {"name": "effort: S"}],
             "repository_url": "https://api.github.com/repos/A/r", "body": ""},
            {"number": 2, "title": "docs", "labels": [{"name": "type: docs"}, {"name": "priority: P3"}, {"name": "effort: L"}],
             "repository_url": "https://api.github.com/repos/A/r", "body": "Blocked by #1"},
            {"number": 3, "title": "pr", "pull_request": {}, "body": "Closes #1", "labels": [],
             "repository_url": "https://api.github.com/repos/A/r", "html_url": "https://github.com/A/r/pull/3"},
        ]
        p = os.path.join(self.d, "issues.json")
        with open(p, "w") as f:
            json.dump(issues, f)
        out = json.loads(run("prio/scripts/prio.py", "--from-json", p, "--json").stdout)
        one = [r for r in out if r["number"] == 1][0]
        self.assertEqual(one["unblock"], 1)
        self.assertTrue(any("in progress" in n for n in one["notes"]))
        self.assertAlmostEqual(one["score"], (5 * 4 / 1 + 1.5) * 0.2, places=2)


def load_tournament():
    import importlib.util
    spec = importlib.util.spec_from_file_location("tournament", os.path.join(SK, "visual-tournament", "scripts", "tournament.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class VisualTournament(Tmp):
    PNG = bytes.fromhex("89504e470d0a1a0a")

    def make_images(self, names):
        specs = []
        for n in names:
            p = os.path.join(self.d, "src", f"{n}.png")
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "wb") as f:
                f.write(self.PNG + n.encode())
            specs.append(f"{n}={p}")
        return specs

    def schedule(self, names, *extra):
        out = os.path.join(self.d, "round")
        r = run("visual-tournament/scripts/tournament.py", "schedule", out, *self.make_images(names), "--seed", "7", *extra)
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(out, "key.json")) as f:
            return out, json.load(f)

    def test_schedule_covers_every_pair_in_both_orders(self):
        _, key = self.schedule(["c1", "c2", "c3", "c4"])

        orders = sorted((j["A"], j["B"]) for j in key["jobs"].values())

        expected = sorted((x, y) for x in ["c1", "c2", "c3", "c4"] for y in ["c1", "c2", "c3", "c4"] if x != y)
        self.assertEqual(orders, expected)

    def test_jobs_hide_candidate_ids_and_never_reuse_file_names(self):
        out, key = self.schedule(["dragon-v1", "dragon-v2", "dragon-v3"], "--reference", os.path.join(self.d, "src", "dragon-v1.png"))

        seen, leaks = set(), []
        for job in key["jobs"]:
            d = os.path.join(out, "jobs", job)
            for fn in os.listdir(d):
                if "dragon" in fn:
                    leaks.append(fn)
                if fn != "prompt.md":
                    self.assertNotIn(fn, seen)
                    seen.add(fn)
            with open(os.path.join(d, "prompt.md")) as f:
                if "dragon" in f.read():
                    leaks.append(job + "/prompt.md")

        self.assertEqual(leaks, [])
        self.assertEqual(len(seen), 3 * len(key["jobs"]))

    def test_same_seed_gives_same_schedule(self):
        _, k1 = self.schedule(["a", "b", "c"])
        shutil.rmtree(os.path.join(self.d, "round"))

        _, k2 = self.schedule(["a", "b", "c"])

        self.assertEqual(k1["jobs"], k2["jobs"])

    def test_bradley_terry_matches_closed_form_on_two_candidates(self):
        t = load_tournament()
        games = [("x", "y", 1.0)] * 3 + [("x", "y", 0.0)]

        s = t.bradley_terry(games, ["x", "y"], prior=0)

        self.assertAlmostEqual(s["x"] / s["y"], 3.0, places=4)

    def test_rank_orders_a_transitive_toy_case(self):
        t = load_tournament()
        strength = {"a": 3, "b": 2, "c": 1}
        jobs, verdicts = {}, {}
        for i, (x, y) in enumerate([("a", "b"), ("b", "a"), ("a", "c"), ("c", "a"), ("b", "c"), ("c", "b")]):
            jobs[f"j{i}"] = {"pair": "|".join(sorted((x, y))), "A": x, "B": y}
            verdicts[f"j{i}"] = "A" if strength[x] > strength[y] else "B"
        key = {"mode": "tournament", "candidates": {c: "" for c in strength}, "jobs": jobs}

        r = t.rank(key, verdicts, top=1, boots=200)

        self.assertEqual([row["candidate"] for row in r["ranking"]], ["a", "b", "c"])
        self.assertFalse(r["bias"]["position_biased"])

    def test_bias_detects_a_judge_that_always_picks_the_first_image(self):
        out, key = self.schedule(["p", "q", "r"])
        with open(os.path.join(out, "verdicts-x.json"), "w") as f:
            json.dump({j: "A" for j in key["jobs"]}, f)

        r = run("visual-tournament/scripts/tournament.py", "rank", out, "--json", "--verdicts", "verdicts-x.json")

        bias = json.loads(r.stdout)["bias"]
        self.assertEqual((len(bias["flipped"]), bias["position_biased"], bias["first_pick_rate"]), (3, True, 1.0))

    def test_agreement_marks_judge_not_trusted_below_threshold(self):
        t = load_tournament()
        jobs, verdicts = {}, {}
        for n in range(10):
            jobs[f"{n}a"] = {"pair": f"v{n}", "A": "owner_pick", "B": "other"}
            jobs[f"{n}b"] = {"pair": f"v{n}", "A": "other", "B": "owner_pick"}
            good = n < 7
            verdicts[f"{n}a"], verdicts[f"{n}b"] = ("A", "B") if good else ("B", "A")
        key = {"mode": "calibration", "jobs": jobs}

        r = t.agreement(key, verdicts, threshold=0.8, min_pairs=10)

        self.assertEqual((r["agree"], r["pairs"], r["trust"]), (7, 10, "not trusted: agreement 70% < 80%"))

    def test_agreement_counts_a_flip_as_a_miss(self):
        t = load_tournament()
        key = {"mode": "calibration", "jobs": {"1": {"pair": "v", "A": "owner_pick", "B": "other"},
                                               "2": {"pair": "v", "A": "other", "B": "owner_pick"}}}

        r = t.agreement(key, {"1": "A", "2": "A"}, min_pairs=1)

        self.assertEqual((r["agree"], r["rows"][0]["judge"], len(r["bias"]["flipped"])), (0, "flip", 1))

    def test_parse_winner_takes_the_last_winner_line(self):
        t = load_tournament()

        texts = ("- silhouette: A\nWinner: B", "**Winner:** tie", "no verdict", "Winner: A\nWinner: B",
                 "## Winner: A", "Overall winner: Image B", "Winner: A | B | tie", "Winner \u2013 A", "Winner: tie | close call")

        got = [t.parse_winner(s) for s in texts]

        self.assertEqual(got, ["B", "tie", "unknown", "B", "A", "B", "unknown", "A", "tie"])

    def test_calibration_schedule_judges_each_owner_verdict_in_both_orders(self):
        self.make_images(["win1", "lose1", "win2", "lose2"])
        cal = {"verdicts": [{"id": f"v{n}", "date": "2026-12-16", "subject": "s", "source": "log",
                             "winner": {"repo": "src", "path": f"win{n}.png"}, "loser": {"repo": "src", "path": f"lose{n}.png"}}
                            for n in (1, 2)]}
        cp = os.path.join(self.d, "agent-kit", "evals", "judge-pairs", "cal.json")
        os.makedirs(os.path.dirname(cp))
        with open(cp, "w") as f:
            json.dump(cal, f)
        out = os.path.join(self.d, "cal-round")
        env = {k: v for k, v in os.environ.items() if k != "ARFFORNIA_WORKSPACE"}

        r = subprocess.run([sys.executable, os.path.join(SK, "visual-tournament", "scripts", "tournament.py"), "schedule", out,
                            "--calibration", cp, "--seed", "1"], capture_output=True, text=True, env=env)

        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(out, "key.json")) as f:
            jobs = json.load(f)["jobs"].values()
        self.assertEqual(sorted((j["pair"], j["A"]) for j in jobs),
                         [("v1", "other"), ("v1", "owner_pick"), ("v2", "other"), ("v2", "owner_pick")])

    def test_owner_calibration_set_is_valid(self):
        p = os.path.join(ROOT, "evals", "judge-pairs", "owner-verdicts.json")

        r = run("visual-tournament/scripts/tournament.py", "validate", p, "--workspace", self.d)

        self.assertEqual(r.returncode, 0, r.stdout)


class SharedRefs(unittest.TestCase):
    def test_in_sync(self):
        r = subprocess.run([os.path.join(SK, "_shared", "sync.sh"), "--check"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=1)
