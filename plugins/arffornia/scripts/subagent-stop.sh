#!/usr/bin/env bash
# SubagentStop: the Stop gates (gates.sh) for every repo this subagent touched (track.sh records
# them per session and agent_id). Hook input cwd is the session's start dir, not where the
# subagent worked, so without the record a subagent in a worktree would never be gated.
# Loop safety: the check gate only re-runs on a changed tree after a failure, the review gate asks
# once per tree state, and notes are given once.
# Process hygiene (hygiene.sh): what still runs from the worktrees this subagent changed is told
# once per set, as non-blocking context (or appended to a block reason). A subagent that changed
# nothing (finders, verifiers, explorers) gets no list: answering it would replace its report.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/gates.sh"
. "$(dirname "$0")/hygiene.sh"
read_input
finish() { # no block: the hygiene list, when any, as context
  [ -n "$HYGIENE_MSG" ] && emit_context SubagentStop "$HYGIENE_MSG"
  exit 0
}

have git || finish
[ -n "$(json_get .agent_id)" ] || finish
list="$(touched_file)" || finish
[ -f "$list" ] || finish

# Only the repos this agent changed (vs the tree before its first change): readers pass.
changed="$(mktemp "${TMPDIR:-/tmp}/arffornia-sub.XXXXXX")" || finish
trap 'rm -f "$changed"' EXIT
while IFS= read -r r; do
  [ -n "$r" ] && agent_changed "$r" && printf '%s\n' "$r" >> "$changed"
done < "$list"
# Non-blocking context needs jq; without it the list would be marked told and never shown.
have jq && hygiene_check "sub-$(json_get .agent_id)" "$(cat "$changed")"
[ "${ARFFORNIA_SKIP_CHECK:-}" = "1" ] && finish
gate_repos "$(json_get .stop_hook_active)" "$changed" "" "sub-$(json_get .agent_id)"
reason="$GATE_BLOCK"
[ -n "$REVIEW_NOTE" ] && reason="${reason:+$reason

}Before you finish:
$REVIEW_NOTE"
[ -n "$reason" ] || finish
reason="$reason

Your final message is all the agent that launched you receives: once this is settled, give your full report in it, not only an answer to this hook."
[ -n "$HYGIENE_MSG" ] && reason="$reason

$HYGIENE_MSG"
if have jq; then jq -nc --arg r "$reason" '{decision:"block", reason:$r}'
else printf '%s\n' "$reason" >&2; exit 2; fi
