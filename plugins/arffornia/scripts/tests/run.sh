#!/usr/bin/env bash
# Offline test suite for the plugin hook scripts. Builds a throwaway git repo (with a local
# bare "origin") under a temp dir and feeds each hook the JSON Claude Code would send.
# Usage: bash plugins/arffornia/scripts/tests/run.sh      (needs bash, git, jq, make)
set -uo pipefail
S="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export ARFFORNIA_NO_GH=1 GIT_CONFIG_GLOBAL=/dev/null XDG_STATE_HOME="$T/state"
# The process hygiene check scans a fixture, never the machine running the suite.
: > "$T/procs.none"
export ARFFORNIA_PROC_SNAPSHOT="$T/procs.none" ARFFORNIA_SYSTEMCTL="$T/no-systemctl" ARFFORNIA_AUTOMATION_STATE="$T/auto"
unset CLAUDE_PID ARFFORNIA_REVIEW_MAX_ROUNDS ARFFORNIA_REVIEW_IGNORE_REPOS
# The older review cases check the gate itself: every change asked, 3 rounds. The default policy
# (high risk now, the rest by batch) has its own section, "review by batch".
export ARFFORNIA_REVIEW_GATE=every
pass=0; fail=0
ok()  { pass=$((pass+1)); printf 'PASS %s\n' "$1"; }
ko()  { fail=$((fail+1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }

# ---------- fixture ----------
git init -q --bare "$T/remote.git"
git init -q -b main "$T/repo"; cd "$T/repo" || exit 1
git config user.email t@example.invalid; git config user.name test; git config commit.gpgsign false
git remote add origin "$T/remote.git"
cat > Makefile <<'EOF'
.PHONY: check test lint fmt build
check: lint test ## lint + tests
	@test ! -f FAIL || { echo "boom: FAIL file present"; exit 1; }
	@echo run >> .runs
test: ## unit tests
	@true
lint: ## lint one file
	@if [ -n "$(FILE)" ]; then ! grep -n 'BAD' $(FILE); fi
fmt: ## strip trailing spaces
	@if [ -n "$(FILE)" ]; then sed -i.bak 's/  *$$//' $(FILE) && rm -f $(FILE).bak; fi
build:
	@true
EOF
printf '.runs\n' > .gitignore
mkdir -p src; echo x > src/a.txt; git add -A; git commit -qm init
git push -q origin main 2>/dev/null; git fetch -q origin; git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git switch -qc feat/1-test; echo y >> src/a.txt; git commit -qam "feat: y"

hook() { # <script> <json> -> sets OUT, ERR, RC
  local e="$T/err"; RC=0
  OUT="$(printf '%s' "$2" | CLAUDE_PROJECT_DIR="$T/repo" bash "$S/$1" 2>"$e")" || RC=$?
  ERR="$(cat "$e")"
}
ctx() { printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // .reason // empty' 2>/dev/null; }

# ---------- guard ----------
g() { # <expect allow|block> <tool> <tool_input json>
  hook guard.sh "$(jq -nc --arg t "$2" --arg c "$T/repo" --argjson i "$3" '{tool_name:$t,cwd:$c,tool_input:$i}')"
  local got=allow; [ "$RC" = 2 ] && got=block
  if [ "$got" = "$1" ]; then ok "guard $1: $2 $3"; else ko "guard $1: $2 $3" "got $got rc=$RC $ERR"; fi
  if [ "$got" = block ] && ! printf '%s' "$ERR" | grep -q 'Do this instead'; then ko "guard message teaches a fix" "$ERR"; fi
}
b() { g "$1" Bash "$(jq -nc --arg c "$2" '{command:$c}')"; }
f() { g "$1" "$2" "$(jq -nc --arg p "$T/repo/$3" '{file_path:$p}')"; }

b block "git push --force origin feat/1-test"
b block "git push -f"
b block "git push origin +feat/1-test"
b allow "git push --force-with-lease origin feat/1-test"
b block "git push origin main"
b block "git push origin HEAD:main"
b block "cd sub && git push origin feat/1-test:master"
b block "git -C /tmp push origin main"
b allow "git push -u origin HEAD"
b block "git push --tags"
b block "git push origin --delete old"
b block "git push origin :old"
b allow "echo 'git push origin main'"
b allow "git reset --hard HEAD"            # clean tracked tree
echo z >> src/a.txt
b block "git reset --hard HEAD~1"
b allow "git reset --soft HEAD~1"
b block "git checkout -- ."
b allow "git checkout -- src/a.txt"
git checkout -q -- src/a.txt
echo u > src/untracked.txt
b block "git clean -fd"
b allow "git clean -n"
rm -f src/untracked.txt
b block "cat .env"
b block "head -5 config/.env.production"
b allow "cat .env.example"
b allow "cp .env.example .env"
b block "cp .env /tmp/x"
b block "grep KEY ~/.ssh/id_ed25519"
b allow "cat ~/.ssh/id_ed25519.pub"
b block "FOO=1 sudo cat secrets/db.txt"
b block "echo \$(cat key.pem)"
b allow "gh pr merge 12 --squash"
b allow "gh pr merge 12 --admin --squash"
b allow "gh api -X PUT repos/o/r/pulls/3/merge"
b block "gh pr merge 12 -R TheGostsniperfr/infra"
b block "gh pr merge --repo=thegostsniperfr/infra 12 --admin"
b block "gh pr merge https://github.com/TheGostsniperfr/infra/pull/12"
b block "gh api -X PUT repos/TheGostsniperfr/infra/pulls/3/merge"
b block "gh api -X POST /repos/TheGostsniperfr/infra/merges -f base=main -f head=x"
b block "GH_REPO=TheGostsniperfr/infra gh pr merge 12"
b block "gh api graphql -f query='mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
git init -q -b main "$T/infra"; git -C "$T/infra" remote add origin git@github.com:TheGostsniperfr/infra.git
b block "cd $T/infra && gh pr merge 12 --squash"
b block "cd ../infra && gh pr merge 12 --admin"
bi() { # <expect> <command>, run from the infra checkout
  hook guard.sh "$(jq -nc --arg c "$T/infra" --arg cmd "$2" '{tool_name:"Bash",cwd:$c,tool_input:{command:$cmd}}')"
  local got=allow; [ "$RC" = 2 ] && got=block
  if [ "$got" = "$1" ]; then ok "guard $1 (infra cwd): $2"; else ko "guard $1 (infra cwd): $2" "got $got rc=$RC $ERR"; fi
}
bi block "gh pr merge 12 --squash"
bi block "gh pr merge 12 --admin"
bi block "gh api -X PUT repos/{owner}/{repo}/pulls/3/merge"
bi allow "gh pr view 12"
b allow "gh pr view 12"
b block "pkill -f runClient"
b block "cd /tmp && pkill -9 -f 'java -Xmx4G net.minecraft'; sleep 1"
b block "pkill -KILL -f 'Xvfb :9.' || true"
b block "sudo pkill -fi gradle"
b block "pkill --signal TERM -u brian -f gradle"
b block "kill \$(pgrep -f vite)"
b block "pgrep -f vite | xargs kill"
b allow "pkill -f '[r]unClient'"              # does not match its own command line
b allow "pkill -f '^Xvfb :99'"
b allow "pkill -P 4242 -f vite"
b allow "pkill Xvfb"                           # by process name: never the shell
b allow "pgrep -af vite"
b allow "systemctl --user stop arf-vite"
b allow "kill \"\$(cat /tmp/vite.pid)\""
b allow "echo 'pkill -f vite'"
b block "gh release create v1.0.0"
b allow "npm ci && make check"
git switch -q main; b block "git push"; git switch -q feat/1-test; b allow "git push"
f block Edit package-lock.json
f block Write composer.lock
f allow Edit package.json
f block Write src/generated/resources/data/x.json
f block Edit docs/assets/diagrams/runtime.dark.png
f allow Edit docs/index.md
f allow Edit config/server/index.json          # no storage/ dir: not Provisioning
mkdir -p config/server/storage
f block Edit config/server/index.json
rm -rf config
f block Write .env
f allow Write .env.example
f block Edit vendor/x/y.php
f allow Edit build/icon.png                     # electron-builder resources are source
f block Read .env.local
f block Read infra/prod.tfvars
f allow Read README.md

# Paths through a symlinked directory (macOS: /var and /tmp are symlinks to /private/...).
ln -s "$T/repo" "$T/link"
gl() { g "$1" "$2" "$(jq -nc --arg p "$T/link/$3" '{file_path:$p}')"; }
gl block Write src/generated/resources/data/y.json
gl block Edit vendor/x/z.php
gl allow Edit src/a.txt
mkdir -p "$T/dotfiles/ssh"; ln -s "$T/dotfiles/ssh" "$T/repo/.ssh"
f block Write .ssh/authorized_keys            # secret dir behind a symlink (stow, home-manager)
rm -f "$T/repo/.ssh"

# ---------- post-edit ----------
printf 'hello   \nBAD line\n' > src/c.txt
hook post-edit.sh "$(jq -nc --arg p "$T/repo/src/c.txt" '{tool_name:"Edit",tool_input:{file_path:$p}}')"
c="$(ctx)"
printf '%s' "$c" | grep -q 'Formatted src/c.txt' && ok "post-edit reports formatting" || ko "post-edit reports formatting" "$c"
printf '%s' "$c" | grep -q '2:BAD line' && ok "post-edit returns lint findings" || ko "post-edit returns lint findings" "$c"
[ "$(head -1 src/c.txt)" = hello ] && ok "post-edit ran make fmt FILE=" || ko "post-edit ran make fmt FILE="
printf 'fine\n' > src/d.txt
hook post-edit.sh "$(jq -nc --arg p "$T/repo/src/d.txt" '{tool_input:{file_path:$p}}')"
[ -z "$OUT" ] && [ "$RC" = 0 ] && ok "post-edit silent on a clean file" || ko "post-edit silent on a clean file" "$OUT"
printf 'via link   \n' > src/e.txt
hook post-edit.sh "$(jq -nc --arg p "$T/link/src/e.txt" '{tool_name:"Edit",tool_input:{file_path:$p}}')"
[ "$(head -1 src/e.txt)" = "via link" ] && ok "post-edit works through a symlinked path" || ko "post-edit via symlink" "$OUT"
rm -f src/e.txt
rm -f src/c.txt src/d.txt

# ---------- stop ----------
echo dirty > src/b.txt
st() { hook stop.sh "{\"cwd\":\"$T/repo\",\"stop_hook_active\":${1:-false}}"; }
runs() { wc -l < .runs 2>/dev/null | tr -d ' ' || echo 0; }
st; c="$(ctx)"
[ "$(runs)" = 1 ] && ok "stop runs make check on a changed tree" || ko "stop runs make check" "runs=$(runs)"
printf '%s' "$c" | grep -q 'AGENTS.md' && ok "stop docs reminder" || ko "stop docs reminder" "$c"
printf '%s' "$c" | grep -q 'PROGRESS.md' && ok "stop PROGRESS.md reminder" || ko "stop PROGRESS.md reminder" "$c"
st; [ -z "$OUT" ] && [ "$(runs)" = 1 ] && ok "stop: cached pass, reminders once" || ko "stop cache/once" "out=$OUT runs=$(runs)"
touch FAIL; st
printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && printf '%s' "$OUT" | grep -q boom && ok "stop blocks on failing check with the log tail" || ko "stop blocks on failure" "$OUT"
st true; [ -z "$OUT" ] && ok "stop_hook_active + unchanged tree: allowed to stop" || ko "stop loop guard" "$OUT"
echo more >> src/b.txt; st true
printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && ok "stop_hook_active + changed tree: re-checked" || ko "stop re-check after change" "$OUT"
rm FAIL; st true; [ -z "$OUT" ] && ok "stop passes once fixed" || ko "stop passes once fixed" "$OUT"
touch FAIL; OUT="$(printf '{}' | ARFFORNIA_SKIP_CHECK=1 CLAUDE_PROJECT_DIR="$T/repo" bash "$S/stop.sh")"; [ -z "$OUT" ] && ok "ARFFORNIA_SKIP_CHECK=1 skips the gate" || ko "skip gate"; rm FAIL

# ---------- dev shell and dependencies of the check gate ----------
DV="$T/dev"; FB="$T/fakebin"; mkdir -p "$DV" "$FB"
cat > "$FB/nix" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$NIX_LOG"
[ "${NIX_BROKEN:-}" = 1 ] && { echo "error: no dev shell"; exit 1; }
while [ "$1" != -c ]; do shift; done
shift; IN_REPO_SHELL=1 exec "$@"
EOF
cat > "$FB/npm" <<'EOF'
#!/usr/bin/env bash
[ "$1" = ci ] && [ "${IN_REPO_SHELL:-}" = 1 ] && mkdir -p node_modules
EOF
chmod +x "$FB/nix" "$FB/npm"
git init -q -b main "$DV"
(
  cd "$DV" || exit 1
  git config user.email t@example.invalid; git config user.name test; git config commit.gpgsign false
  printf 'check:\n\t@test -n "$(IN_REPO_SHELL)" || { echo "wrong toolchain"; exit 1; }\n\t@test ! -f package-lock.json || test -d node_modules || { echo "vite: not found"; exit 1; }\n' > Makefile
  printf 'node_modules/\nvendor/\n' > .gitignore; git add -A; git commit -qm init
)
dst() { # [stop_hook_active]: stop.sh in the fixture with the fake nix
  : > "$T/nix.log"
  OUT="$(printf '{"cwd":"%s","stop_hook_active":%s}' "$DV" "${1:-false}" | NIX_LOG="$T/nix.log" PATH="$FB:$PATH" CLAUDE_PROJECT_DIR="$DV" bash "$S/stop.sh" 2>/dev/null)"
}
blocked() { printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null 2>&1; }
echo 1 > "$DV/n"; dst
blocked && printf '%s' "$OUT" | grep -q 'wrong toolchain' && [ ! -s "$T/nix.log" ] && ok "check gate: no flake and no declared shell runs plain make check" || ko "dev shell none" "$OUT"
echo '{}' > "$DV/flake.nix"; dst
! blocked && grep -q 'develop \. ' "$T/nix.log" && ok "check gate: a repo with a flake is checked in its own dev shell" || ko "dev shell flake" "$OUT $(cat "$T/nix.log")"
echo 2 > "$DV/n"; NIX_BROKEN=1; export NIX_BROKEN; dst; unset NIX_BROKEN
blocked && printf '%s' "$OUT" | grep -q 'did not open' && printf '%s' "$OUT" | grep -q 'wrong toolchain' && ok "check gate: a dev shell that does not open is said, and the check still decides" || ko "dev shell broken" "$OUT"
printf 'Run `nix develop .#web -c make check`.\n' > "$DV/AGENTS.md"; dst
! blocked && grep -q 'develop \.#web ' "$T/nix.log" && ok "check gate: AGENTS.md names another shell of the repo's flake" || ko "dev shell named" "$OUT $(cat "$T/nix.log")"
rm "$DV/flake.nix"; printf 'Run `nix develop github:Arffornia/agent-kit#full -c make check`.\n' > "$DV/AGENTS.md"; dst
! blocked && grep -q 'develop github:Arffornia/agent-kit#full ' "$T/nix.log" && ok "check gate: without a flake, the shell AGENTS.md declares" || ko "dev shell declared" "$OUT $(cat "$T/nix.log")"
printf 'Run `nix develop github:someone/else -c make check`.\n' > "$DV/AGENTS.md"; dst
blocked && [ ! -s "$T/nix.log" ] && ok "check gate: a shell from outside the organisation is never opened" || ko "dev shell foreign" "$OUT $(cat "$T/nix.log")"
echo '{}' > "$DV/flake.nix"; printf '{"packages":{"node_modules/vite":{}}}\n' > "$DV/package-lock.json"; dst
blocked && printf '%s' "$OUT" | grep -q 'node_modules missing' && printf '%s' "$OUT" | grep -q 'worktree-deps.sh' && ok "check gate: red without node_modules names the install command" || ko "deps hint" "$OUT"
dst true; [ -z "$OUT" ] && ok "check gate: still missing on a hook-driven stop, no loop" || ko "deps loop" "$OUT"
(cd / && NIX_LOG="$T/nix.log" PATH="$FB:$PATH" bash "$S/worktree-deps.sh" "$DV" >/dev/null 2>&1)
[ -d "$DV/node_modules" ] && ok "worktree-deps installs from the lockfile inside the dev shell" || ko "worktree-deps"
echo red > "$DV/node_modules/x"; NIX_BROKEN=1; export NIX_BROKEN; dst true; unset NIX_BROKEN
blocked && ! printf '%s' "$OUT" | grep -q 'node_modules missing' && ok "check gate: re-runs once the dependencies are there, and a red check still blocks" || ko "deps recheck" "$OUT"
(cd "$DV" && git add -A && git commit -qm lock && git worktree add -q -b wt "$T/dev-wt")
wta() { hook track.sh "$(jq -nc --arg c "$DV" --arg cmd "$1" '{session_id:"dv",cwd:$c,tool_name:"Bash",tool_input:{command:$cmd}}')"; }
wta "git worktree add -b wt ../dev-wt main"
ctx | grep -qF "worktree-deps.sh\" \"$T/dev/../dev-wt\"" && ok "track: a new worktree without node_modules names the install command" || ko "worktree hint" "$OUT"
mkdir "$T/dev-wt/node_modules"; wta "git worktree add -b wt ../dev-wt main"
[ -z "$OUT" ] && ok "track: silent when the worktree has its dependencies" || ko "worktree hint silent" "$OUT"

# ---------- review gate (stop.sh) + review-stamp.sh ----------
RS() { CLAUDE_PROJECT_DIR="$T/repo" bash "$S/review-stamp.sh" "$@"; }
HS="$(git rev-parse --absolute-git-dir)/claude-harness"
sst() { hook stop.sh "{\"cwd\":\"$T/repo\",\"stop_hook_active\":${2:-false},\"session_id\":\"$1\"}"; }
ss() { hook session-start.sh "{\"cwd\":\"$T/repo\",\"source\":\"${2:-startup}\",\"session_id\":\"$1\"}"; }
asked() { printf '%s' "$OUT" | grep -q 'arffornia:review'; }
git add -A >/dev/null; git commit -qm "wip: b" >/dev/null
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "line $i" >> src/code.txt; done
# A session that only reads is never asked for a review, even on a branch with unreviewed code.
ss s-ro; sst s-ro; ! asked && ok "review gate: read-only session is not asked" || ko "read-only session" "$OUT"
# The start tree is kept across compaction: change the tree, then a compact SessionStart must not reset it.
echo "line 13" >> src/code.txt; ss s-ro compact; sst s-ro
asked && ok "review gate: asks once the session changed code (compact keeps the start tree)" || ko "session changed" "$OUT"
# A session whose only change is docs (e.g. the PROGRESS.md handoff) is not asked either.
ss s-doc; echo "handoff note" >> PROGRESS.md; rm -f "$HS/review-asked"; sst s-doc
! asked && ok "review gate: docs-only session change is not asked" || ko "docs-only session" "$OUT"
rm -f "$HS/review-asked"
st; printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && asked && ok "review gate blocks a non-trivial unreviewed tree" || ko "review gate blocks" "$OUT"
st true; ! asked && ok "review gate asks only once per tree" || ko "review gate once" "$OUT"
grep -q '^mode=full$' <<<"$(RS status)" && ok "review-stamp status: full mode before any review" || ko "status full" "$(RS status)"
grep -q '^+line 12$' <<<"$(RS diff)" && ok "review-stamp diff includes untracked files" || ko "diff untracked" "$(RS diff | head)"
printf 'API_KEY=very-secret-value\n' > src/.env.local
d="$(RS diff 2>&1)"; ! printf '%s' "$d" | grep -q 'very-secret-value' && printf '%s' "$d" | grep -q 'not shown (secret-like path): src/.env.local' \
  && ok "review-stamp diff never prints secret-like files" || ko "diff secret" "$d"
rm -f src/.env.local
printf '[{"id":"F1","severity":"major","lens":"correctness","path":"src/code.txt:3","title":"off by one --> **x**"}]' > "$T/f.json"
RS record --level medium --counts "Findings: 1 (blocking 0, major 1, minor 0, pre-existing 0) · risk: medium" --findings "$T/f.json" >/dev/null \
  && ok "review-stamp record" || ko "record"
grep -q '^reviewed=yes$' <<<"$(RS status)" && ok "status: reviewed after record" || ko "reviewed=yes" "$(RS status)"
rm -f "$HS/review-asked"    # so the next case can only pass through the stamp check
st; ! asked && ok "review gate passes a stamped tree" || ko "stamped passes" "$OUT"
echo "more notes" >> PROGRESS.md; rm -f "$HS/review-asked"
st; ! asked && ok "review gate: docs-only change after a review keeps the stamp" || ko "docs after stamp" "$OUT"
echo "fix" >> src/code.txt
grep -q '^mode=delta$' <<<"$(RS status)" && ok "status: delta mode after a change" || ko "delta mode" "$(RS status)"
d="$(RS diff)"; printf '%s' "$d" | grep -q '^+fix$' && ! printf '%s' "$d" | grep -q '^+line 1$' && ok "delta diff only shows the change since the review" || ko "delta diff" "$d"
st; printf '%s' "$OUT" | grep -q 'round 2/3' && ok "review gate asks for a delta review (round 2/3)" || ko "round 2" "$OUT"
RS label F1 fixed "added bound check" >/dev/null && ok "review-stamp label" || ko "label"
RS label F1 maybe >/dev/null 2>&1 && ko "label rejects unknown values" || ok "label rejects unknown values"
printf '[{"id":"F1","severity":"blocking","lens":"security","path":"src/code.txt:9","title":"injection"}]' > "$T/f2.json"
RS record --level medium --counts "Findings: 1 (blocking 1, major 0, minor 0, pre-existing 0) · risk: medium" --findings "$T/f2.json" >/dev/null
rm -f "$HS/review-asked" "$HS/docs-reminded"
st; printf '%s' "$OUT" | grep -q '1 blocking finding' && ok "stamped tree with blocking findings: reminder" || ko "blocking reminder" "$OUT"
printf '%s' "$OUT" | grep -q 'AGENTS.md' && ok "review note does not swallow the docs/PROGRESS reminders" || ko "notes + reminders" "$OUT"
sm="$(RS summary)"
grep -q '<!-- arffornia-review v1 ' <<<"$sm" && grep -q 'R1.F1 · major · correctness .* \*\*fixed\*\*' <<<"$sm" && grep -q 'R2.F1 · blocking · security .* \*\*unlabelled\*\*' <<<"$sm" \
  && ok "summary keeps both rounds' F1 with their own labels" || ko "summary rounds" "$sm"
mk="$(printf '%s\n' "$sm" | sed -n 's/^<!-- arffornia-review v1 \(.*\) -->$/\1/p')"
[ -n "$mk" ] && printf '%s' "$mk" | jq -e '.findings | length == 2' >/dev/null && ! printf '%s' "$mk" | grep -q -- '-->' \
  && ok "summary marker is one parseable line, '-->' escaped" || ko "marker" "$sm"
echo "fix 2" >> src/code.txt; RS record --level medium --counts "Findings: 0 · risk: medium" >/dev/null
echo "fix 3" >> src/code.txt
st; printf '%s' "$OUT" | grep -q 'round cap reached' && ! printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null \
  && ok "review round cap: tells, does not block" || ko "round cap" "$OUT"
echo "fix 4" >> src/code.txt; rm -f "$HS/review-stamp" "$HS/review-asked"
OUT="$(printf '{}' | ARFFORNIA_SKIP_REVIEW=1 CLAUDE_PROJECT_DIR="$T/repo" bash "$S/stop.sh")"; ! asked && ok "ARFFORNIA_SKIP_REVIEW=1 skips the review gate" || ko "skip review" "$OUT"
rm -f "$HS/review-asked"; st; asked && ok "...and without it the same tree is asked (control)" || ko "skip control" "$OUT"
rm -f src/code.txt PROGRESS.md; git checkout -q -- . 2>/dev/null; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do echo "doc $i" >> docs-note.md; done
rm -f "$HS/review-stamp" "$HS/review-asked"
st; ! asked && ok "docs-only changes need no review" || ko "docs exempt" "$OUT"
rm -f docs-note.md; git reset -q --soft HEAD~1

# ---------- review-stamp edge cases (fresh repo) ----------
git init -q --bare "$T/r2.git"; git init -q -b main "$T/r2"
(
  cd "$T/r2" || exit 1
  git config user.email t@example.invalid; git config user.name test; git config commit.gpgsign false
  git remote add origin "$T/r2.git"; echo base > a.txt; git add -A; git commit -qm init
  git push -q origin main 2>/dev/null; git fetch -q origin; git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git switch -qc feat/2-edge
)
R2() { (cd "$T/r2" && bash "$S/review-stamp.sh" "$@"); }
R2 label F1 fixed >/dev/null 2>&1 && ko "label before any review is refused" || ok "label before any review is refused"
printf '//registry/:_authToken=npm-secret-token\n' > "$T/r2/.npmrc"; printf 'APP_KEY=\n' > "$T/r2/.env.example"
d="$(R2 diff 2>&1)"; ! printf '%s' "$d" | grep -q 'npm-secret-token' && printf '%s' "$d" | grep -q '^+APP_KEY=' \
  && ok "diff: hides .npmrc (guard's secret rule), still shows .env.example" || ko "diff secret rule" "$d"
rm -f "$T/r2/.npmrc"
for i in 1 2 3 4 5 6 7 8 9 10 11; do echo "x$i" >> "$T/r2/code.sh"; done
printf '[{"id":"F1","severity":"major","lens":"security","path":null,"title":"<<!--!---->> sneaky"}]' > "$T/f3.json"
R2 record --level high --counts "Findings: 1 (blocking 0, major 1, minor 0, pre-existing 0) · risk: high" --findings "$T/f3.json" >/dev/null
echo "notes" >> "$T/r2/README.md"
grep -q '^reviewed=yes$' <<<"$(R2 status)" && ok "status: docs-only change after the stamp stays reviewed (same rule as the gate)" || ko "status docs-only" "$(R2 status)"
echo "x12" >> "$T/r2/code.sh"
R2 record --level high --counts "Findings: 0 · risk: high" >/dev/null
R2 label --round 1 F1 wrong "not a bug" >/dev/null && ok "label --round targets an earlier round" || ko "label --round"
R2 label --round 9 F1 wrong >/dev/null 2>&1 && ko "label --round rejects a missing round" || ok "label --round rejects a missing round"
sm="$(R2 summary 2>&1)"; mk="$(printf '%s\n' "$sm" | sed -n 's/^<!-- arffornia-review v1 \(.*\) -->$/\1/p')"
grep -q 'R1.F1 .* \*\*wrong\*\*' <<<"$sm" && ! grep -q '<!--!' <<<"$sm" && [ -n "$mk" ] && printf '%s' "$mk" | jq -e '.findings|length==1' >/dev/null \
  && ok "summary survives null paths and nested comment markers in titles" || ko "summary hostile" "$sm"
printf '\001\002' > "$T/r2/blob.bin"; (cd "$T/r2" && git add blob.bin && git commit -qm bin)
printf '\003\004' > "$T/r2/blob.bin"
grep -q '^reviewed=no$' <<<"$(R2 status)" && ok "a binary change invalidates the stamp" || ko "binary change" "$(R2 status)"
rm -f "$T/r2/blob.bin"; (cd "$T/r2" && git checkout -q -- . 2>/dev/null; git rm -q --cached blob.bin 2>/dev/null; true)
mkdir -p "$T/r2/skills/x"; for i in 1 2 3 4 5 6 7 8 9 10 11; do echo "step $i" >> "$T/r2/skills/x/SKILL.md"; done
grep -q '^reviewed=no$' <<<"$(R2 status)" && ok "SKILL.md changes are code for the gate (prompts are code)" || ko "skill md not exempt" "$(R2 status)"
# A review note on a hook-driven continuation (stop_hook_active=true) still reaches the agent once.
(cd "$T/r2" && rm -rf skills && R2 record --level high --counts "Findings: 1 (blocking 1, major 0, minor 0, pre-existing 0) · risk: high" >/dev/null)
OUT="$(printf '{"cwd":"%s","stop_hook_active":true}' "$T/r2" | CLAUDE_PROJECT_DIR="$T/r2" bash "$S/stop.sh" 2>/dev/null)"
printf '%s' "$OUT" | grep -q '1 blocking finding' && ok "review note reaches the agent on a stop_hook_active continuation" || ko "active note" "$OUT"

# ---------- stacked branches and merged main ----------
K="$T/stack"; git init -q --bare "$T/stack.git"; git init -q -b main "$K"
sg() { git -C "$K" "$@" >/dev/null 2>&1; }
lines() { local i=0; while [ "$i" -lt "$3" ]; do i=$((i+1)); echo "$2 $i"; done >> "$K/$1"; }
RK() { (cd "$K" && bash "$S/review-stamp.sh" "$@" 2>&1); }
own() { RK status | sed -n 's/^code_lines_changed=//p'; }
sg config user.email t@example.invalid; sg config user.name test; sg config commit.gpgsign false
sg remote add origin "$T/stack.git"
lines shared.sh base 5; sg add -A; sg commit -m init; sg push origin main; sg fetch origin; sg remote set-head origin main
sg switch -c feat/parent; lines parent.sh parent 40; sg add -A; sg commit -m parent; sg push origin feat/parent
sg switch -c feat/child; lines child.sh child 12; sg add -A; sg commit -m child
[ "$(own)" = 52 ] && ok "stacked: the parent counts until the base is set" || ko "stack before" "$(RK status)"
OUT="$(printf '{"cwd":"%s"}' "$K" | CLAUDE_PROJECT_DIR="$K" bash "$S/stop.sh" 2>/dev/null)"
printf '%s' "$OUT" | grep -q 'commits of origin/feat/parent, not on' && ok "review gate names the likely parent of a stacked branch" || ko "stack hint" "$OUT"
sg push origin feat/child:feat/copy; sg fetch origin
grep -q 'already contains every commit' <<<"$(RK base origin/feat/copy)" && [ "$(own)" = 52 ] && ok "stacked: a second name for the same commits is refused as a base" || ko "stack copy" "$(RK status)"
grep -q 'is this branch itself' <<<"$(RK base origin/feat/child)" && ok "stacked: the branch itself is refused as a base" || ko "stack self"
sg push origin main:old; sg fetch origin
grep -q 'not stacked on' <<<"$(RK base origin/old)" && ok "stacked: a branch already on main is refused as a base" || ko "stack old"
RK base origin/feat/parent >/dev/null
[ "$(own)" = 12 ] && grep -q '^stacked_on=origin/feat/parent$' <<<"$(RK status)" && ! grep -q 'parent 1' <<<"$(RK diff)" && ok "stacked: only the branch's own change is counted and shown" || ko "stack base" "$(RK status)"
RK record --level low --counts "Findings: 0 · risk: low" >/dev/null
sg switch main; lines main.sh main 30; lines shared.sh main 1; sg add -A; sg commit -m main; sg push origin main; sg switch feat/child; sg fetch origin
sg merge -m merge origin/main
[ "$(own)" = 12 ] && grep -q '^reviewed=yes$' <<<"$(RK status)" && ok "merged main: other people's lines do not count and a clean merge keeps the stamp" || ko "merged main" "$(RK status)"
lines child.sh after 3
[ "$(RK diff | grep -c '^+[a-z]')" = 3 ] && grep -q '^reviewed=no$' <<<"$(RK status)" && ok "merged main: the delta holds only the branch's own new lines" || ko "merged delta" "$(RK diff)"
sg add -A; sg commit -m after; RK record --level low --counts "Findings: 0 · risk: low" >/dev/null
lines shared.sh mine 1; sg add -A; sg commit -m mine; RK record --level low --counts "Findings: 0 · risk: low" >/dev/null
sg switch main; lines shared.sh theirs 1; sg add -A; sg commit -m theirs; sg push origin main; sg switch feat/child; sg fetch origin
sg merge origin/main; printf 'resolved\n' > "$K/shared.sh"; sg add -A; sg commit -m resolve
grep -q '^reviewed=no$' <<<"$(RK status)" && grep -q '^+resolved' <<<"$(RK diff)" && ok "merged main: a conflict resolution still needs a review" || ko "merged conflict" "$(RK status)"
sg push origin :feat/parent; sg fetch --prune origin
grep -q '^stacked_on=' <<<"$(RK status)" && ! grep -q '^+parent 1' <<<"$(RK diff)" && ok "stacked: the base survives the parent's deletion" || ko "stack pruned" "$(RK status)"
RK base default >/dev/null; [ "$(own)" -gt 40 ] && ok "stacked: base default goes back to main" || ko "stack default" "$(RK status)"

# A file symlink to a secret is blocked for Edit/Write and Read.
printf 'k' > "$T/id_ed25519"; ln -s "$T/id_ed25519" "$T/r2/innocent.txt"
g block Write "$(jq -nc --arg p "$T/r2/innocent.txt" '{file_path:$p}')"
g block Read "$(jq -nc --arg p "$T/r2/innocent.txt" '{file_path:$p}')"
rm -f "$T/r2/innocent.txt"

# ---------- handoff ----------
printf '// TODO: handle the empty case\n' >> src/a.txt
hook handoff.sh "{\"cwd\":\"$T/repo\",\"hook_event_name\":\"PreCompact\",\"trigger\":\"auto\"}"
grep -q 'Auto handoff .*PreCompact: auto' PROGRESS.md && ok "handoff writes PROGRESS.md on PreCompact" || ko "handoff PreCompact"
grep -q 'src/a.txt:.* TODO: handle the empty case' PROGRESS.md && ok "handoff lists TODOs added in the diff" || ko "handoff TODOs" "$(cat PROGRESS.md)"
hook handoff.sh "{\"cwd\":\"$T/repo\",\"hook_event_name\":\"SessionEnd\",\"reason\":\"other\"}"
[ "$(grep -c auto-handoff PROGRESS.md)" = 1 ] && ok "handoff skips duplicates" || ko "handoff dedup"
for i in 1 2 3 4 5 6; do echo "$i" >> src/a.txt; hook handoff.sh "{\"cwd\":\"$T/repo\",\"hook_event_name\":\"SessionEnd\",\"reason\":\"clear\"}"; done
[ "$(grep -c auto-handoff PROGRESS.md)" = 5 ] && ok "handoff keeps the last 5 entries" || ko "handoff trim" "$(grep -c auto-handoff PROGRESS.md)"
[ "$(git log -1 --format=%s)" = "feat: y" ] && ok "handoff never commits" || ko "handoff committed"

# ---------- session-start ----------
hook session-start.sh "{\"cwd\":\"$T/repo\",\"source\":\"startup\"}"
c="$(ctx)"
for want in 'Branch: feat/1-test' 'Uncommitted files:' 'feat: y' 'make check (= lint test)' 'Latest automatic handoff'; do
  printf '%s' "$c" | grep -qF "$want" && ok "card has: $want" || ko "card has: $want" "$c"
done
[ "$(printf '%s\n' "$c" | wc -l)" -le 40 ] && ok "card <= 40 lines" || ko "card <= 40 lines"

# ---------- issue-context (no gh: silent) ----------
hook issue-context.sh '{"prompt":"work on #12"}'
[ -z "$OUT" ] && [ "$RC" = 0 ] && ok "issue-context is a quiet no-op without gh" || ko "issue-context no-op" "$OUT"

# ---------- friction signal (guard) ----------
fr() { hook guard.sh "$(jq -nc --arg c "$T/repo" '{session_id:"s-1",tool_name:"Bash",cwd:$c,tool_input:{command:"git push --force origin feat/1-test"}}')"; }
fr; ! printf '%s' "$ERR" | grep -q 'harness-feedback' && ok "guard: first block has no feedback hint" || ko "friction first" "$ERR"
fr; printf '%s' "$ERR" | grep -q 'arffornia:harness-feedback' && ok "guard: repeated block suggests harness-feedback" || ko "friction repeat" "$ERR"

# ---------- prompt-signals ----------
ps() { hook prompt-signals.sh "$(jq -nc --arg p "$1" '{prompt:$p}')"; }
ps "No, I said use make check, not npm test"; ctx | grep -q 'harness-feedback' && ok "prompt-signals: English correction" || ko "signals en" "$OUT"
ps "Non, je t'ai dit de ne pas toucher au lockfile"; ctx | grep -q 'harness-feedback' && ok "prompt-signals: French correction" || ko "signals fr" "$OUT"
ps "Add a settings button to the launcher"; [ -z "$OUT" ] && ok "prompt-signals: silent on a normal prompt" || ko "signals silent" "$OUT"
ps "Fix the #nonce handling"; [ -z "$OUT" ] && ok "prompt-signals: no false hit inside words" || ko "signals word" "$OUT"

# ---------- multi-repo root session (cwd is not a repo; repos sit below it) ----------
W="$T/ws"; M="$W/m"; mkdir -p "$W"
git init -q --bare "$T/m.git"; git init -q -b main "$M"
(
  cd "$M" || exit 1
  git config user.email t@example.invalid; git config user.name test; git config commit.gpgsign false
  git remote add origin "$T/m.git"
  printf 'check:\n\t@echo run >> .runs\nfmt:\n\t@if [ -n "$(FILE)" ]; then sed -i.bak '"'"'s/  *$$//'"'"' $(FILE) && rm -f $(FILE).bak; fi\n' > Makefile
  printf '.runs\n' > .gitignore; mkdir -p src; echo x > src/a.txt; git add -A; git commit -qm init
  git push -q origin main 2>/dev/null; git fetch -q origin; git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git switch -qc feat/3-ws
)
MT="$(git -C "$M" rev-parse --show-toplevel)"
SD="$T/state/arffornia-harness/sw"
wh() { # <script> <json>: hook run from the root
  local e="$T/err"; RC=0
  OUT="$(printf '%s' "$2" | CLAUDE_PROJECT_DIR="$W" bash "$S/$1" 2>"$e")" || RC=$?
  ERR="$(cat "$e")"
}
wj() { # <tool> <tool_input json> [agent_id] -> hook input from the root
  jq -nc --arg c "$W" --arg t "$1" --argjson i "$2" --arg a "${3:-}" \
    '{session_id:"sw",cwd:$c,tool_name:$t,tool_input:$i} + (if $a == "" then {} else {agent_id:$a} end)'
}
mruns() { if [ -f "$M/.runs" ]; then wc -l < "$M/.runs" | tr -d ' '; else echo 0; fi; }

wh session-start.sh "{\"cwd\":\"$W\",\"source\":\"startup\"}"
ctx | grep -q 'multi-repo root, not a git repo: 1 repos' && ok "root session: workspace card" || ko "workspace card" "$OUT"
# Due upkeep: never run -> due; fresh -> not due; older than its period -> due again.
ctx | grep -qF 'due: weekly-brief (never run, every 7 days): run <agent-kit checkout>/automations/run-local.sh weekly-brief' \
  && ok "workspace card: never-run automation is due" || ko "upkeep never run" "$OUT"
mkdir -p "$T/auto" "$W/agent-kit/automations"; : > "$W/agent-kit/automations/run-local.sh"
touch "$T/auto/weekly-brief.last-ok" "$T/auto/harness-feedback.last-ok" "$T/auto/review-feedback.last-ok"
wh session-start.sh "{\"cwd\":\"$W\",\"source\":\"startup\"}"
! ctx | grep -q '^due:' && ok "workspace card: fresh automations are not due" || ko "upkeep fresh" "$OUT"
touch -t 202001010000 "$T/auto/weekly-brief.last-ok"
OLD=$(( ($(date +%s) - 10 * 86400) )); touch -t "$(python3 -c "import time;print(time.strftime('%Y%m%d%H%M',time.localtime($OLD)))")" "$T/auto/review-feedback.last-ok"
wh session-start.sh "{\"cwd\":\"$W\",\"source\":\"startup\"}"
c="$(ctx)"
printf '%s' "$c" | grep -qF "due: weekly-brief (last ok " && printf '%s' "$c" | grep -qF "run $W/agent-kit/automations/run-local.sh weekly-brief $W/agent-kit in background" \
  && ! printf '%s' "$c" | grep -q 'due: review-feedback' && ok "workspace card: weekly due after 7 days, monthly not after 10, kit path found" || ko "upkeep periods" "$c"
rm -rf "$W/agent-kit"
printf 'x   \n' > "$M/src/p.txt"
wh post-edit.sh "$(wj Edit "$(jq -nc --arg p "$M/src/p.txt" '{file_path:$p}')")"
ctx | grep -q 'Formatted src/p.txt' && [ "$(cat "$M/src/p.txt")" = x ] && ok "root session: post-edit formats a file in a repo below" || ko "root post-edit" "$OUT"
rm -f "$M/src/p.txt"
wb() { # <expect> <command>: guard from the root
  wh guard.sh "$(wj Bash "$(jq -nc --arg c "$2" '{command:$c}')")"
  local got=allow; [ "$RC" = 2 ] && got=block
  if [ "$got" = "$1" ]; then ok "guard $1 (root cwd): $2"; else ko "guard $1 (root cwd): $2" "got $got rc=$RC $ERR"; fi
}
wb block "cd $M && git push origin main"
wb allow "cd $M && git push"
git -C "$M" switch -q main
wb block "cd $M && git push"
wb block "git -C $M push -u origin"
wb block "cd m; git push"
git -C "$M" switch -q feat/3-ws
wh guard.sh "$(wj Write "$(jq -nc --arg p "$M/src/generated/x.json" '{file_path:$p}')")"
[ "$RC" = 2 ] && ok "guard (root cwd): generated path inside a repo below" || ko "root generated" "$ERR"

# Touched-repo tracking (track.sh).
wh track.sh "$(wj Bash '{"command":"cd m && git status && ls src"}' a1)"
[ ! -f "$SD/a1.touched" ] && ok "track: read-only Bash records nothing" || ko "track read-only" "$(cat "$SD/a1.touched")"
wh guard.sh "$(wj Write "$(jq -nc --arg p "$M/src/big.txt" '{file_path:$p}')" a1)"   # records the start tree
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do echo "code $i" >> "$M/src/big.txt"; done
wh track.sh "$(wj Write "$(jq -nc --arg p "$M/src/big.txt" '{file_path:$p}')" a1)"
wh track.sh "$(wj Bash "$(jq -nc --arg c "cd $M && echo y > src/y.txt" '{command:$c}')" a1)"
[ "$(cat "$SD/a1.touched" 2>/dev/null)" = "$MT" ] && ok "track: Edit and writing Bash record the repo once" || ko "track records" "$(cat "$SD/a1.touched" 2>/dev/null)"
wh track.sh "$(wj Bash "$(jq -nc --arg c "git -C $M commit -qm x" '{command:$c}')" a2)"
[ "$(cat "$SD/a2.touched" 2>/dev/null)" = "$MT" ] && ok "track: git -C <repo> commit records the repo" || ko "track git -C" "$(cat "$SD/a2.touched" 2>/dev/null)"
rm -f "$SD/a2.touched" "$M/src/y.txt"

# SubagentStop.
wh guard.sh "$(wj Bash "$(jq -nc --arg c "cd $M && bash -c true" '{command:$c}')" a3)"
wh track.sh "$(wj Bash "$(jq -nc --arg c "cd $M && bash -c true" '{command:$c}')" a3)"
wh subagent-stop.sh "{\"session_id\":\"sw\",\"agent_id\":\"a3\",\"cwd\":\"$W\",\"stop_hook_active\":false}"
[ -f "$SD/a3.touched" ] && [ -z "$OUT" ] && [ "$(mruns)" = 0 ] && ok "SubagentStop: a subagent that left the tree unchanged is not gated" || ko "subagent reader" "out=$OUT runs=$(mruns)"
sub() { wh subagent-stop.sh "{\"session_id\":\"sw\",\"agent_id\":\"${1:-a1}\",\"cwd\":\"$W\",\"stop_hook_active\":${2:-false}}"; }
sub
printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && printf '%s' "$OUT" | grep -q 'arffornia:review' && printf '%s' "$OUT" | jq -r .reason | grep -qF "cd \"$MT\" &&" \
  && ok "SubagentStop blocks an unreviewed repo the subagent changed" || ko "subagent block" "$OUT"
[ "$(mruns)" = 1 ] && ok "SubagentStop ran make check in that repo" || ko "subagent check" "runs=$(mruns)"
sub a1 true; [ -z "$OUT" ] && ok "SubagentStop: stop_hook_active, same tree: no loop" || ko "subagent loop" "$OUT"
wh stop.sh "{\"session_id\":\"sw\",\"cwd\":\"$M\"}"
printf '%s' "$OUT" | grep -q 'arffornia:review' && ok "main Stop in the repo still asks after a subagent was asked on the same tree" || ko "main after subagent ask" "$OUT"
wh guard.sh "$(wj Bash "$(jq -nc --arg c 'cd "$HOME/m" && touch src/z.txt' '{command:$c}')" a4)"
HOME="$W" bash -c "printf '%s' '$(wj Bash "$(jq -nc --arg c 'cd "$HOME/m" && touch src/z.txt' '{command:$c}')" a4)' | bash '$S/track.sh'"
[ "$(cat "$SD/a4.touched" 2>/dev/null)" = "$MT" ] && ok "track: cd \"\$HOME/<repo>\" is followed" || ko "track HOME" "$(cat "$SD/a4.touched" 2>/dev/null)"
rm -f "$SD/a4.touched" "$SD/a4.start"
sub a9; [ -z "$OUT" ] && ok "SubagentStop: an agent that touched nothing passes" || ko "subagent untouched" "$OUT"
(cd "$M" && bash "$S/review-stamp.sh" record --level low --counts "Findings: 0 · risk: low" >/dev/null)
rm -f "$(git -C "$M" rev-parse --absolute-git-dir)/claude-harness/review-asked"
sub; [ -z "$OUT" ] && ok "SubagentStop passes with a stamp for the tree" || ko "subagent stamped" "$OUT"

# Main Stop at the root: one-time summary of unstamped subagent repos, then gates for its own repos.
echo "code 16" >> "$M/src/big.txt"
mst() { wh stop.sh "{\"session_id\":\"sw\",\"cwd\":\"$W\",\"stop_hook_active\":${1:-false}}"; }
mst
printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && printf '%s' "$OUT" | grep -qF -- "- $MT (" \
  && ok "root Stop lists repos subagents left unreviewed" || ko "root summary" "$OUT"
mst; [ -z "$OUT" ] && ok "root Stop: the list is shown once" || ko "root summary once" "$OUT"
mst true; [ -z "$OUT" ] && ok "root Stop: no loop on stop_hook_active" || ko "root summary loop" "$OUT"
wh track.sh "$(wj Edit "$(jq -nc --arg p "$M/src/big.txt" '{file_path:$p}')")"
mst; printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && printf '%s' "$OUT" | grep -qF "Repo $MT: Before handing back" \
  && ok "root Stop gates the repos the main agent touched" || ko "root main gate" "$OUT"
mst true; [ -z "$OUT" ] && ok "root Stop: main gate asks once per tree" || ko "root main once" "$OUT"

# ---------- review deferred to the orchestrator ----------
MH="$(git -C "$M" rev-parse --absolute-git-dir)/claude-harness"
RM() { (cd "$M" && bash "$S/review-stamp.sh" "$@" 2>&1); }
wh guard.sh "$(wj Write "$(jq -nc --arg p "$M/src/def.txt" '{file_path:$p}')" d1)"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "deferred $i" >> "$M/src/def.txt"; done
wh track.sh "$(wj Write "$(jq -nc --arg p "$M/src/def.txt" '{file_path:$p}')" d1)"
sub d1; printf '%s' "$OUT" | grep -q 'defer --reason' && ok "review gate says how to defer when the brief forbids a review" || ko "defer hint" "$OUT"
grep -q 'must quote the rule' <<<"$(RM defer --reason no)" && [ ! -f "$MH/review-deferred" ] && ok "defer refuses an empty reason" || ko "defer reason"
RM defer --reason 'ops/regles-agents.md: "the orchestrator reads" --> <b>' >/dev/null
echo "one more" >> "$M/src/def.txt"
sub d1; [ -z "$OUT" ] && ok "deferred: the subagent stops, also after a later change" || ko "deferred stop" "$OUT"
grep -q '^reviewed=no$' <<<"$(RM status)" && grep -q '^deferred=ops/regles' <<<"$(RM status)" && ok "deferred: status still says reviewed=no" || ko "deferred status" "$(RM status)"
sm="$(RM summary)"
grep -q 'Not reviewed: deferred to the orchestrator' <<<"$sm" && printf '%s\n' "$sm" | sed -n 's/^<!-- arffornia-review-deferred v1 \(.*\) -->$/\1/p' | jq -e '.reason | startswith("ops/regles")' >/dev/null \
  && ok "deferred: the PR block says no review took place, with the reason" || ko "deferred summary" "$sm"
rec="$(jq -nc --arg c "cd $M && S=$S/review-stamp.sh; bash \"\$S\" record --level low --counts 'Findings: 0'" '{command:$c}')"
wh guard.sh "$(wj Bash "$rec" d1)"
[ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q 'did not happen' && ok "deferred: the author cannot stamp its own change" || ko "deferred record" "rc=$RC $ERR"
wh guard.sh "$(wj Bash "$rec" d2)"; r1=$RC; wh guard.sh "$(wj Bash "$rec")"
[ "$r1$RC" = 00 ] && ok "deferred: the orchestrator or a fresh reviewer can stamp" || ko "deferred record others" "$r1 $RC $ERR"
wh guard.sh "$(wj Write "$(jq -nc --arg p "$MH/review-stamp" '{file_path:$p}')" d1)"
[ "$RC" = 2 ] && ok "guard: the review stamp cannot be written by hand" || ko "stamp by hand" "$ERR"
wh stop.sh "{\"session_id\":\"sw2\",\"cwd\":\"$M\"}"
printf '%s' "$OUT" | grep -q 'NOT reviewed' && ! printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && ok "deferred: the main agent is told the tree is not reviewed" || ko "deferred main" "$OUT"
mkdir -p "$T/state/arffornia-harness/sw3"; printf '%s\n' "$MT" > "$T/state/arffornia-harness/sw3/d1.touched"
wh stop.sh "{\"session_id\":\"sw3\",\"cwd\":\"$W\"}"
printf '%s' "$OUT" | grep -q 'deferred to the orchestrator: ops/regles' && ok "root Stop lists the deferred review to the orchestrator" || ko "deferred root" "$OUT"
RM record --level low --counts "Findings: 0 · risk: low" >/dev/null
sm="$(RM summary)"
[ ! -f "$MH/review-deferred" ] && ! grep -q 'Not reviewed' <<<"$sm" && grep -q 'In-session review' <<<"$sm" && ok "a recorded review ends the deferral" || ko "deferral ended" "$sm"
echo "after review" >> "$M/src/def.txt"
sub d1; printf '%s' "$OUT" | grep -q 'arffornia:review' && ok "...and a change after it is asked again" || ko "asked after deferral" "$OUT"

# ---------- review by batch (the default policy) ----------
unset ARFFORNIA_REVIEW_GATE
B="$T/batch"; git init -q --bare "$T/batch.git"; git init -q -b main "$B"
(
  cd "$B" || exit 1
  git config user.email t@example.invalid; git config user.name test; git config commit.gpgsign false
  git remote add origin "$T/batch.git"
  cat > risk.yml <<'EOF_R'
version: 1
default: standard
rules:
  - name: packets
    depth: deep
    paths: ["net/**"]      # client input
  - {name: tokens, depth: standard, security: true, paths: ["tok/**"]}
escalate:
  lines_changed: 5
EOF_R
  echo x > a.txt; git add -A; git commit -qm init
  git push -q origin main 2>/dev/null; git fetch -q origin; git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git switch -qc feat/9-batch
)
BH="$(git -C "$B" rev-parse --absolute-git-dir)/claude-harness"
RB() { (cd "$B" && bash "$S/review-stamp.sh" "$@" 2>&1); }
sb() { rm -f "$BH/review-asked"; hook stop.sh "{\"cwd\":\"$B\",\"stop_hook_active\":false}"; }
code() { mkdir -p "$(dirname "$B/$1")"; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do echo "code $i" >> "$B/$1"; done; }
code src/big.txt
sb; ! asked && [ "$RC" = 0 ] && ok "batch: a normal change is neither blocked nor asked, even above the escalation size" || ko "batch normal" "$OUT"
st1="$(RB status)"; grep -q '^review_needed=batch$' <<<"$st1" && grep -q '^max_rounds=1$' <<<"$st1" && ok "status: review_needed=batch, one round" || ko "batch status" "$st1"
sm="$(RB summary)"; grep -q 'Not reviewed yet: waits for the batch review' <<<"$sm" && ok "summary: the PR block says the change is not reviewed yet" || ko "batch summary" "$sm"
printf 'default: light\nrules:\n  - {name: all, depth: light, paths: ["**"]}\n' > "$B/risk.yml"; code net/Packet.txt
sb; blocked && printf '%s' "$OUT" | grep -q 'net/Packet.txt \[packets\]' && ok "batch: a deep path blocks, by the base branch's rules, not the change's own" || ko "batch deep" "$OUT"
grep -q '^review_needed=now$' <<<"$(RB status)" && grep -q 'Not reviewed: high-risk change' <<<"$(RB summary)" && ok "status and summary say a high-risk change is not reviewed" || ko "batch high status" "$(RB summary)"
rm -r "$B/net"; code tok/t.txt
sb; blocked && printf '%s' "$OUT" | grep -q 'tokens (security)' && ok "batch: a security path blocks" || ko "batch security" "$OUT"
NP="$T/nopython"; mkdir -p "$NP"; printf '#!/bin/sh\nexit 127\n' > "$NP/python3"; chmod +x "$NP/python3"
rm -r "$B/tok"; rm -f "$BH/review-asked"
OUT="$(printf '{"cwd":"%s"}' "$B" | PATH="$NP:$PATH" bash "$S/stop.sh")"
blocked && printf '%s' "$OUT" | grep -q 'treated as high risk' && ok "batch: risk.py cannot run, the gate asks" || ko "batch no python" "$OUT"
code net/Packet.txt; RB record --level high --counts "Findings: 0 · risk: high" >/dev/null; echo fix >> "$B/net/Packet.txt"
sb; ! blocked && printf '%s' "$OUT" | grep -q 'round cap reached (1/1' && ok "batch: one review round, then a note" || ko "batch cap" "$OUT"
# A subagent answers for its own change only.
bsub() { hook subagent-stop.sh "{\"session_id\":\"sb\",\"agent_id\":\"$1\",\"cwd\":\"$T\",\"stop_hook_active\":false}"; }
bed() { # <script> <agent> <file>
  hook "$1" "$(jq -nc --arg a "$2" --arg p "$3" --arg c "$T" '{session_id:"sb",agent_id:$a,cwd:$c,tool_name:"Write",tool_input:{file_path:$p}}')"
}
rm -f "$BH/review-stamp"
bed guard.sh b1 "$B/src/own.txt"; code src/own.txt; bed track.sh b1 "$B/src/own.txt"
bsub b1; [ -z "$OUT" ] && ok "batch: a subagent is not asked about high-risk files others left in the tree" || ko "batch own files" "$OUT"
bed guard.sh b2 "$B/net/Own.txt"; code net/Own.txt; bed track.sh b2 "$B/net/Own.txt"
bsub b2; blocked && printf '%s' "$OUT" | grep -q 'net/Own.txt' && ! printf '%s' "$OUT" | grep -q 'net/Packet.txt' && printf '%s' "$OUT" | grep -q 'changed 15 lines' \
  && ok "batch: ...and is asked about its own, with its own line count" || ko "batch own high risk" "$OUT"
# The notes repo (ops) is never reviewed, in either mode.
O="$T/notes"; git init -q -b main "$O"; git -C "$O" remote add origin git@github.com:Arffornia/ops.git
git -C "$O" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m init
bed guard.sh o1 "$O/report.md"; echo "# report" > "$O/report.md"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "other session $i" >> "$O/deploy_token.sh"; done; bed track.sh o1 "$O/report.md"
export ARFFORNIA_REVIEW_GATE=every; bsub o1; o1="$OUT"
export ARFFORNIA_REVIEW_IGNORE_REPOS=""; bsub o1; o2="$OUT"
unset ARFFORNIA_REVIEW_IGNORE_REPOS ARFFORNIA_REVIEW_GATE
[ -z "$o1" ] && printf '%s' "$o2" | grep -q 'arffornia:review' && ok "the ops repo is never sent to review" || ko "ops ignored" "$o1 / $o2"
# The range not yet covered by a batch review, shared by the worktrees of the clone.
(cd "$B" && git add -A && git commit -qm "feat: x" && git push -q origin HEAD:main 2>/dev/null; git fetch -q origin)
first="$(git -C "$B" rev-list --max-parents=0 HEAD)"; tip="$(git -C "$B" rev-parse HEAD)"
grep -q '^batch_last=never$' <<<"$(RB status)" && ok "status: no batch review yet" || ko "batch never" "$(RB status)"
RB batch-done "$first" --counts "Findings: 0" >/dev/null; git -C "$B" worktree add -q -b other "$T/batch-wt" 2>/dev/null
st1="$(cd "$T/batch-wt" && bash "$S/review-stamp.sh" status)"
grep -q "^batch_range=$first\.\.$tip$" <<<"$st1" && grep -q '^batch_commits=1$' <<<"$st1" && ok "status: the range since the last batch review, from any worktree" || ko "batch range" "$st1"
RB batch-done "$tip" --counts "Findings: 2" >/dev/null; r1="$(RB batch-done "$first" --counts "Findings: 0")"
grep -q '^batch_commits=0$' <<<"$(RB status)" && grep -q 'older than the last' <<<"$r1" && git -C "$B" reflog show refs/batch-review/last | grep -q 'Findings: 2' \
  && ok "batch-done moves forward only and keeps its counts" || ko "batch-done" "$r1 $(RB status)"
(cd "$B" && git commit -q --allow-empty -m local); grep -q 'is not on origin/main' <<<"$(RB batch-done HEAD --counts "Findings: 0")" && ok "batch-done refuses a commit that is not on the default branch" || ko "batch-done unmerged"

# ---------- infra grant (owner-grant.sh, guard.sh, prompt-signals.sh) ----------
GF="$T/state/arffornia-harness/ig/infra-merge.grant"
ig() { # <args> [event] [extra json]: the owner types the command
  hook owner-grant.sh "$(jq -nc --arg a "$1" --arg e "${2:-UserPromptExpansion}" --argjson x "${3:-{\}}" '{session_id:"ig",hook_event_name:$e,expansion_type:"slash_command",command_name:"arffornia:autorise-infra",command_args:$a} + $x')"
}
gi() { # <expect> <command> [session] [cwd]
  hook guard.sh "$(jq -nc --arg c "${4:-$T/infra}" --arg s "${3:-ig}" --arg cmd "$2" '{session_id:$s,tool_name:"Bash",cwd:$c,tool_input:{command:$cmd}}')"
  local got=allow; [ "$RC" = 2 ] && got=block
  if [ "$got" = "$1" ]; then ok "infra grant $1: $2"; else ko "infra grant $1: $2" "got $got rc=$RC $ERR"; fi
}
for a in "" 0h 13h 3 "3h please" "-1h"; do ig "$a"; blocked && [ ! -f "$GF" ] || ko "grant refuses '$a'" "$OUT"; done; ok "infra grant: only 1h to 12h is accepted"
ig 3h UserPromptSubmit; [ ! -f "$GF" ] && ok "infra grant: a submitted prompt grants nothing" || ko "grant by prompt"
ig 3h UserPromptExpansion '{"agent_id":"x"}'; blocked && [ ! -f "$GF" ] && ok "infra grant: refused inside a subagent" || ko "grant in subagent" "$OUT"
hook prompt-signals.sh '{"session_id":"ig","prompt":"autorise infra 3h"}'; [ ! -f "$GF" ] && ctx | grep -q '/arffornia:autorise-infra 3h' && ok "infra grant: the plain sentence only points to the command" || ko "grant sentence" "$OUT"
gi block "gh pr merge 12 --squash"
ig 3h; ctx | grep -q 'until [0-9][0-9]:[0-9][0-9]' && ok "infra grant: recorded, with its end time" || ko "grant" "$OUT"
gi allow "gh pr merge 12 --squash"; ctx | grep -q 'The owner allowed gh pr merge on infra' && ok "infra grant: the merge says it uses the grant" || ko "grant note" "$OUT"
gi block "gh pr merge 12 --squash" other
gi block "gh api -X PUT repos/TheGostsniperfr/infra/pulls/3/merge"
gi block "gh pr merge 12 && git push origin main"
gi block "gh release create v1 pr merge"
printf 'expires=%s\n' "$(( $(date +%s) - 1 ))" > "$GF"; gi block "gh pr merge 12"
ig 1h; hook prompt-signals.sh '{"session_id":"ig","prompt":"retire infra"}'; [ ! -f "$GF" ] && ok "infra grant: \"retire infra\" removes it" || ko "grant removal" "$OUT"
ig 1h; ig stop; [ ! -f "$GF" ] && ok "infra grant: stop removes it" || ko "grant stop" "$OUT"
gi block "echo expires=9999999999 > $GF"
gi block "D=~/.local/state/arffornia-harness/ig; cp x \$D/y"
gi block "jq -n '{}' | bash plugins/arffornia/scripts/owner-grant.sh"
gi block "claude -p --resume ig '/arffornia:autorise-infra 3h'"
gi allow "ls ~/.local/state/arffornia-harness"
gi allow "git commit -m 'docs: explain autorise-infra'" ig "$T/repo"
f2() { hook guard.sh "$(jq -nc --arg p "$1" '{session_id:"ig",tool_name:"Write",tool_input:{file_path:$p}}')"; }
mkdir -p "$(dirname "$GF")"; f2 "$GF"; [ "$RC" = 2 ] && ok "infra grant: the file cannot be written by hand" || ko "grant by hand" "$ERR"

# ---------- agent length (agent-length.sh) ----------
al() { # <agent or ""> [event]
  hook agent-length.sh "$(jq -nc --arg a "$1" --arg e "${2:-PostToolUse}" '{session_id:"al",hook_event_name:$e,tool_name:"Bash"} + (if $a == "" then {tool_response:{text:"\"agent_id\":\"z\""}} else {agent_id:$a} end)')"
}
export ARFFORNIA_AGENT_CALLS_WARN=3 ARFFORNIA_AGENT_CALLS_MAX=5
al w; al w; [ -z "$OUT" ] && ok "agent length: silent below the first limit" || ko "length silent" "$OUT"
al w PostToolUseFailure; ctx | grep -q 'You have made 3 tool calls' && [ "$(printf '%s' "$OUT" | jq -r .hookSpecificOutput.hookEventName)" = PostToolUseFailure ] && [ "$RC" = 0 ] && ok "agent length: wrap-up message at the first limit, failed calls count" || ko "length warn" "$OUT"
al w; o1="$OUT"; al w; ctx | grep -q 'Stop now' && [ -z "$o1" ] && ok "agent length: said once, then firmer at the second limit" || ko "length max" "$o1 / $OUT"
al w; [ -z "$OUT" ] && al w2 && [ -z "$OUT" ] && ok "agent length: nothing after that, and each agent has its own count" || ko "length after" "$OUT"
for i in 1 2 3 4; do al ""; done; [ -z "$OUT" ] && [ ! -e "$T/state/arffornia-harness/al/main.calls" ] && [ ! -e "$T/state/arffornia-harness/al/z.calls" ] && ok "agent length: the main agent is not counted" || ko "length main" "$OUT"
unset ARFFORNIA_AGENT_CALLS_WARN ARFFORNIA_AGENT_CALLS_MAX
printf '%0100d' 0 > "$T/state/arffornia-harness/al/d.calls"; al d; ctx | grep -q 'past the limit of 100' && ok "agent length: 60 and 100 by default" || ko "length default" "$OUT"

# ---------- quota (quota.sh) ----------
qs() { # <used %> <seconds until reset>: snapshot, then an Agent launch
  printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s}}}' "$1" "$(( $(date +%s) + $2 ))" > "$T/usage.json"; q
}
q() { hook quota.sh '{"tool_name":"Agent","tool_input":{}}'; }
export ARFFORNIA_USAGE_SNAPSHOT="$T/usage.json"
qs 69.9 3600; [ "$RC" = 0 ] && ok "quota: an agent starts below the limit" || ko "quota below" "$ERR"
qs 70 3600; [ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q 'at 70% (limit for new agents: 70%). It resets at [0-9][0-9]:[0-9][0-9]' && ok "quota: blocked at the limit, with the reset time" || ko "quota at" "$RC $ERR"
qs 99 -5; [ "$RC" = 0 ] && ok "quota: a snapshot of an ended window is ignored" || ko "quota stale" "$ERR"
qs null 3600; r1=$RC; echo '{broken' > "$T/usage.json"; q; r2=$RC; rm "$T/usage.json"; q
[ "$r1$r2$RC" = 000 ] && ok "quota: missing or unreadable snapshot allows" || ko "quota unreadable" "$r1 $r2 $RC"
export ARFFORNIA_QUOTA_5H_MAX=95; qs 90 3600; [ "$RC" = 0 ] && ok "quota: ARFFORNIA_QUOTA_5H_MAX moves the limit" || ko "quota env" "$ERR"
unset ARFFORNIA_QUOTA_5H_MAX ARFFORNIA_USAGE_SNAPSHOT

# ---------- process hygiene (stop.sh, subagent-stop.sh) ----------
H="$T/hyg"; mkdir -p "$H"
# pid ppid etimes rss_kb in_session args. 100 = claude.
cat > "$H/procs" <<'EOF_P'
100 1 9000 400000 1 claude
101 100 9000 40000 1 npm exec @notionhq/notion-mcp-server
102 101 9000 40000 1 node notion-mcp-server
103 100 900 4000 1 /bin/bash -c source /home/u/.claude/shell-snapshots/snapshot-bash-1.sh && make playthrough
104 103 900 900000 1 java -Xmx4G net.minecraft.client.main.Main
105 1 7200 20000 1 Xvfb :99 -screen 0 1600x900x24
106 1 7200 20000 0 Xvfb :42 someone else
107 1 30 20000 1 sleep 30
108 1 60 512000 1 python3 imagegen.py
110 100 9000 4000 1 bash /nix/store/x-mcp/bin/mcp-wrapper
111 110 9000 40000 1 node server.js
112 100 900 4000 1 /bin/bash -c source ~/.env; npx -y @x/mcp
113 112 900 4000 1 node /x/mcp/index.js
EOF_P
OW="$H/wt-mine"; git init -q "$OW"; OW="$(git -C "$OW" rev-parse --show-toplevel)"
cat > "$H/systemctl" <<EOF_S
#!/usr/bin/env bash
case "\$*" in
  *list-units*) for u in imagegen cwd other sibling; do echo "arf-\$u.service loaded active running x"; done ;;
  *arf-imagegen*) echo "ExecStart={ path=/bin/bash ; argv[]=/bin/bash -c cd $OW && make images ; }" ;;
  *arf-cwd*) echo "MainPID=900" ;;
  *arf-other*) printf 'WorkingDirectory=/ws/wt-theirs\nMainPID=901\n' ;;
  *arf-sibling*) echo "WorkingDirectory=$OW-018" ;;
esac
EOF_S
chmod +x "$H/systemctl"
printf '900 %s/build\n901 /ws/wt-theirs\n104 %s\n105 /ws/wt-theirs\n' "$OW" "$OW" > "$H/cwd"
export ARFFORNIA_PROC_CWD="$H/cwd"
hown() { mkdir -p "$T/state/arffornia-harness/$1"; printf '%s\n' "$OW" > "$T/state/arffornia-harness/$1/$2.touched"; }
hown hy1 ag0
hy() { # <script> <json>: run with the fixture
  local e="$T/err"; RC=0
  OUT="$(printf '%s' "$2" | CLAUDE_PID=100 ARFFORNIA_PROC_SNAPSHOT="$H/procs" ARFFORNIA_SYSTEMCTL="${3:-$T/no-systemctl}" CLAUDE_PROJECT_DIR="$W" bash "$S/$1" 2>"$e")" || RC=$?
  ERR="$(cat "$e")"
}
hy stop.sh '{"session_id":"hy1","cwd":"/","stop_hook_active":false}' "$H/systemctl"
r="$(printf '%s' "$OUT" | jq -r '.reason // empty')"
printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null && printf '%s' "$r" | grep -qF 'pid 104, 15 min, 878 MB: java' \
  && printf '%s' "$r" | grep -qF 'pid 105, 120 min' && printf '%s' "$r" | grep -qF 'pid 108, 1 min, 500 MB' \
  && printf '%s' "$r" | grep -qF 'systemd user unit arf-imagegen.service' && printf '%s' "$r" | grep -qF 'Stop them or say why they must keep running' \
  && printf '%s' "$r" | grep -q 'docker compose down' && ok "Stop blocks with the session's stray processes and arf-* units" || ko "hygiene stop" "$OUT"
printf '%s' "$r" | grep -qF 'unit arf-cwd.service' && ! printf '%s' "$r" | grep -qE 'arf-(other|sibling)' && ok "hygiene: units of other worktrees are not listed" || ko "hygiene own units" "$r"
hy stop.sh '{"session_id":"hy0","cwd":"/","stop_hook_active":false}' "$H/systemctl"
! printf '%s' "$OUT" | grep -q 'systemd user unit' && ok "hygiene: a session that touched no repo gets no unit" || ko "hygiene no own" "$OUT"
! printf '%s' "$r" | grep -qE 'pid (100|101|102|103|106|107|110|111|112|113),' && ok "hygiene skips claude, MCP servers (also behind bash <script> or bash -c wrappers), waiting tool shells, other sessions, young small processes" || ko "hygiene exclusions" "$r"
hy stop.sh '{"session_id":"hy1","cwd":"/","stop_hook_active":true}' "$H/systemctl"
[ -z "$OUT" ] && ok "hygiene: the same set is told once" || ko "hygiene once" "$OUT"
printf '109 1 4000 10000 1 Xvfb :100\n' >> "$H/procs"
hy stop.sh '{"session_id":"hy1","cwd":"/","stop_hook_active":true}' "$H/systemctl"
printf '%s' "$OUT" | jq -r '.reason' | grep -qF 'pid 109,' && ok "hygiene: a new stray process is told again" || ko "hygiene new set" "$OUT"
hy subagent-stop.sh '{"session_id":"hy2","agent_id":"ag1","cwd":"/","stop_hook_active":false}' "$H/systemctl"
[ -z "$OUT" ] && ok "SubagentStop: an agent that changed nothing gets no process list" || ko "hygiene reader" "$OUT"
hown hy2 ag1
hy subagent-stop.sh '{"session_id":"hy2","agent_id":"ag1","cwd":"/","stop_hook_active":false}' "$H/systemctl"
printf '%s' "$OUT" | jq -e '.decision == null and .hookSpecificOutput.hookEventName=="SubagentStop"' >/dev/null \
  && printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext' | grep -qF 'pid 104,' && ok "SubagentStop: its own stray processes as non-blocking context" || ko "hygiene subagent" "$OUT"
c="$(ctx)"; printf '%s' "$c" | grep -q 'arf-imagegen' && ! printf '%s' "$c" | grep -qE 'pid 105,|arf-(other|sibling)' && ok "SubagentStop: other agents' processes and units are not listed" || ko "hygiene subagent others" "$c"
hy stop.sh '{"cwd":"/","stop_hook_active":false}'
[ -z "$OUT" ] && ok "hygiene: no session id, no scan" || ko "hygiene no sid" "$OUT"
OUT="$(printf '{"session_id":"hy3","cwd":"/"}' | ARFFORNIA_NO_PROC_CHECK=1 CLAUDE_PID=100 ARFFORNIA_PROC_SNAPSHOT="$H/procs" bash "$S/stop.sh")"
[ -z "$OUT" ] && ok "ARFFORNIA_NO_PROC_CHECK=1 skips the hygiene check" || ko "hygiene skip" "$OUT"
sed 's/^100 1 9000 400000 1 claude$/100 1 9000 400000 1 node \/opt\/x\/cli.js/' "$H/procs" > "$H/procs.noclaude"
OUT="$(printf '{"session_id":"hy4","cwd":"/"}' | env -u CLAUDE_PID ARFFORNIA_PROC_SNAPSHOT="$H/procs.noclaude" bash "$S/stop.sh")"
[ -z "$OUT" ] && ok "hygiene: no claude process found, nothing listed (never everything)" || ko "hygiene no claude" "$OUT"
# Without CLAUDE_PID, the hook's nearest ancestor that looks like claude (.claude-wrapped on NixOS).
printf '400 1 9000 400000 1 /nix/store/x/bin/.claude-wrapped\n401 400 9000 40000 1 node mcp.js\n402 1 9000 4000 1 Xvfb :7\n500 400 1 4000 1 bash stop.sh\n' > "$H/procs.self"
got="$(ARFFORNIA_PROC_SNAPSHOT="$H/procs.self" bash -c ". '$S/lib.sh'; . '$S/hygiene.sh'; stray_processes s '' 500")"
[ "$got" = "402|150|3|Xvfb :7" ] && ok "hygiene finds claude from the hook's ancestors without CLAUDE_PID" || ko "hygiene claude fallback" "$got"
got="$(ARFFORNIA_PROC_MIN_AGE=99999x ARFFORNIA_PROC_SNAPSHOT="$H/procs.self" bash -c ". '$S/lib.sh'; . '$S/hygiene.sh'; stray_processes s '' 500")"
[ "$got" = "402|150|3|Xvfb :7" ] && ok "hygiene: a non-numeric threshold falls back to the default" || ko "hygiene threshold" "$got"
hown hy5 ag2
hy subagent-stop.sh '{"session_id":"hy5","agent_id":"ag2","cwd":"/","stop_hook_active":false}'
printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext' | grep -qF 'must still hold your full report' \
  && ok "SubagentStop: the list asks to keep the full report" || ko "hygiene subagent ownership" "$OUT"
if [ -r /proc/self/environ ] && command -v ps >/dev/null; then
  # Real scan: a process started with a fake session id, thresholds at 0, claude pid that is not
  # its ancestor (an orphan-like process): it must be listed, quickly.
  sid="hy-real-$$"; CLAUDE_CODE_SESSION_ID="$sid" sleep 60 & sp=$!
  sleep 1
  t0="$(python3 -c 'import time;print(time.time())')"
  OUT="$(printf '{"session_id":"%s","cwd":"/"}' "$sid" | env -u ARFFORNIA_PROC_SNAPSHOT CLAUDE_PID=999999999 ARFFORNIA_PROC_MIN_AGE=0 ARFFORNIA_PROC_MIN_RSS_MB=0 bash "$S/stop.sh")"
  t1="$(python3 -c 'import time;print(time.time())')"
  printf '%s' "$OUT" | jq -r '.reason' | grep -qF "pid $sp, 0 min" && ok "hygiene real /proc scan lists a process carrying the session id" || ko "hygiene real scan" "$OUT"
  OUT="$(printf '{"session_id":"%s","cwd":"/"}' "$sid-other" | env -u ARFFORNIA_PROC_SNAPSHOT CLAUDE_PID=999999999 ARFFORNIA_PROC_MIN_AGE=0 ARFFORNIA_PROC_MIN_RSS_MB=0 bash "$S/stop.sh")"
  kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  [ -z "$OUT" ] && ok "hygiene real /proc scan ignores other session ids" || ko "hygiene real other sid" "$OUT"
  python3 -c "import sys; sys.exit(0 if $t1 - $t0 < 0.5 else 1)" && ok "hygiene real scan + stop.sh outside a repo < 0.5 s" || ko "hygiene speed" "$t0 $t1"
fi

# ---------- outside a repo ----------
for s in session-start guard post-edit stop handoff issue-context prompt-signals quota agent-length owner-grant; do
  RC=0; printf '{"cwd":"/","tool_name":"Bash","tool_input":{"command":"ls"}}' | CLAUDE_PROJECT_DIR=/ bash "$S/$s.sh" >/dev/null 2>&1 || RC=$?
  [ "$RC" = 0 ] && ok "$s no-op outside a git repo" || ko "$s outside repo rc=$RC"
done

# ---------- guards-check.sh ----------
G="$T/gc"; mkdir -p "$G/.github/workflows"; (cd "$G" && git init -q)
printf '{"name":"x"}\n' > "$G/package.json"; printf 'check:\n\ttrue\n' > "$G/Makefile"
printf 'on: push\njobs: {}\n' > "$G/.github/workflows/ci.yml"
OUT="$(bash "$S/guards-check.sh" "$G")"
printf '%s' "$OUT" | grep -q '^ok       all        make check' && printf '%s' "$OUT" | grep -q '^MISSING  js         ESLint' \
  && printf '%s' "$OUT" | grep -q '^MISSING  actions    zizmor' && ok "guards-check: detects stacks and missing guards" || ko "guards-check detect" "$OUT"
bash "$S/guards-check.sh" "$G" --strict >/dev/null; [ $? = 1 ] && ok "guards-check --strict fails on gaps" || ko "guards-check strict"
printf 'export default [];\n' > "$G/eslint.config.mjs"
printf 'steps: [actionlint, "pipx run zizmor", gitleaks, codeql, "npm audit"]\n' > "$G/.github/workflows/lint.yml"
printf 'module.exports={};\n' > "$G/.dependency-cruiser.cjs"
bash "$S/guards-check.sh" "$G" --strict >"$T/gc.out"; [ $? = 0 ] && grep -q '^0 missing' "$T/gc.out" && ok "guards-check: complete repo passes --strict" || ko "guards-check complete" "$(cat "$T/gc.out")"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
