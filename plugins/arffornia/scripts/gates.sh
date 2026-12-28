#!/usr/bin/env bash
# The check gate and the review gate, shared by stop.sh (Stop) and subagent-stop.sh
# (SubagentStop). Sourced after lib.sh, never executed. A gate never exits: it sets GATE_BLOCK
# (reason to block) or REVIEW_NOTE (one-time note), and the caller decides how to answer.
#
#  Check gate: when the branch has changes, `make check` must pass. A pass is cached per tree
#  state (HEAD + diff + untracked content), so an unchanged tree is never rebuilt. With
#  stop_hook_active=true it only re-runs if the tree changed since the last failure.
#  It runs in the repo's nix dev shell (in_dev_shell, lib.sh). A red check in a checkout without
#  node_modules or vendor names the install command, and re-runs once they are there.
#  Review gate: when this session (or this subagent) changed high-risk files (high_risk_files, lib.sh),
#  the branch changes at least ARFFORNIA_REVIEW_MIN_LINES lines of code (default 10; docs, lockfiles
#  and generated files excluded) and the current tree has no review stamp, ask ONCE per tree state for
#  the arffornia:review skill, at most ARFFORNIA_REVIEW_MAX_ROUNDS rounds (default 1) per branch.
#  Any other change passes in silence and waits for the batch review of the default branch.
#  ARFFORNIA_REVIEW_GATE=every asks for every change, up to 3 rounds. A review deferred to the orchestrator (review-stamp.sh defer) lets a
#  subagent stop; the main agent is told once, and the tree stays unreviewed until a stamp.

GATE_BLOCK=""
REVIEW_NOTE=""

# gate_prepare <root>: cd into the repo; sets sd, base, head, porcelain. Fails when there is
# nothing to gate (no commit yet, or no change on the branch).
gate_prepare() {
  cd "$1" 2>/dev/null || return 1
  git rev-parse --verify --quiet HEAD >/dev/null || return 1
  sd="$(state_dir)" || return 1
  base="$(base_rev)"
  head="$(git rev-parse HEAD 2>/dev/null || echo none)"
  porcelain="$(git status --porcelain 2>/dev/null || true)"
  [ -n "$porcelain" ] || [ "$base" != "$head" ]
}

tree_key() {
  {
    git rev-parse HEAD
    git diff HEAD
    git ls-files -o --exclude-standard | while IFS= read -r u; do
      [ -f "$u" ] && { printf '%s ' "$u"; hash_stdin < "$u"; }
    done
  } 2>/dev/null | hash_stdin
}

# check_gate <stop_hook_active> [where]: run in the repo after gate_prepare.
check_gate() {
  local active="$1" where="${2:-}" key log missing failed ref
  has_make_target check && have make || return 0
  key="$(tree_key)"
  [ "$(cat "$sd/check-ok" 2>/dev/null || true)" != "$key" ] || return 0
  missing="$(deps_missing)"
  failed="$key${missing:+ missing $missing}"   # installing them does not change the tree key
  # Stopped again without changing anything since the failure: let it stop (it must report red).
  if [ "$active" = "true" ] && [ "$(cat "$sd/check-failed" 2>/dev/null || true)" = "$failed" ]; then return 0; fi
  log="$sd/check.log"
  if in_dev_shell make check >"$log" 2>&1 </dev/null; then
    printf '%s\n' "$key" > "$sd/check-ok"; rm -f "$sd/check-failed"
  else
    printf '%s\n' "$failed" > "$sd/check-failed"
    ref="$(dev_shell_ref)"
    GATE_BLOCK="${where:+$where: }make check fails${ref:+ (run with \`nix develop $ref -c make check\`)}, so the work is not done. Fix it and stop again, or, if it cannot be fixed here, tell the user it is red and why (full log: $log). Last 40 lines:
$(tail -n 40 "$log")"
    [ -n "$missing" ] && GATE_BLOCK="${where:+$where: }$missing missing in this checkout (a new worktree starts without them). Run \`bash \"$SCRIPTS_DIR/worktree-deps.sh\" \"$PWD\"\` first, then stop again.
$GATE_BLOCK"
  fi
  return 0
}

# review_state: run in the repo after gate_prepare. Sets RG_LINES, RG_TREE, RG_RISK (high-risk files).
# Returns 0 = needs a review, 1 = no review needed, 2 = reviewed (stamp matches).
review_state() {
  local min="${ARFFORNIA_REVIEW_MIN_LINES:-10}" sf start="" delta
  RG_RISK=""
  [ "${ARFFORNIA_SKIP_REVIEW:-}" = "1" ] && return 1
  review_ignored_repo && return 1
  RG_LINES="$(code_lines_changed "$base")"
  [ "${RG_LINES:-0}" -ge "$min" ] || return 1
  RG_TREE="$(snapshot_tree)" || return 1
  # A session that changed no code (questions, reading, reporting, a PROGRESS.md handoff) is
  # never asked to review. A subagent answers only for what changed since its own first edit: the
  # tree may hold other sessions' work.
  start="$(agent_start_tree "$PWD")"
  [ -z "$start" ] && sf="$(session_tree_file)" && [ -f "$sf" ] && start="$(cat "$sf")"
  if [ -n "$start" ]; then
    [ "$start" = "$RG_TREE" ] && return 1
    if delta="$(code_lines_between "$start" "$RG_TREE")"; then
      [ "$delta" = 0 ] && return 1
      [ "$delta" -lt "$RG_LINES" ] && RG_LINES="$delta"
    fi
  fi
  is_reviewed "$sd/review-stamp" "$RG_TREE" && return 2
  review_every_change && return 0
  RG_RISK="$(high_risk_files "$base" "$RG_TREE" "$start")"
  [ -n "$RG_RISK" ] || return 1
  return 0
}

# review_gate [root] [asker]: run in the repo after gate_prepare. With a root, the messages name
# the repo and tell the agent to run the review from inside it. The "asked once per tree" marker
# is per asker (main or a subagent id), so a subagent that ignores the request does not use up
# the main agent's.
review_gate() {
  local root="${1:-}" asked="$sd/review-asked${2:+-$(safe_name "$2")}" cap rc=0 st branch round blocking what why stack deferral where="" inside=""
  cap="$(review_max_rounds)"
  review_state || rc=$?
  [ "$rc" = 1 ] && return 0
  if [ -n "$root" ]; then
    where="Repo $root: "
    inside=" from inside that repo: prefix every command with \`cd \"$root\" &&\` (the skill and review-stamp.sh work on the repo of the current directory)"
  fi
  st="$sd/review-stamp"
  branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached)"
  round=0
  [ "$(kv_get "$st" branch)" = "$branch" ] && round="$(kv_get "$st" round)"
  case "$round" in ''|*[!0-9]*) round=0 ;; esac
  if [ "$rc" = 2 ]; then
    blocking="$(kv_get "$st" blocking)"
    if [ "${blocking:-0}" != "0" ] && [ "$(cat "$sd/review-blocking-told" 2>/dev/null || true)" != "$RG_TREE" ]; then
      printf '%s\n' "$RG_TREE" > "$sd/review-blocking-told"
      REVIEW_NOTE="${REVIEW_NOTE:+$REVIEW_NOTE
}- ${where}The review of this tree confirmed $blocking blocking finding(s) and the tree has not changed since. Fix them, each with a test that fails without the fix, or tell the user which ones you left open and why. Label each finding: bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh\" label <id> fixed|wrong|intended|noise."
    fi
    return 0
  fi
  if deferral="$(deferral_file)"; then
    case "${2:-}" in sub-*) return 0 ;; esac   # root Stop lists it to the orchestrator
    [ "$(cat "$sd/deferral-told" 2>/dev/null || true)" = "$RG_TREE" ] && return 0
    printf '%s\n' "$RG_TREE" > "$sd/deferral-told"
    REVIEW_NOTE="${REVIEW_NOTE:+$REVIEW_NOTE
}- ${where}The review of $branch is deferred to the orchestrator ($(kv_get "$deferral" reason)), so this tree is NOT reviewed. If you are the orchestrator, review it and record the stamp before any merge. Otherwise say \"not reviewed, deferred\" in your report."
    return 0
  fi
  [ "$(cat "$asked" 2>/dev/null || true)" = "$RG_TREE" ] && return 0   # asked once for this tree
  printf '%s\n' "$RG_TREE" > "$asked"
  if [ "$round" -ge "$cap" ]; then
    REVIEW_NOTE="${REVIEW_NOTE:+$REVIEW_NOTE
}- ${where}Review round cap reached ($round/$cap on $branch): the changes made after the last review are not independently reviewed. Say so in your report (\"not re-reviewed after round $round\"); the batch review covers them."
    return 0
  fi
  what="Run the arffornia:review skill now (in-session mode)$inside"
  [ "$round" -gt 0 ] && what="Run the arffornia:review skill now for round $((round+1))/$cap: a delta review of what changed since the last review (the skill reads the range from the stamp)$inside"
  stack=""
  if ! parent_base >/dev/null; then
    stack="$(stack_candidates | head -n 3 | tr '\n' ' ')"
    [ -n "$stack" ] && stack=" This branch contains commits of ${stack% }, not on the default branch. If it is stacked on one of them, first run \`bash \"$SCRIPTS_DIR/review-stamp.sh\" base origin/<parent>\` so that only its own change is counted and reviewed."
  fi
  if [ -n "$RG_RISK" ]; then
    why="it touches high-risk paths: $(printf '%s\n' "$RG_RISK" | head -n 5 | tr '\n' ',' | sed 's/,$//; s/,/, /g'). The harness rule set by the repository owner (agent-kit GOLDEN_PRINCIPLES #9, docs/HARNESS.md) is that a high-risk change gets an independent review before hand-back, even when the prompt did not mention it"
  else
    why="ARFFORNIA_REVIEW_GATE=every asks for a review of every change"
  fi
  GATE_BLOCK="${where}Before handing back: this session changed $RG_LINES lines of code, the current tree has no independent review, and $why.$stack $what. It sends fresh finder subagents and one verifier over the diff (they never saw this conversation), keeps only confirmed findings and writes a review stamp. Then fix the confirmed blocking and major findings, or explain in your report why not. If your brief forbids review agents or gives the review to the orchestrator, do not review and do not argue: run \`bash \"$SCRIPTS_DIR/review-stamp.sh\" defer --reason \"<the rule, quoted>\"\`$inside once, then stop. The pull request will say that no review took place. If the user asked for no review, they can set ARFFORNIA_SKIP_REVIEW=1."
  return 0
}

# gate_repos <stop_hook_active> <file of repo roots> [skip root] [asker]: both gates over each repo
# (check first; the review gate only after a green check). Block reasons are joined in GATE_BLOCK.
gate_repos() {
  local active="$1" list="$2" skip="${3:-}" asker="${4:-}" r blocks=""
  [ -f "$list" ] || return 0
  while IFS= read -r r; do
    [ -n "$r" ] && [ "$r" != "$skip" ] || continue
    gate_prepare "$r" || continue
    GATE_BLOCK=""
    check_gate "$active" "Repo $r"
    [ -z "$GATE_BLOCK" ] && review_gate "$r" "$asker"
    [ -n "$GATE_BLOCK" ] && blocks="${blocks:+$blocks

}$GATE_BLOCK"
  done < "$list"
  GATE_BLOCK="$blocks"
  return 0
}
