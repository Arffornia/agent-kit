#!/usr/bin/env bash
# UserPromptExpansion on /arffornia:autorise-infra: the owner lets this session merge pull requests of
# the infra repo for 1 to 12 hours (`3h`), or takes it back (`stop`). guard.sh reads the grant.
# Not UserPromptSubmit: that event also fires on text an agent controls (a scheduled prompt, a message
# from another session, a background agent's report). A command in such text is never expanded, and
# the skill has disable-model-invocation, so only a typed command gets here. Limits: docs/GUARDS.md.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
read_input
have jq || exit 0

[ "$(json_get .hook_event_name)" = UserPromptExpansion ] || exit 0
[ "$(json_get .expansion_type)" = slash_command ] || exit 0
case "$(json_get .command_name)" in arffornia:autorise-infra|autorise-infra) ;; *) exit 0 ;; esac

refuse() { jq -nc --arg r "$1" '{decision:"block", reason:$r}'; exit 0; }
[ -z "$(json_get .agent_id)" ] || refuse "Only the owner can type this command."
grant="$(infra_grant_file)" || refuse "No session id: nothing was granted."

args="$(json_get .command_args | tr -d '[:space:]')"
case "$args" in
  stop)
    rm -f "$grant"
    emit_context UserPromptExpansion "The owner removed the infra grant: gh pr merge on infra is blocked again in this session."
    ;;
  [1-9]h|1[0-2]h)
    until=$(( $(date +%s) + ${args%h} * 3600 ))
    mkdir -p "$(dirname "$grant")"
    printf 'expires=%s\n' "$until" > "$grant"
    emit_context UserPromptExpansion "The owner allows gh pr merge on the infra repo in this session until $(local_time "$until"). Everything else the guard blocks stays blocked."
    ;;
  *) refuse "Usage: /arffornia:autorise-infra <1 to 12>h, or /arffornia:autorise-infra stop. Nothing was granted." ;;
esac
