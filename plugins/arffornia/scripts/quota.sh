#!/usr/bin/env bash
# PreToolUse (Agent, Workflow): refuse to launch an agent when the 5-hour quota is at or above
# ARFFORNIA_QUOTA_5H_MAX percent (default 70). An agent cut by the limit loses its prompt cache, and
# restarting it burns the next window. The status line writes the snapshot read here
# (~/.claude/usage-snapshot.json). Missing, unreadable or from a window that has ended: allow.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

snapshot="${ARFFORNIA_USAGE_SNAPSHOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/usage-snapshot.json}"
[ -r "$snapshot" ] && have jq || exit 0
max="${ARFFORNIA_QUOTA_5H_MAX:-70}"
case "$max" in ''|*[!0-9]*) max=70 ;; esac

over="$(jq -r --argjson max "$max" --argjson now "$(date +%s)" '
  .rate_limits.five_hour | select((.used_percentage | type) == "number" and (.resets_at | type) == "number")
  | select(.resets_at > $now and .used_percentage >= $max)
  | "\(.used_percentage | floor) \(.resets_at | floor)"' "$snapshot" 2>/dev/null)" || exit 0
[ -n "$over" ] || exit 0
used="${over% *}"; resets_at="${over#* }"
reset="$(local_time "$resets_at")"

printf 'Blocked by the arffornia quota rule: the 5-hour quota is at %s%% (limit for new agents: %s%%). It resets at %s, local time.\nDo this instead: let the running agents finish, do small work yourself, and launch this agent after %s. If it cannot wait, tell the user the quota is the reason: only they can raise the limit (ARFFORNIA_QUOTA_5H_MAX).\n' \
  "$used" "$max" "$reset" "$reset" >&2
exit 2
