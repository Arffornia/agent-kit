#!/usr/bin/env python3
"""What agents cost, by type, from the local Claude Code transcripts (API list prices, not a bill).

  cost-report.py [--since YYYY-MM-DD] [--until YYYY-MM-DD] [--projects GLOB]

Default: the last 7 days (UTC, both ends included) of the projects matching *arffornia*. Prints the
share per agent type, the share of agents over 50 turns, the share of reviews, and the 15 most
expensive agents. docs/HARNESS.md "Do these rules work?" says which number each rule must move.
Standard library only, read-only, no network.
"""
from __future__ import annotations

import argparse
import collections
import datetime
import glob
import json
import os
import re
import sys

PRICES_DATE = "2026-12-28"  # https://platform.claude.com/docs/en/about-claude/pricing
# USD per million tokens: input, output, cache read, cache write 5 min, cache write 1 h.
# The longest matching prefix wins; a model that matches none is reported and counted as zero.
PRICES = {
    "claude-fable-5-2": (8, 40, 0.20, 10, 16),
    "claude-fable-5-1": (10, 50, 0.25, 12.5, 20),
    "claude-fable-5": (10, 50, 1, 12.5, 20),
    "claude-opus-5-6": (4, 20, 0.20, 5, 8),
    "claude-opus-5-5": (4, 20, 0.20, 5, 8),
    "claude-opus-5": (5, 25, 0.50, 6.25, 10),
    "claude-opus-4": (5, 25, 0.50, 6.25, 10),
    "claude-sonnet-5-6": (2, 10, 0.10, 2.5, 4),
    "claude-sonnet-5-5": (2, 10, 0.10, 2.5, 4),
    "claude-sonnet-5": (2, 10, 0.20, 2.5, 4),
    "claude-sonnet-4": (3, 15, 0.30, 3.75, 6),
    "claude-haiku-5-5": (0.10, 0.50, 0.01, 0.125, 0.20),
    "claude-haiku-4-5": (1, 5, 0.10, 1.25, 2),
}
LONG_PROMPT = {"claude-haiku-5-5": (100_000, 5)}  # above this many prompt tokens, every price times 5

LONG_AGENT_TURNS = 50
REVIEW = re.compile(r"review|verif|judge|evaluat|finder|check|relec|critique|vote|pair", re.I)
NOT_REVIEW = re.compile(r"fact-finder", re.I)


def price_key(model: str) -> str | None:
    return max((k for k in PRICES if model.startswith(k)), key=len, default=None)


def cost_usd(model: str, usage: dict) -> float:
    key = price_key(model)
    if key is None:
        return 0.0
    n = {k: usage.get(k) or 0 for k in ("input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")}
    hour = min((usage.get("cache_creation") or {}).get("ephemeral_1h_input_tokens") or 0, n["cache_creation_input_tokens"])
    p = PRICES[key]
    total = (n["input_tokens"] * p[0] + n["output_tokens"] * p[1] + n["cache_read_input_tokens"] * p[2]
             + (n["cache_creation_input_tokens"] - hour) * p[3] + hour * p[4]) / 1e6
    limit, factor = LONG_PROMPT.get(key, (None, 1))
    prompt = n["input_tokens"] + n["cache_read_input_tokens"] + n["cache_creation_input_tokens"]
    return total * factor if limit and prompt > limit else total


def read_agents(projects: str, since: str, until: str) -> tuple[list[dict], collections.Counter]:
    """One row per transcript with a turn in the period; a message copied into a second file counts once."""
    files = glob.glob(os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "projects", projects, "**", "*.jsonl"), recursive=True)
    start = datetime.datetime.fromisoformat(since + "T00:00:00+00:00").timestamp()
    seen: set[str] = set()
    unpriced: collections.Counter = collections.Counter()
    rows = []
    for path in sorted(files, key=lambda f: ("subagents" in f, f)):  # main sessions own shared messages
        try:
            if os.path.getmtime(path) < start:
                continue
            turns: dict[str, tuple[str, dict]] = {}
            with open(path, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if '"usage"' not in line:
                        continue
                    try:
                        d = json.loads(line)
                    except ValueError:
                        continue
                    m = d.get("message") if isinstance(d, dict) else None
                    if not isinstance(m, dict) or not isinstance(m.get("usage"), dict) or not m.get("id"):
                        continue
                    if since <= str(d.get("timestamp", ""))[:10] <= until and m["id"] not in seen:
                        turns[m["id"]] = (str(m.get("model") or ""), m["usage"])  # the last line has the final count
        except OSError:
            continue
        turns = {i: t for i, t in turns.items() if t[0] != "<synthetic>"}
        if not turns:
            continue
        seen.update(turns)
        for model, _ in turns.values():
            if price_key(model) is None:
                unpriced[model] += 1
        is_agent = "subagents" in path
        meta = {}
        try:
            with open(path[: -len(".jsonl")] + ".meta.json", encoding="utf-8") as fh:
                meta = json.load(fh)
        except (OSError, ValueError):
            pass
        rows.append({"type": meta.get("agentType") or ("agent" if is_agent else "main session"), "agent": is_agent,
                     "description": meta.get("description") or "", "turns": len(turns),
                     "cost": sum(cost_usd(m, u) for m, u in turns.values())})
    return rows, unpriced


def is_review(row: dict) -> bool:
    text = f"{row['type']} {row['description']}"
    return row["agent"] and bool(REVIEW.search(text)) and not NOT_REVIEW.search(row["type"])


def main() -> int:
    today = datetime.datetime.now(datetime.timezone.utc).date()
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    day = lambda s: datetime.date.fromisoformat(s).isoformat()  # noqa: E731
    ap.add_argument("--since", type=day, default=(today - datetime.timedelta(days=6)).isoformat())
    ap.add_argument("--until", type=day, default=today.isoformat())
    ap.add_argument("--projects", default="*arffornia*", help="glob of folder names under ~/.claude/projects")
    a = ap.parse_args()
    rows, unpriced = read_agents(a.projects, a.since, a.until)
    total = sum(r["cost"] for r in rows)
    print(f"Agent cost {a.since} to {a.until} · projects {a.projects} · list prices of {PRICES_DATE}")
    for model, n in unpriced.most_common():
        print(f"no price for {model or 'an unnamed model'}: {n} turns counted as 0, add it to PRICES", file=sys.stderr)
    if not total:
        print("no priced turn in this period")
        return 0

    def share(match) -> str:
        return f"{sum(r['cost'] for r in rows if match(r)) / total:.0%}"

    reviews = [r for r in rows if is_review(r)]
    long_agents = [r for r in rows if r["agent"] and r["turns"] > LONG_AGENT_TURNS]
    print(f"total: ${total:.0f}")
    print(f"reviews: {share(is_review)} ({len(reviews)} agents)")
    print(f"agents over {LONG_AGENT_TURNS} turns: {share(lambda r: r['agent'] and r['turns'] > LONG_AGENT_TURNS)} ({len(long_agents)} agents)")
    print(f"main sessions: {share(lambda r: not r['agent'])}")
    print("\nshare  agents  turns/agent  type")
    by_type = collections.defaultdict(list)
    for r in rows:
        by_type[r["type"]].append(r)
    for name, group in sorted(by_type.items(), key=lambda g: -sum(r["cost"] for r in g[1])):
        print(f"{sum(r['cost'] for r in group) / total:5.0%}  {len(group):6}  {sum(r['turns'] for r in group) // len(group):11}  {name}")
    print("\n  cost  turns  agent")
    for r in sorted((r for r in rows if r["agent"]), key=lambda r: -r["cost"])[:15]:
        print(f"${r['cost']:5.1f}  {r['turns']:5}  {r['type']} | {r['description']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
