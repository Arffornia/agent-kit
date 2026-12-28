#!/usr/bin/env bash
# Shared helpers for the arffornia plugin hooks. Sourced, never executed.
# Portable bash (3.2+): no associative arrays, no mapfile, no ${var,,}.
# Rule: a missing tool means "do nothing quietly", never a failed hook.

HOOK_INPUT=""
# shellcheck disable=SC2034  # read by the scripts that source this file
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Read the hook's JSON input from stdin once.
read_input() {
  if [ -t 0 ]; then HOOK_INPUT="{}"; else HOOK_INPUT="$(cat)"; fi
}

have() { command -v "$1" >/dev/null 2>&1; }

# json_get <jq filter>: read a field from the hook input. Empty when jq is missing.
json_get() {
  if have jq; then
    printf '%s' "$HOOK_INPUT" | jq -r "$1 // empty" 2>/dev/null || true
  elif have python3; then
    # Minimal fallback for simple dotted paths like .tool_input.command
    printf '%s' "$HOOK_INPUT" | python3 -c '
import json, sys
path = sys.argv[1].lstrip(".").split(".")
try:
    v = json.load(sys.stdin)
    for p in path:
        v = v.get(p) if isinstance(v, dict) else None
    if v is None: v = ""
    print(v if isinstance(v, str) else json.dumps(v))
except Exception:
    pass' "$1" 2>/dev/null || true
  fi
}

# with_timeout <seconds> <cmd...>: run with a deadline, even without coreutils timeout.
with_timeout() {
  local t="$1"; shift
  if have timeout; then timeout "$t" "$@"; return $?; fi   # portable-ok (guarded)
  if have gtimeout; then gtimeout "$t" "$@"; return $?; fi
  "$@" &
  local pid=$!
  ( sleep "$t"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  local watcher=$!
  local rc=0
  wait "$pid" || rc=$?
  kill "$watcher" 2>/dev/null || true
  return "$rc"
}

# sha1 of stdin, portable (sha1sum, shasum, openssl, cksum as last resort).
hash_stdin() {
  if have sha1sum; then sha1sum | cut -c1-40
  elif have shasum; then shasum | cut -c1-40
  elif have openssl; then openssl sha1 | awk '{print $NF}'
  else cksum | awk '{print $1}'
  fi
}

# The directory Claude is working in: input cwd, else CLAUDE_PROJECT_DIR, else $PWD.
work_dir() {
  local d
  d="$(json_get .cwd)"
  [ -n "$d" ] && [ -d "$d" ] || d="${CLAUDE_PROJECT_DIR:-$PWD}"
  printf '%s' "$d"
}

# phys_path <path>: the path with symlinked directories resolved (pwd -P), even when the file or
# some parent directories do not exist yet. macOS needs it: /tmp and /var are symlinks to
# /private/..., and git reports the physical repo root while Claude passes the logical path.
phys_path() {
  local p="$1" d tail
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  d="$(dirname -- "$p")"; tail="$(basename -- "$p")"
  while [ ! -d "$d" ] && [ "$d" != / ]; do tail="$(basename -- "$d")/$tail"; d="$(dirname -- "$d")"; done
  d="$(cd "$d" 2>/dev/null && pwd -P)" || { printf '%s' "$p"; return 0; }
  printf '%s/%s' "${d%/}" "$tail"
}

# Hook input cwd stays the session start dir, for subagents too, even after `cd repo && ...`.
# A session started at a multi-repo root (not a git repo) would see "no repo" everywhere, so the
# repo is resolved from what the tool acts on: the edited file, or where a Bash command cds to.

# split_segments <cmd>: one simple command per line (split on ; && || | and subshell markers).
split_segments() { printf '%s\n' "$1" | tr ';|&`()' '\n\n\n\n\n\n' | sed 's/^[[:space:]]*\$*//'; }   # portable-ok (|& is data here)

# resolve_dir <word> <base dir>: the directory a cd argument names (unquoted, ~ expanded), or empty.
resolve_dir() {
  local to="${1//[\'\"]/}"
  [ -n "$to" ] || to="$HOME"
  case "$to" in "\$HOME"*) to="$HOME${to#\$HOME}" ;; "\${HOME}"*) to="$HOME${to#\$\{HOME\}}" ;; esac
  case "$to" in "~"*) to="$HOME${to#\~}" ;; /*) ;; *) to="$2/$to" ;; esac
  [ -d "$to" ] && printf '%s' "$to"
  return 0
}

# seg_words <segment>: SEG_WORDS = the words after leading VAR=value, sudo, env, time, ...
seg_words() {
  local i=0
  SEG_WORDS=()
  # shellcheck disable=SC2206
  read -r -a SEG_WORDS <<<"$1" || true
  [ "${#SEG_WORDS[@]}" -gt 0 ] || return 0
  while [ "$i" -lt "${#SEG_WORDS[@]}" ]; do
    case "${SEG_WORDS[$i]}" in
      -*) break ;;
      *=*|sudo|env|command|time|nohup|exec|builtin|then|do|else|if|while|'{'|'!'|xargs) i=$((i+1)) ;;
      *) break ;;
    esac
  done
  if [ "$i" -ge "${#SEG_WORDS[@]}" ]; then SEG_WORDS=(); else SEG_WORDS=("${SEG_WORDS[@]:$i}"); fi
}

# git_c_dir <base dir> <words...>: the directory of `git -C <dir>` (words start at git), else empty.
git_c_dir() {
  local base="$1" prev="" w; shift
  shift   # git
  for w in "$@"; do
    [ "$prev" = "-C" ] && { resolve_dir "$w" "$base"; return 0; }
    case "$w" in -*) prev="$w" ;; *) [ "$prev" = "-c" ] || return 0; prev="" ;; esac
  done
}

# bash_target_dir <cmd> <start dir>: the directory the command acts in, following leading
# `cd <dir>` / `pushd <dir>` segments up to the first other command, or that command's `git -C`.
bash_target_dir() {
  local d="$2" seg cmd g
  while IFS= read -r seg; do
    seg_words "$seg"
    [ "${#SEG_WORDS[@]}" -gt 0 ] || continue
    cmd="${SEG_WORDS[0]//[\'\"]/}"
    case "$cmd" in
      cd|pushd) g="$(resolve_dir "${SEG_WORDS[1]:-}" "$d")"; [ -n "$g" ] && d="$g"; continue ;;
      git) g="$(git_c_dir "$d" "${SEG_WORDS[@]}")"; [ -n "$g" ] && d="$g" ;;
    esac
    break
  done <<EOF_SEGS
$(split_segments "$1")
EOF_SEGS
  printf '%s' "$d"
}

# target_file: the file a file tool (Edit, Write, MultiEdit, NotebookEdit, Read) acts on.
target_file() {
  local f
  f="$(json_get .tool_input.file_path)"
  [ -n "$f" ] || f="$(json_get .tool_input.notebook_path)"
  printf '%s' "$f"
}

# target_dir: the directory the tool acts on: the file's nearest existing parent, the Bash
# command's cd / git -C target, else work_dir (Stop, SessionStart, other tools).
target_dir() {
  local f d c
  f="$(target_file)"
  if [ -n "$f" ]; then
    case "$f" in /*) ;; *) f="$(work_dir)/$f" ;; esac
    d="$(dirname -- "$f")"
    while [ ! -d "$d" ] && [ "$d" != / ]; do d="$(dirname -- "$d")"; done
    printf '%s' "$d"; return 0
  fi
  c="$(json_get .tool_input.command)"
  if [ -n "$c" ]; then bash_target_dir "$c" "$(work_dir)"; return 0; fi
  work_dir
}

# repo_root: top level of the git work tree the tool acts on (see target_dir), or fail.
repo_root() {
  have git || return 1
  git -C "$(target_dir)" rev-parse --show-toplevel 2>/dev/null
}

# Per-session record of the repos each agent touched (main agent = "main"), outside any repo so a
# multi-repo root session can find them at Stop / SubagentStop.
harness_state_base() { printf '%s/arffornia-harness' "${XDG_STATE_HOME:-$HOME/.local/state}"; }
safe_name() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }
# touched_file [agent]: <base>/<session>/<agent>.touched (agent defaults to the input agent_id).
touched_file() {
  local sid a
  sid="$(json_get .session_id)"; [ -n "$sid" ] || return 1
  a="${1-$(json_get .agent_id)}"; [ -n "$a" ] || a=main
  printf '%s/%s/%s.touched' "$(harness_state_base)" "$(safe_name "$sid")" "$(safe_name "$a")"
}
# local_time <epoch>: HH:MM in the machine's time zone.
local_time() { date -d "@$1" '+%H:%M' 2>/dev/null || date -r "$1" '+%H:%M' 2>/dev/null || printf 'epoch %s' "$1"; }   # portable-ok

# infra_grant_file: this session's grant to merge on infra. Written by owner-grant.sh only.
infra_grant_file() {
  local sid
  sid="$(json_get .session_id)"; [ -n "$sid" ] || return 1
  printf '%s/%s/infra-merge.grant' "$(harness_state_base)" "$(safe_name "$sid")"
}
# infra_granted_until: end of the grant (epoch), or fail when there is none or it has expired.
infra_granted_until() {
  local f until
  f="$(infra_grant_file)" || return 1
  until="$(kv_get "$f" expires)"
  case "$until" in ''|*[!0-9]*) return 1 ;; esac
  [ "$until" -gt "$(date +%s)" ] || return 1
  printf '%s' "$until"
}
# record_touched <dir>: append the repo root of <dir> to this agent's touched file (deduped).
record_touched() {
  local root f
  root="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || return 0
  f="$(touched_file)" || return 0
  if [ ! -d "$(dirname "$f")" ]; then
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    find "$(harness_state_base)" -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + 2>/dev/null || :
  fi
  touch "$(dirname "$f")" 2>/dev/null || :   # pruning goes by the dir mtime: keep live sessions
  grep -qxF "$root" "$f" 2>/dev/null || printf '%s\n' "$root" >> "$f" 2>/dev/null || :
  return 0
}

# record_agent_start <dir>: for a subagent, the tree of <dir>'s repo before its first change
# (first record per repo wins), so SubagentStop skips agents that only read (review finders,
# verifiers) even when a command of theirs looked like a write.
record_agent_start() {
  local root f t
  [ -n "$(json_get .agent_id)" ] || return 0
  root="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || return 0
  f="$(touched_file)" || return 0
  f="${f%.touched}.start"
  [ -f "$f" ] && awk -F '\t' -v r="$root" '$1 == r { found = 1 } END { exit !found }' "$f" && return 0
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  t="$(cd "$root" && snapshot_tree)" || return 0
  printf '%s\t%s\n' "$root" "$t" >> "$f" 2>/dev/null || :
  return 0
}
# agent_start_tree <root>: the tree this subagent found in that repo, or empty.
agent_start_tree() {
  local f
  [ -n "$(json_get .agent_id)" ] && f="$(touched_file)" || return 0
  awk -F '\t' -v r="$1" '$1 == r { print $2; exit }' "${f%.touched}.start" 2>/dev/null || true
}
# agent_changed <root>: the repo's tree differs from this agent's start record (true without one).
agent_changed() {
  local f start cur
  f="$(touched_file)" || return 0
  f="${f%.touched}.start"
  start="$(awk -F '\t' -v r="$1" '$1 == r { print $2; exit }' "$f" 2>/dev/null || true)"
  [ -n "$start" ] || return 0
  cur="$(cd "$1" && snapshot_tree)" || return 0
  [ "$cur" != "$start" ]
}

# seg_modifies <segment>: does this simple command look like it writes files? Unsure means yes:
# a false yes only costs a gate run on an unchanged tree.
seg_modifies() {
  local s sub i
  s="$(printf '%s' "$1" | sed -E 's#[0-9]*>>?[[:space:]]*/dev/(null|stderr|stdout)##g; s#[0-9]*>[[:space:]]*$##')"
  case "$s" in *">"*) return 0 ;; esac
  seg_words "$1"
  [ "${#SEG_WORDS[@]}" -gt 0 ] || return 1
  case "$(basename -- "${SEG_WORDS[0]//[\'\"]/}")" in
    cd|pushd|popd|ls|cat|head|tail|less|more|grep|rg|egrep|fgrep|wc|echo|printf|pwd|test|'['|which|type|\
    jq|yq|stat|file|diff|tree|sort|uniq|cut|tr|date|true|false|sleep|du|df|readlink|basename|dirname|\
    ps|id|whoami|hostname|uname|column|bat|nl|od|xxd|sha1sum|sha256sum|shasum|md5sum|awk|gh|man|\#*) return 1 ;;
    sed) case " ${SEG_WORDS[*]} " in *" -i"*|*" --in-place"*) return 0 ;; esac; return 1 ;;
    find) case " ${SEG_WORDS[*]} " in *" -delete "*|*" -exec "*|*" -execdir "*) return 0 ;; esac; return 1 ;;
    git)
      i=1
      while [ "$i" -lt "${#SEG_WORDS[@]}" ]; do
        case "${SEG_WORDS[$i]}" in -C|-c|--git-dir|--work-tree) i=$((i+2)) ;; -*) i=$((i+1)) ;; *) break ;; esac
      done
      sub="${SEG_WORDS[$i]:-}"
      case "$sub" in
        ''|status|log|diff|show|rev-parse|ls-files|ls-tree|grep|blame|describe|remote|fetch|config|branch|\
        cat-file|shortlog|reflog|for-each-ref|show-ref|symbolic-ref|merge-base|rev-list|name-rev|var|help|version|push) return 1 ;;
      esac
      return 0 ;;
  esac
  return 0
}

# bash_modified_dirs <cmd> <start dir>: one line per directory a segment that writes runs in
# (following cd / pushd and git -C).
bash_modified_dirs() {
  local d="$2" seg cmd g
  while IFS= read -r seg; do
    seg_words "$seg"
    [ "${#SEG_WORDS[@]}" -gt 0 ] || continue
    cmd="${SEG_WORDS[0]//[\'\"]/}"
    case "$cmd" in
      cd|pushd) g="$(resolve_dir "${SEG_WORDS[1]:-}" "$d")"; [ -n "$g" ] && d="$g"; continue ;;
    esac
    seg_modifies "$seg" || continue
    g=""; [ "$cmd" = git ] && g="$(git_c_dir "$d" "${SEG_WORDS[@]}")"
    printf '%s\n' "${g:-$d}"
  done <<EOF_SEGS
$(split_segments "$1")
EOF_SEGS
}

# added_worktree <cmd> <start dir>: the directory a `git worktree add` in this command created.
added_worktree() {
  local d="$2" seg g i w
  while IFS= read -r seg; do
    seg_words "$seg"
    [ "${#SEG_WORDS[@]}" -gt 0 ] || continue
    case "${SEG_WORDS[0]}" in
      cd|pushd) g="$(resolve_dir "${SEG_WORDS[1]:-}" "$d")"; [ -n "$g" ] && d="$g"; continue ;;
      git) ;;
      *) continue ;;
    esac
    case " ${SEG_WORDS[*]} " in *" worktree add "*) ;; *) continue ;; esac
    g="$(git_c_dir "$d" "${SEG_WORDS[@]}")"
    i=1
    while [ "${SEG_WORDS[$i]}" != add ]; do i=$((i+1)); done
    i=$((i+1))
    while [ "$i" -lt "${#SEG_WORDS[@]}" ]; do
      w="${SEG_WORDS[$i]}"
      case "$w" in -b|-B|--reason) i=$((i+2)) ;; -*) i=$((i+1)) ;; *) resolve_dir "$w" "${g:-$d}"; return 0 ;; esac
    done
  done <<EOF_SEGS
$(split_segments "$1")
EOF_SEGS
}

# Per-worktree state dir (check cache, reminders) and shared cache dir (gh data).
state_dir() {
  local g
  g="$(git rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  mkdir -p "$g/claude-harness" 2>/dev/null || return 1
  printf '%s' "$g/claude-harness"
}
cache_dir() {
  local g
  g="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || git rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  mkdir -p "$g/claude-harness/cache" 2>/dev/null || return 1
  printf '%s' "$g/claude-harness/cache"
}

# file_age_s <file>: seconds since last modification (large number when missing).
file_age_s() {
  local f="$1" m now
  [ -f "$f" ] || { echo 999999; return; }
  m="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)"   # portable-ok
  now="$(date +%s)"
  echo $(( now - m ))
}

# Default branch name (origin/HEAD), main as a fallback.
default_branch() {
  local b
  b="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)" && { printf '%s' "${b#origin/}"; return; }
  for b in main master; do
    git show-ref --verify --quiet "refs/remotes/origin/$b" && { printf '%s' "$b"; return; }
  done
  printf 'main'
}

# with_merged <rev> <other>: <rev> once <other> is merged into it: the newer one when one contains the
# other, else a dangling commit of their merge. A conflict keeps its markers in that tree, so the
# resolution made on the branch still shows in a diff. Falls back to <rev> (git < 2.38).
with_merged() {
  local t
  git merge-base --is-ancestor "$2" "$1" 2>/dev/null && { printf '%s' "$1"; return 0; }
  git merge-base --is-ancestor "$1" "$2" 2>/dev/null && { printf '%s' "$2"; return 0; }
  t="$(git merge-tree --write-tree "$1" "$2" 2>/dev/null | head -n 1 || true)"
  if [ -n "$t" ] && git cat-file -e "$t^{tree}" 2>/dev/null; then
    # Fixed identity and date: the same two revisions always give the same commit id.
    GIT_AUTHOR_NAME=arffornia GIT_AUTHOR_EMAIL=harness@localhost GIT_AUTHOR_DATE="2000-01-01T00:00:00Z" \
    GIT_COMMITTER_NAME=arffornia GIT_COMMITTER_EMAIL=harness@localhost GIT_COMMITTER_DATE="2000-01-01T00:00:00Z" \
      git commit-tree --no-gpg-sign "$t" -p "$1" -p "$2" -m "arffornia merged base" 2>/dev/null && return 0
  fi
  printf '%s' "$1"
}

main_base() { git merge-base HEAD "origin/$(default_branch)" 2>/dev/null; }

# parent_base: for a stacked branch (review-stamp.sh base), what HEAD already has of its parent.
# The recorded commit stands in once the parent's remote branch is gone.
parent_base() {
  local f ref sha
  f="$(state_dir)/review-base" || return 1
  [ "$(kv_get "$f" branch)" = "$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)" ] || return 1
  ref="$(kv_get "$f" ref)"; sha="$(kv_get "$f" commit)"
  [ -n "$ref" ] || return 1
  git merge-base HEAD "$ref" 2>/dev/null && return 0
  git merge-base --is-ancestor "$sha" HEAD 2>/dev/null && printf '%s' "$sha"
}

# base_rev: what this branch's own change is compared to: the merge base with the default branch,
# plus the parent branch's commits when the branch is stacked. HEAD when unknown.
base_rev() {
  local m p
  m="$(main_base)" || { git rev-parse HEAD 2>/dev/null; return; }
  p="$(parent_base)" || p=""
  if [ -n "$p" ]; then with_merged "$p" "$m"; else printf '%s\n' "$m"; fi
}

# reviewed_rev <stamped snapshot commit>: that snapshot plus what the branch merged since from the
# default branch or its parent, so a delta review holds only the branch's own changes.
reviewed_rev() {
  local r="$1" b
  git cat-file -e "$r^{commit}" 2>/dev/null || return 1
  for b in "$(main_base || true)" "$(parent_base || true)"; do
    [ -n "$b" ] && r="$(with_merged "$r" "$b")"
  done
  printf '%s' "$r"
}

# is_reviewed <stamp file> <current tree>: the stamp covers this tree: the same tree, or one whose only
# differences are docs, lockfiles, generated files and cleanly merged commits of the base.
is_reviewed() {
  local tree from
  tree="$(kv_get "$1" tree)"
  [ -n "$tree" ] || return 1
  [ "$tree" = "$2" ] && return 0
  from="$(reviewed_rev "$(kv_get "$1" commit)")" || from="$tree"
  [ "$(code_lines_between "$from" "$2" 2>/dev/null)" = 0 ]
}

# deferral_file: this branch's "review deferred to the orchestrator" record (review-stamp.sh defer),
# or fail. It never counts as a review: is_reviewed only reads the stamp.
deferral_file() {
  local f
  f="$(state_dir)/review-deferred" || return 1
  [ -f "$f" ] && [ "$(kv_get "$f" branch)" = "$(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached)" ] || return 1
  printf '%s' "$f"
}

# stack_candidates: remote branches HEAD contains that are neither on the default branch nor this
# branch itself: the likely parents of a stacked branch.
stack_candidates() {
  local own
  own="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  git for-each-ref --merged HEAD --no-merged "origin/$(default_branch)" --format='%(refname:short) %(objectname)' refs/remotes/origin 2>/dev/null \
    | awk -v own="origin/$own" -v head="$(git rev-parse HEAD)" '$1 != own && $2 != head { print $1 }' || true
}

# Is there gh, and is this repo on GitHub?
gh_ok() {
  have gh || return 1
  git remote get-url origin 2>/dev/null | grep -q 'github\.com' || return 1
  [ "${ARFFORNIA_NO_GH:-}" = "1" ] && return 1
  return 0
}

# Print one JSON object with hookSpecificOutput.additionalContext for <event>.
# Falls back to plain stdout (read as context on SessionStart/UserPromptSubmit).
emit_context() {
  local event="$1" text="$2"
  if have jq; then
    jq -nc --arg e "$event" --arg t "$text" '{hookSpecificOutput:{hookEventName:$e, additionalContext:$t}}'
  else
    case "$event" in
      SessionStart|UserPromptSubmit) printf '%s\n' "$text" ;;   # plain stdout is context here
      *) printf '%s\n' "$text" >&2; exit 2 ;;                   # elsewhere stderr+2 reaches Claude
    esac
  fi
}

# snapshot_tree: git tree id of the whole work tree (tracked + untracked, minus ignored), without
# touching the real index. Same content -> same id, so it is a cheap, exact "tree state" key.
# Seeds a temp index from the real one so unchanged files are not re-hashed.
snapshot_tree() {
  local g idx t
  g="$(git rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  idx="$(mktemp "${TMPDIR:-/tmp}/arffornia-idx.XXXXXX")" || return 1
  if [ -f "$g/index" ]; then cp "$g/index" "$idx" 2>/dev/null || :; else rm -f "$idx"; fi
  t="$(GIT_INDEX_FILE="$idx" git add -A . >/dev/null 2>&1 && GIT_INDEX_FILE="$idx" git write-tree 2>/dev/null)" || t=""
  rm -f "$idx"
  [ -n "$t" ] || return 1
  printf '%s' "$t"
}

# snapshot_commit [tree]: a dangling commit for the tree (parent HEAD), so `git diff A B` works
# between two reviewed states. Never moves a ref.
snapshot_commit() {
  local t="${1:-}"
  [ -n "$t" ] || t="$(snapshot_tree)" || return 1
  git commit-tree "$t" -p HEAD -m "arffornia review snapshot" 2>/dev/null \
    || git -c user.name=arffornia -c user.email=harness@localhost commit-tree "$t" -p HEAD -m "arffornia review snapshot"
}

# session_tree_file: where the work-tree id at the start of this session is kept (per session id).
session_tree_file() {
  local sid sd
  sid="$(json_get .session_id)"; [ -n "$sid" ] || return 1
  sd="$(state_dir)" || return 1
  printf '%s/session-%s.tree' "$sd" "$(printf '%s' "$sid" | tr -c 'A-Za-z0-9._-' '_')"
}

# record_session_tree: remember the work tree as this session found it (first call wins, so
# resume and compact keep the original). Keeps the 20 newest records.
record_session_tree() {
  local f t
  f="$(session_tree_file)" || return 0
  [ -f "$f" ] && return 0
  t="$(snapshot_tree)" || return 0
  printf '%s\n' "$t" > "$f" 2>/dev/null || return 0
  # shellcheck disable=SC2012
  ls -t "$(dirname "$f")"/session-*.tree 2>/dev/null | sed '1,20d' | while IFS= read -r old; do rm -f "$old"; done
  return 0
}

# is_secret_path <path>: secret-like file (keys, .env, credentials); .example/.sample files are not.
is_secret_path() { # <path>
  local p="${1//\\//}" b
  b="$(basename -- "$p" 2>/dev/null || printf '%s' "$p")"
  case "$b" in
    .env.example|.env.sample|.env.template|.env.dist|.env.testing.example|*.pub|*.example|*.sample) return 1 ;;
  esac
  case "$b" in
    .env|.env.*|*.pem|*.key|*.p12|*.pfx|*.jks|*.keystore|*.kdbx|*.tfvars|*.tfstate|*.tfstate.*) return 0 ;;
    id_rsa*|id_ecdsa*|id_ed25519*|id_dsa*|.netrc|.pgpass|.npmrc|.pypirc|.vault-token|kubeconfig*) return 0 ;;
    credentials.json|credentials|.credentials.json|.git-credentials|service-account*.json|*-sa-key.json|client_secret*.json) return 0 ;;
  esac
  case "/$p" in
    */secrets/*|*/.ssh/*|*/.aws/*|*/.kube/config|*/.docker/config.json|*/.config/gh/*|*/.gradle/gradle.properties|*/.gnupg/*|*/.config/gcloud/*) return 0 ;;
  esac
  return 1
}

# Paths that never need a code review on their own: docs, lockfiles, generated output, handoff.
review_exempt_path() {
  case "$1" in
    */SKILL.md|SKILL.md|*/agents/*.md|automations/*.md|*/references/*.md|.claude/*) return 1 ;;   # prompts are code
    *.md|docs/*|*/docs/*|LICENSE*|*.lock|package-lock.json|npm-shrinkwrap.json|pnpm-lock.yaml|gradle.lockfile) return 0 ;;
    src/generated/*|*.png|*.jpg|*.jpeg|*.gif|*.webp|*.ico|*.svg|*.ogg|*.wav) return 0 ;;
  esac
  return 1
}

# code_lines_changed <base>: added + deleted lines vs <base> (committed, staged, unstaged and
# untracked), excluding review_exempt_path files and binaries.
code_lines_changed() {
  local base="$1" a d f n total=0
  while IFS="$(printf '\t')" read -r a d f; do
    [ -n "$f" ] || continue
    review_exempt_path "$f" && continue
    case "$a" in -) total=$(( total + 10 )); continue ;; ''|*[!0-9]*) continue ;; esac   # binary: non-trivial
    [ $(( a + d )) -eq 0 ] && { total=$(( total + 1 )); continue; }                     # rename / mode change
    total=$(( total + a + d ))
  done <<EOF_NUMSTAT
$(git diff --numstat "$base" 2>/dev/null)
EOF_NUMSTAT
  while IFS= read -r f; do
    [ -n "$f" ] && [ -f "$f" ] || continue
    review_exempt_path "$f" && continue
    n="$(wc -l < "$f" 2>/dev/null | tr -d ' ')"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    total=$(( total + n ))
  done <<EOF_UNTRACKED
$(git ls-files -o --exclude-standard 2>/dev/null)
EOF_UNTRACKED
  printf '%s' "$total"
}

# code_lines_between <tree-ish A> <tree-ish B>: added + deleted code lines between two states
# (review_exempt_path files and binaries excluded). Empty when either object is missing.
code_lines_between() {
  local a d f total=0 out
  out="$(git diff --numstat "$1" "$2" 2>/dev/null)" || return 1
  # mode-only changes do not show in --numstat: count them as a change
  if [ -n "$(git diff --summary "$1" "$2" 2>/dev/null | grep ' mode change ' || true)" ]; then total=1; fi
  while IFS="$(printf '\t')" read -r a d f; do
    [ -n "$f" ] || continue
    review_exempt_path "$f" && continue
    case "$a" in -) total=$(( total + 10 )); continue ;; ''|*[!0-9]*) continue ;; esac   # binary: non-trivial
    [ $(( a + d )) -eq 0 ] && { total=$(( total + 1 )); continue; }                     # rename / mode change
    total=$(( total + a + d ))
  done <<EOF_BETWEEN
$out
EOF_BETWEEN
  printf '%s' "$total"
}

# Review policy. A high-risk change (a risk.yml rule that is deep or security) is reviewed before it
# is handed back; everything else waits for the batch review of the default branch.
# ARFFORNIA_REVIEW_GATE=every restores a review of every change, up to 3 rounds.
review_every_change() { [ "${ARFFORNIA_REVIEW_GATE:-}" = every ]; }
review_max_rounds() {
  if review_every_change; then printf '%s' "${ARFFORNIA_REVIEW_MAX_ROUNDS:-3}"; else printf '%s' "${ARFFORNIA_REVIEW_MAX_ROUNDS:-1}"; fi
}

# review_ignored_repo: repos of notes, never reviewed (names in ARFFORNIA_REVIEW_IGNORE_REPOS, default "ops").
review_ignored_repo() {
  local name
  name="$(git remote get-url origin 2>/dev/null || git rev-parse --show-toplevel)"
  name="${name%/}"; name="${name%.git}"; name="${name##*[/:]}"
  case " ${ARFFORNIA_REVIEW_IGNORE_REPOS-ops} " in *" $name "*) return 0 ;; esac
  return 1
}

# high_risk_files <base> <tree> [start tree]: "path [rule]" per high-risk file the branch changed, only
# those that also changed since <start tree> when given. The rules are the base's copy, so a change cannot
# lower its own risk. Rules that cannot be read count as high risk: fail towards asking.
high_risk_files() {
  local base="$1" tree="$2" start="${3:-}" files own f p code="" rules out
  files="$(git -c core.quotePath=false diff --name-only --no-renames "$base" "$tree" 2>/dev/null)" || { echo "(the diff could not be read)"; return 0; }
  if [ -n "$start" ] && own="$(git -c core.quotePath=false diff --name-only --no-renames "$start" "$tree" 2>/dev/null)"; then
    files="$(LC_ALL=C comm -12 <(printf '%s\n' "$files" | LC_ALL=C sort) <(printf '%s\n' "$own" | LC_ALL=C sort))"
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    review_exempt_path "$f" || code="$code$f
"
  done <<EOF_FILES
$files
EOF_FILES
  [ -n "$code" ] || return 0
  rules="$(mktemp "${TMPDIR:-/tmp}/arffornia-risk.XXXXXX")" || { echo "(no temp file for the risk rules)"; return 0; }
  for p in risk.yml .github/risk.yml docs/agents/risk.yml; do
    git show "$base:$p" > "$rules" 2>/dev/null && break
    rm -f "$rules"
  done
  # No file at that path: risk.py uses its built-in rules.
  if out="$(printf '%s' "$code" | python3 "$SCRIPTS_DIR/../skills/review/scripts/risk.py" --gate --risk-file "$rules" 2>&1)"; then
    [ -z "$out" ] || printf '%s\n' "$out"
  else
    printf '(risk rules not readable, treated as high risk: %s)\n' "$(printf '%s' "$out" | tail -n 1 | cut -c1-160)"
  fi
  rm -f "$rules"
  return 0
}

# kv_get <file> <key>: value of a `key=value` line (empty when missing).
kv_get() { [ -f "$1" ] && sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1 || true; }

# dev_shell_ref: the nix dev shell this repo's commands run in (current dir = repo root), or empty.
# Its own flake wins (AGENTS.md may name another of its shells with `nix develop .#x -c make check`).
# Without a flake: the shell of the same line in AGENTS.md, only from the Arffornia organisation.
dev_shell_ref() {
  local declared=""
  have nix || return 0
  if [ -f AGENTS.md ]; then
    declared="$(grep -oE 'nix develop [A-Za-z0-9:/.#_-]+ -c make check' AGENTS.md 2>/dev/null | head -n 1 | cut -d' ' -f3 || true)"
  fi
  if [ -f flake.nix ]; then
    case "$declared" in .\#*) printf '%s' "$declared" ;; *) printf '.' ;; esac
  else
    case "$declared" in *..*) ;; github:Arffornia/*) printf '%s' "$declared" ;; esac
  fi
  return 0
}

# in_dev_shell <cmd...>: run it in dev_shell_ref, or directly when there is none. A shell that does
# not open says so and the command runs outside it, so its own result still decides.
in_dev_shell() {
  local ref opened rc=0
  ref="$(dev_shell_ref)"
  [ -n "$ref" ] || { "$@"; return $?; }
  opened="$(mktemp "${TMPDIR:-/tmp}/arffornia-shell.XXXXXX")" || { "$@"; return $?; }
  # shellcheck disable=SC2016  # expanded by the inner shell
  nix --extra-experimental-features 'nix-command flakes' develop "$ref" --no-write-lock-file \
    -c bash -c 'echo yes > "$1"; shift; exec "$@"' _ "$opened" "$@" || rc=$?
  if [ ! -s "$opened" ]; then
    printf 'arffornia: the dev shell %s did not open (exit %s), running outside it: %s\n' "$ref" "$rc" "$*"
    rc=0; "$@" || rc=$?
  fi
  rm -f "$opened"
  return "$rc"
}

# deps_missing: dependency directories a lockfile asks for and this checkout does not have (a new
# worktree starts without the ignored ones). Current dir = repo root.
deps_missing() {
  local m=""
  if [ -f package-lock.json ] && [ ! -e node_modules ] && grep -q '"node_modules/' package-lock.json; then m="node_modules"; fi
  if [ -f composer.lock ] && [ ! -e vendor/autoload.php ]; then m="${m:+$m }vendor"; fi
  printf '%s' "$m"
}

# Makefile helpers.
has_make_target() {
  [ -f Makefile ] || return 1
  grep -qE "^$1:" Makefile
}
# Does target <t> use $(FILE) / ${FILE} in its recipe?
make_target_takes_file() {
  [ -f Makefile ] || return 1
  awk -v t="$1" '
    $0 ~ "^"t":" { in_t=1; next }
    in_t && /^[^\t#]/ { in_t=0 }
    in_t && /\$[({]FILE[)}]/ { found=1 }
    END { exit found ? 0 : 1 }' Makefile
}
