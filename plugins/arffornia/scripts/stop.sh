#!/usr/bin/env bash
# Stop: verify, don't claim.
#  1. Gates (gates.sh): `make check` must pass, then the review gate asks once per tree state for
#     the arffornia:review skill when this session changed high-risk files and the tree has no
#     review stamp. Other changes wait for the batch review.
#  2. Docs reminder: source changed on the branch but AGENTS.md / README.md / docs/ did not.
#  3. Handoff reminder: work looks unfinished (uncommitted changes or open exec-plan items) and
#     PROGRESS.md was not updated.
# The gates run on the session's repo and on every other repo the main agent touched (track.sh).
# A session started outside a repo (the multi-repo root) gates the repos the main agent touched,
# then lists once the repos where subagents left a high-risk change without a review.
#  4. Process hygiene (hygiene.sh): processes this session left running (> 5 min or > 300 MB) and
#     running arf-* user units of this session's own worktrees block once per set, with "stop them or say why".
# Reminders fire once per change set. Loop safety: with stop_hook_active=true the reminders are
# skipped, the check gate only re-runs if the tree changed since the last failure, and the review
# gate never asks twice for the same tree.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/gates.sh"
. "$(dirname "$0")/hygiene.sh"
read_input
hygiene_check main "$( { repo_root || true; [ -z "$(json_get .session_id)" ] || cat "$(dirname "$(touched_file main)")"/*.touched 2>/dev/null || true; } | sort -u)"
sd="" base="" porcelain=""   # set by gate_prepare (gates.sh)

block_with() { # <reason> (the hygiene list, when any, rides along)
  local r="$1"
  [ -n "$HYGIENE_MSG" ] && r="${r:+$r

}$HYGIENE_MSG"
  if have jq; then jq -nc --arg r "$r" '{decision:"block", reason:$r}'; exit 0
  else printf '%s\n' "$r" >&2; exit 2; fi
}
feedback() { # <text> : non-error feedback, the conversation continues once (blocks when hygiene has a list)
  [ -n "$HYGIENE_MSG" ] && block_with "$1"
  if have jq; then jq -nc --arg t "$1" '{hookSpecificOutput:{hookEventName:"Stop", additionalContext:$t}}'; exit 0
  else printf '%s\n' "$1" >&2; exit 2; fi
}
finish() { # nothing else to say: still block once for the hygiene list
  [ -n "$HYGIENE_MSG" ] && block_with ""
  exit 0
}

[ "${ARFFORNIA_SKIP_CHECK:-}" = "1" ] && finish
have git || finish
active="$(json_get .stop_hook_active)"

main_list="$(touched_file main 2>/dev/null || true)"

# Subagent repos that need a review now and have no stamp for their current tree, told once per set.
subagent_summary() { # [root gated by the caller]
  local skip="${1:-}" dir all r rc deferral pending="" k
  [ -n "$main_list" ] || return 0
  dir="$(dirname "$main_list")"
  [ -d "$dir" ] || return 0
  all="$(for f in "$dir"/*.touched; do [ -f "$f" ] && [ "$f" != "$main_list" ] && cat "$f"; done 2>/dev/null | sort -u || true)"
  while IFS= read -r r; do
    [ -n "$r" ] && [ "$r" != "$skip" ] || continue
    grep -qxF "$r" "$main_list" 2>/dev/null && continue   # already gated above
    gate_prepare "$r" || continue
    rc=0; review_state || rc=$?
    deferral="$(deferral_file)" && deferral=", deferred to the orchestrator: $(kv_get "$deferral" reason)" || deferral=""
    [ "$rc" = 0 ] && pending="${pending:+$pending
}- $r ($RG_LINES lines of code vs base, tree ${RG_TREE:0:12}$deferral)"
  done <<EOF_ALL
$all
EOF_ALL
  [ -n "$pending" ] || return 0
  k="$(printf '%s' "$pending" | hash_stdin)"
  [ "$(cat "$dir/summary-told" 2>/dev/null || true)" = "$k" ] && return 0
  printf '%s\n' "$k" > "$dir/summary-told" 2>/dev/null || :
  block_with "Subagents changed code that needs a review before hand-back in these repos, and the current trees have none:
$pending
For each repo, run the arffornia:review skill from inside it (prefix every command with \`cd <repo> &&\`), or have a subagent working in that repo run it, or tell the user which repos stay unreviewed and why. This list is shown once."
}

if ! root="$(repo_root)"; then
  # Multi-repo root session: gate what the main agent touched, then the subagent summary.
  gate_repos "$active" "$main_list"
  [ -n "$GATE_BLOCK" ] && block_with "$GATE_BLOCK"
  subagent_summary
  [ -n "$REVIEW_NOTE" ] && feedback "Before you finish:
$REVIEW_NOTE"
  finish
fi

# Other repos the main agent touched (a worktree next to the session's repo).
gate_repos "$active" "$main_list" "$root"
[ -n "$GATE_BLOCK" ] && block_with "$GATE_BLOCK"

if ! gate_prepare "$root"; then
  [ -n "$REVIEW_NOTE" ] && feedback "Before you finish:
$REVIEW_NOTE"
  finish
fi

check_gate "$active"
[ -n "$GATE_BLOCK" ] && block_with "$GATE_BLOCK"
review_gate
[ -n "$GATE_BLOCK" ] && block_with "$GATE_BLOCK"
subagent_summary "$root"
cd "$root"

# Reminders never chain on a hook-driven continuation (review notes still reach the agent once).
if [ "$active" = "true" ]; then
  [ -n "$REVIEW_NOTE" ] && feedback "Before you finish:
$REVIEW_NOTE"
  finish
fi

changed="$( { git diff --name-only "$base" 2>/dev/null; git ls-files -o --exclude-standard 2>/dev/null; } | sort -u)"
msgs="$REVIEW_NOTE"

# ---------- 2. docs reminder ----------
if printf '%s\n' "$changed" | grep -qE '^(src|app|routes|resources|lib|database|charts|k8s|scripts)/|^Makefile$'; then
  if ! printf '%s\n' "$changed" | grep -qE '(^|/)(AGENTS|README)\.md$|^docs/|^\.claude/rules/'; then
    k="$(printf '%s' "$changed" | hash_stdin)"
    if [ "$(cat "$sd/docs-reminded" 2>/dev/null || true)" != "$k" ]; then
      printf '%s\n' "$k" > "$sd/docs-reminded"
      msgs="${msgs:+$msgs
}- Source files changed but AGENTS.md, README.md, docs/ and .claude/rules/ did not. If commands, layout, behaviour or a gotcha changed, update them; otherwise say \"docs unchanged: <reason>\"."
    fi
  fi
fi

# ---------- 3. handoff reminder ----------
unfinished=""
[ -n "$porcelain" ] && unfinished="uncommitted changes"
plan="$(ls -t docs/exec-plans/active/*.md 2>/dev/null | head -1 || true)"
if [ -n "$plan" ] && grep -qE '^- \[ \]' "$plan" 2>/dev/null; then
  unfinished="${unfinished:+$unfinished, }open items in $plan"
fi
if [ -n "$unfinished" ] && ! printf '%s\n' "$changed" | grep -qE '^PROGRESS\.md$'; then
  k="$(printf '%s|%s' "$unfinished" "$(printf '%s' "$porcelain" | hash_stdin)" | hash_stdin)"
  if [ "$(cat "$sd/progress-reminded" 2>/dev/null || true)" != "$k" ]; then
    printf '%s\n' "$k" > "$sd/progress-reminded"
    msgs="${msgs:+$msgs
}- Work looks unfinished ($unfinished) and PROGRESS.md was not updated. Add a short handoff at the top of PROGRESS.md: done, next step, blockers, how to verify. Keep it uncommitted if the user has not asked for a commit."
  fi
fi

[ -n "$msgs" ] && feedback "Before you finish:
$msgs"
finish
