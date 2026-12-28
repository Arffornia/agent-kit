#!/usr/bin/env python3
"""Route a change to a review depth from the repo's risk.yml.

Usage:
  risk.py [--risk-file risk.yml] [--base origin/main] [--json] [FILE ...]
  risk.py --gate [--risk-file risk.yml] < file-names     (Stop gate: prints only the high-risk files)

Without FILE arguments, the changed files are `git diff --name-only <base>...HEAD`
plus uncommitted and untracked files. Prints one line per file with its level and the
rule that matched, then the overall level (the highest one) and the agent plan.

risk.yml, the agent-kit template shape (templates/risk.yml): ordered rules, first match wins

  version: 1
  default: standard
  rules:
    - {name: network-boundary, depth: deep, security: true, paths: ["**/network/**"]}
    - {name: docs, depth: light, paths: ["**/*.md"]}
  escalate: {lines_changed: 400}       # a bigger low-risk diff is raised to medium, never to high

  depth light -> low, standard -> medium, deep -> high; `security: true` also asks for the
  security reviewer. Older shapes are still read (first match inside a level, highest wins):

  high:   ["**/network/**", "app/Http/Controllers/Auth/**"]
  medium: ["src/**"]
  low:    ["docs/**", "**/*.md"]

or
  levels:
    high:   {paths: [...], why: "network input"}
    medium: {paths: [...]}
  skip: ["**/*.lock", "public/build/**"]

Without a risk.yml, built-in Arffornia defaults are used (and the output says so).
Standard library only. Exit code: 0, or 2 on bad usage or a risk.yml it cannot read.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys

ORDER = {"skip": -1, "low": 0, "medium": 1, "high": 2}

DEFAULTS = {
    "high": [
        "**/auth/**", "**/Auth/**", "**/*auth*", "**/*Auth*", "**/*token*", "**/*Token*",
        "**/network/**", "**/*Packet*.java", "**/*Payload*.java",
        "**/ipc/**", "**/*Handler.js", "src/preload/**", "src/main/**/index.js",
        "**/*download*", "**/*Download*", "**/*updater*",
        "routes/api.php", "app/Http/Middleware/**", "config/sanctum.php", "config/auth.php",
        "**/shop/**", "**/Shop*", "**/*Payment*",
        ".github/workflows/release*", ".github/workflows/publish*",
        "config/*/modList.json", "config/*/storage/**",
        "k8s/**/secret*", "**/*secret*", "**/Dockerfile", "**/*.Dockerfile",
        "k8s/config/**/config.yaml",
    ],
    "medium": [
        "app/**", "src/**", "lib/**", "database/migrations/**", "routes/**",
        "k8s/**", "charts/**", "terraform/**", "build.gradle", "**/*.gradle",
        "package.json", "composer.json",
    ],
    "low": [
        "docs/**", "**/*.md", "test/**", "tests/**", "**/test/**", "**/*.test.*",
        "**/*Test.java", "**/*Test.php", "**/lang/**", "**/locales/**", ".editorconfig",
    ],
    "skip": ["**/*.lock", "package-lock.json", "composer.lock", "public/build/**",
             "**/index.json", "**/*.min.js", "out/**", "build/**"],
}

PLAN = {
    "high": "high: review before handing back; every line, trace callers, at most 3 finders (correctness, "
            "security, rules + tests) + 1 verifier for all candidates",
    "medium": "medium: waits for the batch review of main; asked for now: 2 finders (correctness, "
              "rules + tests) + 1 verifier for all candidates",
    "low": "low: waits for the batch review of main; asked for now: 1 finder + 1 verifier for all candidates",
    "skip": "skip: generated or vendored only; say so and stop",
}


def glob_to_re(pat: str) -> re.Pattern:
    """`**` crosses directories, `*` does not, `?` is one char. Matches the whole path."""
    i, out = 0, ""
    while i < len(pat):
        c = pat[i]
        if pat.startswith("**/", i):
            out += "(?:.*/)?"
            i += 3
        elif pat.startswith("**", i):
            out += ".*"
            i += 2
        elif c == "*":
            out += "[^/]*"
            i += 1
        elif c == "?":
            out += "[^/]"
            i += 1
        else:
            out += re.escape(c)
            i += 1
    return re.compile("^" + out + "$")


class RiskFileError(ValueError):
    """risk.yml uses YAML outside the subset read here."""


def strip_comment(line: str) -> str:
    quote = ""
    for i, c in enumerate(line):
        if quote:
            quote = "" if c == quote else quote
        elif c in "'\"":
            quote = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            return line[:i].rstrip()
    return line.rstrip()


def split_flow(body: str) -> list[str]:
    parts, depth, quote, cur = [], 0, "", ""
    for c in body:
        if quote:
            quote = "" if c == quote else quote
        elif c in "'\"":
            quote = c
        elif c in "[{":
            depth += 1
        elif c in "]}":
            depth -= 1
        elif c == "," and depth == 0:
            parts.append(cur)
            cur = ""
            continue
        cur += c
    return [p.strip() for p in parts + [cur] if p.strip()]


def open_brackets(text: str) -> int:
    bare = re.sub(r"\"[^\"]*\"|'[^']*'", "", text)
    return sum(bare.count(c) for c in "[{") - sum(bare.count(c) for c in "]}")


def split_key(text: str) -> tuple[str, str] | None:
    m = re.match(r"""("[^"]*"|'[^']*'|[^\s\[{"'#:][^:]*?)\s*:(?:\s+(.*))?$""", text)
    return (m.group(1).strip("'\""), (m.group(2) or "").strip()) if m else None


def parse_value(text: str):
    if text[0] in "[{":
        if text[-1] != {"[": "]", "{": "}"}[text[0]]:
            raise RiskFileError(f"unclosed {text[0]}: {text[:60]}")
        items = split_flow(text[1:-1])
        if text[0] == "[":
            return [parse_value(i) for i in items]
        pairs = [split_key(i) for i in items]
        if None in pairs:
            raise RiskFileError(f"not a key: value list: {text[:60]}")
        return {k: parse_value(v) if v else None for k, v in pairs}
    if text[0] in "'\"":
        if len(text) < 2 or text[-1] != text[0]:
            raise RiskFileError(f"unclosed quote: {text[:60]}")
        return text[1:-1]
    if text[0] in "|>&*!%@`":
        raise RiskFileError(f"quote this value: {text[:60]}")
    return {"true": True, "false": False}.get(text.lower(), int(text) if text.isdigit() else text)


def parse_yaml(text: str) -> dict:
    """The YAML subset risk.yml needs (block and flow maps and lists, comments, quotes), so the
    router runs on a bare python3. Anything else raises: a misread rule would skip a review."""
    lines: list[tuple[int, str]] = []
    pending = ""
    indent = 0
    for raw in text.splitlines():
        line = strip_comment(raw)
        if not line.strip() or line.strip() == "---":
            continue
        if "\t" in line[: len(line) - len(line.lstrip())]:
            raise RiskFileError("tab indentation")
        if not pending:
            indent = len(line) - len(line.lstrip())
        pending = f"{pending} {line.strip()}".strip()
        if open_brackets(pending) <= 0:
            lines.append((indent, pending))
            pending = ""
    if pending:
        raise RiskFileError(f"unclosed bracket: {pending[:60]}")

    def block(i: int, ind: int):
        if lines[i][1].startswith("- "):
            seq = []
            while i < len(lines) and lines[i][0] == ind and lines[i][1].startswith("- "):
                item = lines[i][1][2:].strip()
                if item[0] not in "[{'\"" and split_key(item):
                    inner = ind + len(lines[i][1]) - len(item)
                    lines[i] = (inner, item)
                    v, i = block(i, inner)
                else:
                    v, i = parse_value(item), i + 1
                seq.append(v)
            return seq, i
        out: dict = {}
        while i < len(lines) and lines[i][0] == ind and not lines[i][1].startswith("- "):
            kv = split_key(lines[i][1])
            if kv is None:
                raise RiskFileError(f"not a key: {lines[i][1][:60]}")
            i += 1
            if kv[1]:
                out[kv[0]] = parse_value(kv[1])
            elif i < len(lines) and (lines[i][0] > ind or (lines[i][0] == ind and lines[i][1].startswith("- "))):
                out[kv[0]], i = block(i, lines[i][0])
            else:
                out[kv[0]] = None
        return out, i

    if not lines:
        return {}
    data, end = block(0, lines[0][0])
    if end != len(lines) or not isinstance(data, dict):
        raise RiskFileError(f"cannot read: {lines[min(end, len(lines) - 1)][1][:60]}")
    return data


DEPTH = {"light": "low", "standard": "medium", "deep": "high", "low": "low", "medium": "medium", "high": "high"}
ORDERED: list[dict] = []   # template shape: [{name, level, security, paths}]
DEFAULT = ["medium"]
ESCALATE = [0]


def load_rules(path: str | None) -> tuple[dict[str, list[str]], dict[str, str], str]:
    candidates = [path] if path else ["risk.yml", ".github/risk.yml", "docs/agents/risk.yml"]
    for p in candidates:
        if p and os.path.isfile(p):
            text = open(p, encoding="utf-8").read()
            try:
                data = parse_yaml(text)
            except RiskFileError as e:
                print(f"ERROR cannot read {p}: {e}", file=sys.stderr)
                sys.exit(2)
            rules: dict[str, list[str]] = {}
            why: dict[str, str] = {}
            if isinstance(data.get("rules"), list):
                for r in data["rules"]:
                    ORDERED.append({"name": r.get("name", "?"), "level": DEPTH.get(str(r.get("depth", "standard")), "medium"),
                                    "security": bool(r.get("security")), "paths": [str(x) for x in r.get("paths", []) or []]})
                DEFAULT[0] = DEPTH.get(str(data.get("default", "standard")), "medium")
                ESCALATE[0] = int((data.get("escalate") or {}).get("lines_changed", 0) or 0)
                return {}, {}, p
            levels = data.get("levels", data)
            for lvl in ("high", "medium", "low", "skip"):
                v = levels.get(lvl, data.get(lvl))
                if isinstance(v, dict):
                    rules[lvl] = list(v.get("paths", []) or [])
                    if v.get("why"):
                        why[lvl] = str(v["why"])
                elif isinstance(v, list):
                    rules[lvl] = [str(x) for x in v]
            return rules, why, p
    return DEFAULTS, {}, "built-in defaults (no risk.yml found)"


def changed_files(base: str) -> list[str]:
    def run(*cmd: str) -> list[str]:
        r = subprocess.run(cmd, capture_output=True, text=True)
        return [l for l in r.stdout.splitlines() if l.strip()] if r.returncode == 0 else []
    files = run("git", "diff", "--name-only", f"{base}...HEAD")
    files += run("git", "diff", "--name-only", "HEAD")
    files += run("git", "ls-files", "--others", "--exclude-standard")
    return sorted(set(files))


def matches(pat: str, f: str) -> bool:
    return bool(glob_to_re(pat).match(f) or ("/" not in pat and fnmatch.fnmatch(os.path.basename(f), pat)))


def changed_lines(base: str) -> int:
    r = subprocess.run(["git", "diff", "--numstat", f"{base}...HEAD"], capture_output=True, text=True)
    total = 0
    for line in r.stdout.splitlines():
        a, b, *_ = line.split("\t") + ["", ""]
        total += (int(a) if a.isdigit() else 0) + (int(b) if b.isdigit() else 0)
    return total


def classify(f: str, rules: dict[str, list[str]]) -> tuple[str, str]:
    if ORDERED:
        for r in ORDERED:
            if any(matches(p, f) for p in r["paths"]):
                return r["level"], r["name"] + (" (security)" if r["security"] else "")
        return DEFAULT[0], "(default)"
    # skip first (generated wins), then highest level first
    for lvl in ("skip", "high", "medium", "low"):
        for pat in rules.get(lvl, []):
            if matches(pat, f):
                return lvl, pat
    return "medium", "(unmatched: default medium)"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="*")
    ap.add_argument("--risk-file")
    ap.add_argument("--base", default="origin/main")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--gate", action="store_true")
    a = ap.parse_args()
    rules, why, source = load_rules(a.risk_file)
    if a.gate:
        for f in sys.stdin.read().splitlines():
            level, rule = classify(f, rules)
            if level == "high" or rule.endswith("(security)"):
                print(f"{f} [{rule}]")
        return 0
    files = a.files or changed_files(a.base)
    rows = [(f, *classify(f, rules)) for f in files]
    reviewed = [r for r in rows if r[1] != "skip"]
    overall = max((r[1] for r in reviewed), key=lambda l: ORDER[l], default="skip")
    security = any("(security)" in r[2] for r in rows)
    lines = changed_lines(a.base) if not a.files else 0
    escalated = False
    # Never to high: size alone must not turn a normal change into one that blocks the Stop gate.
    if ESCALATE[0] and lines > ESCALATE[0] and overall == "low":
        overall, escalated = "medium", True
    if security and overall != "skip":
        why.setdefault(overall, "security-sensitive paths: run arffornia:security-reviewer")
    if a.json:
        print(json.dumps({"source": source, "overall": overall, "plan": PLAN[overall], "security": security,
                          "lines_changed": lines, "escalated": escalated,
                          "files": [{"path": f, "level": l, "rule": p} for f, l, p in rows]}, indent=2))
        return 0
    print(f"risk rules: {source}")
    for f, l, p in sorted(rows, key=lambda r: (-ORDER[r[1]], r[0])):
        print(f"{l:6}  {f}  [{p}]")
    print(f"overall: {overall}" + (f" ({why[overall]})" if overall in why else "")
          + (f" · raised one level: {lines} lines changed > {ESCALATE[0]}" if escalated else ""))
    print(f"plan: {PLAN[overall]}")
    if not files:
        print("no changed files found: pass files or --base", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
