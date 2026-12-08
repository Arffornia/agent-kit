#!/usr/bin/env bash
# SubagentStop: the Stop gates (gates.sh) for every repo this subagent touched (track.sh records
# them per session and agent_id). Hook input cwd is the session's start dir, not where the
# subagent worked, so without the record a subagent in a worktree would never be gated.
# Loop safety: the check gate only re-runs on a changed tree after a failure, the review gate asks
# once per tree state, and notes are given once.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/gates.sh"
read_input

[ "${ARFFORNIA_SKIP_CHECK:-}" = "1" ] && exit 0
have git || exit 0
[ -n "$(json_get .agent_id)" ] || exit 0
list="$(touched_file)" || exit 0
[ -f "$list" ] || exit 0

# Only the repos this agent changed (vs the tree before its first change): readers pass.
changed="$(mktemp "${TMPDIR:-/tmp}/arffornia-sub.XXXXXX")" || exit 0
trap 'rm -f "$changed"' EXIT
while IFS= read -r r; do
  [ -n "$r" ] && agent_changed "$r" && printf '%s\n' "$r" >> "$changed"
done < "$list"
gate_repos "$(json_get .stop_hook_active)" "$changed" "" "sub-$(json_get .agent_id)"
reason="$GATE_BLOCK"
[ -n "$REVIEW_NOTE" ] && reason="${reason:+$reason

}Before you finish:
$REVIEW_NOTE"
[ -n "$reason" ] || exit 0
if have jq; then jq -nc --arg r "$reason" '{decision:"block", reason:$r}'
else printf '%s\n' "$reason" >&2; exit 2; fi
