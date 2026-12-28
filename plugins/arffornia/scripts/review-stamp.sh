#!/usr/bin/env bash
# Review state for the in-session review gate (stop.sh) and the arffornia:review skill.
# State lives in .git/claude-harness/ of the current worktree; nothing is committed.
#
#   review-stamp.sh status                  what to review: full diff vs base, or delta since the last review;
#                                           review_needed=now|batch|no, and the range of the default branch
#                                           no batch review covered yet
#   review-stamp.sh diff [--stat]           print that diff (untracked files included)
#   review-stamp.sh base <origin/parent>|default
#                                           this branch is stacked: compare it to its parent branch
#   review-stamp.sh record --level L --counts "Findings: ..." [--blocking N] [--findings FILE.json]
#                                           stamp the current tree as reviewed (one round)
#   review-stamp.sh defer --reason "..."    no review here, the orchestrator does it (kept for the branch
#                                           until a review is recorded; reviewed stays "no")
#   review-stamp.sh label [--round N] <id> <fixed|wrong|intended|noise> [note]   (default: latest round)
#                                           what happened to a finding (feeds evals via the PR body)
#   review-stamp.sh batch-done <commit> --counts "Findings: ..."
#                                           the batch review covered the default branch up to <commit>
#   review-stamp.sh summary                 Markdown block for the PR body, with a machine-readable marker
#
# FILE.json for --findings: [{"id":"F1","severity":"blocking|major|minor|pre-existing",
#   "lens":"correctness|security|rules-tests|...","path":"src/x.ts:42","title":"one line"}]
# Needs git and jq (macOS 15+ ships jq; else `brew install jq` or nix).
set -euo pipefail
. "$(dirname "$0")/lib.sh"

die() { printf 'review-stamp: %s\n' "$*" >&2; exit 1; }
have git || die "git is required"
root="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git work tree"
cd "$root"
git rev-parse --verify --quiet HEAD >/dev/null || die "the repository has no commit yet"
sd="$(state_dir)" || die "cannot create .git/claude-harness"
ST="$sd/review-stamp"
LOG="$sd/reviews.jsonl"
need_jq() { have jq || die "jq is required (macOS: built in since 15, or \`brew install jq\`; nix: \`nix shell nixpkgs#jq\`)"; }

branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached)"
base="$(base_rev)"
same_branch() { [ "$(kv_get "$ST" branch)" = "$branch" ]; }
cur_round() { local r=0; same_branch && r="$(kv_get "$ST" round)"; case "$r" in ''|*[!0-9]*) r=0 ;; esac; printf '%s' "$r"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# A plain ref: every worktree of the clone shares it, and no push or fetch carries it.
BATCH_REF=refs/batch-review/last

# review_needed <tree>: now (high-risk files, or every change is gated), batch, or no.
review_needed() {
  if review_ignored_repo || is_reviewed "$ST" "$1" || [ "$(code_lines_changed "$base")" = 0 ]; then echo no
  elif review_every_change || [ -n "$(high_risk_files "$base" "$1")" ]; then echo now
  else echo batch
  fi
}

cmd="${1:-status}"; [ $# -gt 0 ] && shift
case "$cmd" in
  status)
    tree="$(snapshot_tree)" || die "cannot snapshot the work tree"
    round="$(cur_round)"
    reviewed=no; is_reviewed "$ST" "$tree" && reviewed=yes   # same rule as the Stop gate
    lines="$(code_lines_changed "$base")"
    printf 'branch=%s\nbase=%s\ntree=%s\nreviewed=%s\nround=%s\nmax_rounds=%s\ncode_lines_changed=%s\n' \
      "$branch" "$base" "$tree" "$reviewed" "$round" "$(review_max_rounds)" "$lines"
    parent_base >/dev/null && printf 'stacked_on=%s\n' "$(kv_get "$sd/review-base" ref)"
    [ "$reviewed" = no ] && df="$(deferral_file)" && printf 'deferred=%s\n' "$(kv_get "$df" reason)"
    printf 'review_needed=%s\n' "$(review_needed "$tree")"
    if main="$(git rev-parse --verify --quiet "refs/remotes/origin/$(default_branch)")"; then
      if last="$(git rev-parse --verify --quiet "$BATCH_REF")"; then from="$last"
      else last=never; from="$(git describe --tags --abbrev=0 "$main" 2>/dev/null || true)"
      fi
      printf 'batch_last=%s\nbatch_range=%s\nbatch_commits=%s\nbatch_code_lines=%s\n' "$last" "${from:+$from..}$main" \
        "$(git rev-list --count "${from:+$from..}$main")" "$(code_lines_between "${from:-$(git hash-object -t tree /dev/null)}" "$main" || true)"
    fi
    if [ "$round" -gt 0 ]; then
      printf 'mode=delta\nlast_snapshot=%s\nlast_counts=%s\n' "$(kv_get "$ST" commit)" "$(kv_get "$ST" counts)"
    else
      printf 'mode=full\n'
    fi
    ;;
  diff)
    stat=""; [ "${1:-}" = "--stat" ] && stat="--stat"
    cur="$(snapshot_commit)" || die "cannot snapshot the work tree"
    from="$base"
    if [ "$(cur_round)" -gt 0 ] && last="$(kv_get "$ST" commit)" && last="$(reviewed_rev "$last")"; then
      from="$last"
    fi
    # Secret-like files (same rule as the guard: is_secret_path) never reach the transcript,
    # even when untracked and not ignored; .example/.sample files are reviewed normally.
    set -- -- .
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if is_secret_path "$f"; then
        set -- "$@" ":(exclude,literal)$f"
        printf 'review-stamp: not shown (secret-like path): %s\n' "$f" >&2
      fi
    done <<EOF_NAMES
$(git diff --name-only "$from" "$cur" 2>/dev/null)
EOF_NAMES
    # shellcheck disable=SC2086
    git --no-pager diff $stat "$from" "$cur" "$@"
    ;;
  base)
    parent="${1:-}"
    [ -n "$parent" ] || die "usage: base <origin/parent>|default"
    if [ "$parent" = default ]; then rm -f "$sd/review-base"; echo "Compared to origin/$(default_branch) again."; exit 0; fi
    case "$parent" in origin/*) ;; *) parent="origin/$parent" ;; esac
    [ "$branch" != detached ] || die "not on a branch"
    [ "$parent" != "origin/$branch" ] || die "$parent is this branch itself"
    git show-ref --verify --quiet "refs/remotes/$parent" || die "no remote branch $parent (git fetch, or push the parent first)"
    main="$(main_base)" || die "no common commit with origin/$(default_branch)"
    pb="$(git merge-base HEAD "$parent" 2>/dev/null)" || die "$parent shares no commit with this branch"
    git merge-base --is-ancestor "$pb" "$main" && die "this branch is not stacked on $parent: everything they share is already on origin/$(default_branch)"
    # Otherwise pushing the same commits under a second name would hide them from the review.
    [ "$pb" != "$(git rev-parse HEAD)" ] || die "$parent already contains every commit of this branch, nothing of its own is left to review"
    pr="not checked (no GitHub access)"
    if gh_ok; then
      need_jq
      slug="$(git remote get-url origin | sed -E 's#^.*github\.com[:/]+##; s#\.git$##; s#/+$##')"
      pr="$(with_timeout 10 gh api "repos/$slug/pulls?state=all&head=${slug%%/*}:${parent#origin/}" --jq '.[0].html_url // empty' 2>/dev/null)" || die "cannot ask GitHub for the pull request of $parent; try again"
      [ -n "$pr" ] || die "$parent has no pull request, so its commits are reviewed nowhere. Open one for it first, or keep origin/$(default_branch) as the base"
    fi
    printf 'branch=%s\nref=%s\ncommit=%s\npr=%s\n' "$branch" "$parent" "$pb" "$pr" > "$sd/review-base"
    printf 'Compared to %s from now on (its pull request: %s).\n' "$parent" "$pr"
    ;;
  record)
    level="" counts="" blocking="" findings=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --level) level="${2:-}"; shift 2 ;;
        --counts) counts="${2:-}"; shift 2 ;;
        --blocking) blocking="${2:-}"; shift 2 ;;
        --findings) findings="${2:-}"; shift 2 ;;
        *) die "unknown option $1" ;;
      esac
    done
    [ -n "$counts" ] || die "--counts \"Findings: ...\" is required"
    need_jq
    if [ -z "$blocking" ]; then
      blocking="$(printf '%s' "$counts" | sed -n 's/.*blocking \([0-9][0-9]*\).*/\1/p' | head -n 1)"
    fi
    case "$blocking" in ''|*[!0-9]*) blocking=0 ;; esac
    fjson="[]"
    if [ -n "$findings" ]; then
      [ -f "$findings" ] || die "no such file: $findings"
      fjson="$(jq -c 'if type=="array" then . else error("findings must be a JSON array") end' "$findings")" || die "invalid findings JSON"
    fi
    tree="$(snapshot_tree)" || die "cannot snapshot the work tree"
    commit="$(snapshot_commit "$tree")" || die "cannot create the snapshot commit"
    round=$(( $(cur_round) + 1 ))
    {
      printf 'tree=%s\ncommit=%s\nbranch=%s\nbase=%s\nround=%s\nlevel=%s\nblocking=%s\ncounts=%s\ndate=%s\n' \
        "$tree" "$commit" "$branch" "$base" "$round" "$level" "$blocking" "$counts" "$(now)"
    } > "$ST.tmp" && mv "$ST.tmp" "$ST"
    df="$(deferral_file)" && rm -f "$df"   # the deferred review has now taken place
    jq -nc --arg d "$(now)" --arg b "$branch" --arg base "$base" --arg t "$tree" --arg c "$commit" \
      --argjson r "$round" --arg l "$level" --arg counts "$counts" --argjson blk "$blocking" --argjson f "$fjson" \
      '{type:"review", date:$d, branch:$b, base:$base, tree:$t, snapshot:$c, round:$r, level:$l, counts:$counts, blocking:$blk, findings:($f | map(. + {round:$r}))}' >> "$LOG"
    printf 'Recorded review round %s for %s (tree %s): %s\n' "$round" "$branch" "${tree:0:12}" "$counts"
    ;;
  batch-done)
    upto="${1:-}"; counts=""
    [ "${2:-}" = --counts ] && counts="${3:-}"
    [ -n "$upto" ] && [ -n "$counts" ] || die "usage: batch-done <commit> --counts \"Findings: ...\""
    upto="$(git rev-parse --verify --quiet "$upto^{commit}")" || die "no such commit: $1"
    git merge-base --is-ancestor "$upto" "refs/remotes/origin/$(default_branch)" 2>/dev/null || die "$1 is not on origin/$(default_branch)"
    if last="$(git rev-parse --verify --quiet "$BATCH_REF")" && ! git merge-base --is-ancestor "$last" "$upto"; then
      die "$1 is older than the last batch review (${last:0:12})"
    fi
    git -c user.name=arffornia -c user.email=harness@localhost update-ref --create-reflog -m "$counts" "$BATCH_REF" "$upto"
    printf 'Batch review recorded up to %s: %s\n' "${upto:0:12}" "$counts"
    ;;
  defer)
    reason=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --reason) [ $# -ge 2 ] || die "--reason needs a text"; reason="$2"; shift 2 ;;
        *) die "unknown option $1" ;;
      esac
    done
    reason="$(printf '%s' "$reason" | tr '\n\r\t' '   ' | tr -d '<>`' | cut -c1-300)"
    [ "${#reason}" -ge 10 ] || die "--reason must quote the rule or brief that gives the review to the orchestrator"
    [ "$branch" != detached ] || die "not on a branch"
    tree="$(snapshot_tree)" || die "cannot snapshot the work tree"
    is_reviewed "$ST" "$tree" && die "this tree already has a review stamp, nothing to defer"
    if df="$(deferral_file)"; then echo "Already deferred: $(kv_get "$df" reason)"; exit 0; fi
    printf 'branch=%s\ntree=%s\ndate=%s\nreason=%s\n' "$branch" "$tree" "$(now)" "$reason" > "$sd/review-deferred"
    printf 'Review of %s deferred to the orchestrator. The tree is still NOT reviewed: say so in your report, and put the output of `review-stamp.sh summary` in the PR body.\n' "$branch"
    ;;
  label)
    lr=""; [ "${1:-}" = "--round" ] && { lr="${2:-}"; shift 2; }
    [ $# -ge 2 ] || die "usage: label [--round N] <finding-id> <fixed|wrong|intended|noise> [note]"
    case "$2" in fixed|wrong|intended|noise) ;; *) die "label must be fixed, wrong, intended or noise" ;; esac
    need_jq
    r="$(cur_round)"
    [ "$r" -gt 0 ] || die "no review recorded on this branch yet"
    if [ -n "$lr" ]; then
      case "$lr" in ''|*[!0-9]*) die "--round needs a number" ;; esac
      [ "$lr" -ge 1 ] && [ "$lr" -le "$r" ] || die "no round $lr on this branch (latest is $r)"
      r="$lr"
    fi
    # A label applies to that id in the latest round (each round numbers its findings from F1).
    jq -nc --arg d "$(now)" --arg b "$branch" --arg id "$1" --arg l "$2" --arg n "${3:-}" --argjson r "$r" \
      '{type:"label", date:$d, branch:$b, round:$r, id:$id, label:$l, note:$n}' >> "$LOG"
    printf 'Labelled %s (round %s) as %s\n' "$1" "$r" "$2"
    ;;
  summary)
    need_jq
    if parent_base >/dev/null; then
      printf 'Compared to `%s` (%s), not to the default branch.\n\n' "$(kv_get "$sd/review-base" ref)" "$(kv_get "$sd/review-base" pr)"
    fi
    tree="$(snapshot_tree)" || die "cannot snapshot the work tree"
    if df="$(deferral_file)" && ! is_reviewed "$ST" "$tree"; then
      printf '### Not reviewed: deferred to the orchestrator\nNo independent review covers this tree. Reason given on %s: %s\n\n' "$(kv_get "$df" date)" "$(kv_get "$df" reason)"
      jq -nrc --arg b "$branch" --arg t "$tree" --arg d "$(kv_get "$df" date)" --arg r "$(kv_get "$df" reason)" \
        '"<!-- arffornia-review-deferred v1 " + ({branch:$b, tree:$t, date:$d, reason:$r} | tojson | gsub("--"; "-\\u002d")) + " -->\n"'
    fi
    if ! df="$(deferral_file)"; then
      case "$(review_needed "$tree")" in
        batch) printf '### Not reviewed yet: waits for the batch review\nNo independent review covers this tree. It touches no high-risk path, so it is reviewed with the rest of the default branch in the next batch.\n\n' ;;
        now) printf '### Not reviewed: high-risk change\nNo independent review covers this tree, and it touches high-risk paths.\n\n' ;;
      esac
    fi
    [ -f "$LOG" ] || { printf 'No in-session review recorded on this branch.\n'; exit 0; }
    jq -rs --arg b "$branch" '
      [ .[] | select(.branch == $b) ] as $all
      | [ $all[] | select(.type == "review") ] as $rev
      | ( [ $all[] | select(.type == "label") ] | map({("\(.round // 0)/\(.id)"): .label}) | add // {} ) as $lab
      | ( [ $rev[].findings[]? ] | map(. + {label: ($lab["\(.round // 0)/\(.id)"] // "unlabelled")})
          | unique_by("\(.round // 0)/\(.id)") ) as $f
      | if ($rev | length) == 0 then "No in-session review recorded on this branch."
        else
          "### In-session review\n"
          + "Rounds: \($rev | length) · last: \($rev[-1].counts) · risk: \($rev[-1].level)\n"
          + ( if ($f | length) == 0 then "No confirmed findings.\n"
              else ($f | map("- R\(.round // 0).\(.id) · \(.severity) · \(.lens) · `\((.path // "") | tostring | gsub("[`<>]"; ""))` · \((.title // "") | tostring | gsub("[<>]"; "")) → **\(.label)**") | join("\n")) + "\n" end )
          + "\n<!-- arffornia-review v1 " + ({rounds: ($rev | length), level: $rev[-1].level, counts: $rev[-1].counts,
               findings: ($f | map({round, id, severity, lens, path, title, label}))} | tojson | gsub("--"; "-\\u002d")) + " -->"
        end' "$LOG"
    ;;
  *) die "unknown command $cmd (status | diff | base | record | batch-done | defer | label | summary)" ;;
esac
