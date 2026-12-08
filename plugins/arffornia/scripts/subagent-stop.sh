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

gate_repos "$(json_get .stop_hook_active)" "$list"
reason="$GATE_BLOCK"
[ -n "$REVIEW_NOTE" ] && reason="${reason:+$reason

}Before you finish:
$REVIEW_NOTE"
[ -n "$reason" ] || exit 0
if have jq; then jq -nc --arg r "$reason" '{decision:"block", reason:$r}'
else printf '%s\n' "$reason" >&2; exit 2; fi
