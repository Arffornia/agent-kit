#!/usr/bin/env bash
# PostToolUse and PostToolUseFailure (every tool): count the tool calls of each subagent and tell it
# to wrap up at ARFFORNIA_AGENT_CALLS_WARN (default 60), then once more, firmer, at
# ARFFORNIA_AGENT_CALLS_MAX (default 100). Never blocks. Every turn of a long agent rereads its whole
# context: over 21-27 December 2026, agents over 50 turns were 64% of all token cost.
# It runs after every tool call, so no git and no python, and nothing at all for the main agent.
set -euo pipefail
input="$(cat)"
case "$input" in *'"agent_id"'*) ;; *) exit 0 ;; esac
command -v jq >/dev/null 2>&1 || exit 0
IFS="$(printf '\t')" read -r session agent event <<EOF_IDS || exit 0
$(printf '%s' "$input" | jq -r 'select(.session_id and .agent_id) | [.session_id, .agent_id, .hook_event_name // "PostToolUse"] | map(gsub("[^A-Za-z0-9._-]"; "_")) | @tsv' 2>/dev/null)
EOF_IDS
[ -n "${agent:-}" ] || exit 0

dir="${XDG_STATE_HOME:-$HOME/.local/state}/arffornia-harness/$session"
[ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || exit 0
printf . >> "$dir/$agent.calls" 2>/dev/null || exit 0
calls="$(wc -c < "$dir/$agent.calls")"; calls=$((calls))

warn="${ARFFORNIA_AGENT_CALLS_WARN:-60}"; max="${ARFFORNIA_AGENT_CALLS_MAX:-100}"
case "$warn" in ''|*[!0-9]*) warn=60 ;; esac
case "$max" in ''|*[!0-9]*) max=100 ;; esac

# mkdir as a once-only marker: parallel tool calls can both see a count past the threshold.
if [ "$calls" -ge "$max" ] && mkdir "$dir/$agent.told-max" 2>/dev/null; then
  mkdir "$dir/$agent.told-warn" 2>/dev/null || :
  text="You have made $calls tool calls, past the limit of $max for one agent. Stop now: do not start anything new. Commit what works, write the short handoff (done, next step, how to verify) and return it as your final report. A fresh agent takes the next step."
elif [ "$calls" -ge "$warn" ] && mkdir "$dir/$agent.told-warn" 2>/dev/null; then
  text="You have made $calls tool calls. Each further call rereads your whole context, so long agents cost the most. Finish the current step, commit it if you changed files, write a short handoff (done, next step, how to verify) and plan to stop before $max calls. If the task needs more, say in your report what a fresh agent should do next."
else
  exit 0
fi
jq -nc --arg e "$event" --arg t "$text" '{hookSpecificOutput:{hookEventName:$e, additionalContext:$t}}'
