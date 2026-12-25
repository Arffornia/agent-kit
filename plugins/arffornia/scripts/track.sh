#!/usr/bin/env bash
# PostToolUse (Edit, Write, MultiEdit, NotebookEdit, Bash): record the repos this agent changed,
# per session and agent (main agent = "main"), under ${XDG_STATE_HOME:-~/.local/state}/arffornia-harness/.
# stop.sh and subagent-stop.sh gate those repos, so a session started at a multi-repo root, or a
# subagent working in another worktree, still gets make check and the review gate.
# After `git worktree add`, names the install command when the new worktree lacks node_modules or vendor.
# Bash: every segment that looks like it writes (seg_modifies) records the repo it runs in.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
read_input

have git || exit 0
[ -n "$(json_get .session_id)" ] || exit 0
case "$(json_get .tool_name)" in
  Edit|Write|MultiEdit|NotebookEdit) record_touched "$(target_dir)" ;;
  Bash)
    cmd="$(json_get .tool_input.command)"
    [ -n "$cmd" ] || exit 0
    while IFS= read -r d; do
      [ -n "$d" ] && record_touched "$d"
    done <<EOF_DIRS
$(bash_modified_dirs "$cmd" "$(work_dir)")
EOF_DIRS
    wt="$(added_worktree "$cmd" "$(work_dir)")"
    if [ -n "$wt" ] && cd "$wt" && missing="$(deps_missing)" && [ -n "$missing" ]; then
      emit_context PostToolUse "The new worktree $wt has no $missing, so its checks fail before they start. Install from the lockfiles, in the repo's dev shell when it has one: bash \"$SCRIPTS_DIR/worktree-deps.sh\" \"$wt\""
    fi
    ;;
esac
exit 0
