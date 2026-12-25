#!/usr/bin/env bash
# Install what the lockfiles ask for in a checkout that lacks it (a new worktree has no node_modules
# and no vendor), in the repo's nix dev shell when it has one. Run by the agent, never by a hook:
# package install scripts must stay inside the agent's own sandbox and permissions.
#   worktree-deps.sh [dir]
set -euo pipefail
. "$(dirname "$0")/lib.sh"
cd "${1:-.}"
cd "$(git rev-parse --show-toplevel)"

missing="$(deps_missing)"
[ -n "$missing" ] || { echo "worktree-deps: nothing missing in $PWD"; exit 0; }
case " $missing " in *" node_modules "*) in_dev_shell npm ci --prefer-offline --no-audit --no-fund ;; esac
case " $missing " in *" vendor "*) in_dev_shell composer install --no-interaction --prefer-dist --no-progress ;; esac
still="$(deps_missing)"
[ -z "$still" ] || { echo "worktree-deps: still missing in $PWD: $still" >&2; exit 1; }
echo "worktree-deps: installed $missing in $PWD"
