#!/usr/bin/env bash
# Process hygiene, shared by stop.sh (Stop) and subagent-stop.sh (SubagentStop). Sourced after
# lib.sh, never executed. Lists what this session started and left running, so an image stack
# at 8 GB or an orphan Xvfb does not outlive the session and eat the owner's RAM.
#
#  Processes: every process whose environment carries CLAUDE_CODE_SESSION_ID=<session_id from
#  the hook input> (Linux /proc only; elsewhere nothing), alive > 5 min or RSS > 300 MB. Not
#  listed: the claude process, the hook's own ancestors, the tool shells claude keeps (a direct
#  child of claude that sources a Claude Code shell snapshot only waits on its command, which
#  is listed instead), and whatever any other child of claude runs (MCP servers, even behind a
#  `bash -c` or `bash <script>` wrapper). A tool shell without a snapshot looks like an MCP
#  wrapper, so its children are not listed while claude runs: a missed stray costs less than
#  blocking every session on a live MCP server. A process whose parent chain no longer reaches claude (nohup, setsid, a
#  backgrounded stack) is listed: that is the stray case. No claude process found (no
#  CLAUDE_PID, no ancestor that looks like claude): nothing is listed rather than everything.
#  Units: running `systemctl --user` units named arf-* that work in one of the caller's own
#  worktrees: the working directory or a process of the unit sits in it, or its command names it.
#  About ten agents share the machine, so other units are never listed to an agent.
#  Own worktrees: for a subagent, the repos it changed; its process list is cut the same way, and
#  an agent that changed nothing gets no list. For the main agent, its repo and every repo this
#  session touched, subagents included; its process list stays the whole session.
#  Docker containers are not children of the session: the message reminds to stop them.
# Told once per set (pids + units) per agent. Budget: one grep over /proc, one ps, one awk.
# Tests: ARFFORNIA_PROC_SNAPSHOT=<file> replaces the scan (lines: pid ppid etimes rss_kb
# in_session args...), ARFFORNIA_PROC_CWD=<file> the working directories (lines: pid dir), ARFFORNIA_SYSTEMCTL replaces systemctl, ARFFORNIA_PROC_MIN_AGE (seconds,
# default 300) and ARFFORNIA_PROC_MIN_RSS_MB (default 300) move the thresholds.

HYGIENE_MSG=""
OWN_DIRS=""

# proc_scan <session id>: one line per process: pid ppid etimes rss_kb in_session(0|1) args.
proc_scan() {
  local sid="$1" matched
  if [ -n "${ARFFORNIA_PROC_SNAPSHOT:-}" ]; then cat "$ARFFORNIA_PROC_SNAPSHOT" 2>/dev/null; return 0; fi
  [ -r /proc/self/environ ] && have ps || return 0
  matched="$(grep -lsaF -- "CLAUDE_CODE_SESSION_ID=$sid" /proc/[0-9]*/environ 2>/dev/null | sed 's#^/proc/##; s#/environ$##' || true)"
  [ -n "$matched" ] || return 0
  ps -eo pid=,ppid=,etimes=,rss=,args= 2>/dev/null | awk -v m="$matched" '
    BEGIN { n = split(m, a, "\n"); for (i = 1; i <= n; i++) s[a[i]] = 1 }
    { pid = $1; ppid = $2; et = $3; rss = $4; $1 = $2 = $3 = $4 = ""; sub(/^ +/, "")
      print pid, ppid, et, rss, (pid in s) ? 1 : 0, $0 }' || true
}

# stray_processes <session id> <claude pid> <hook pid>: "pid|minutes|MB|args" per stray process.
stray_processes() {
  local min_age="${ARFFORNIA_PROC_MIN_AGE:-300}" min_rss_mb="${ARFFORNIA_PROC_MIN_RSS_MB:-300}"
  case "$min_age" in ''|*[!0-9]*) min_age=300 ;; esac   # whole seconds only: "5m" is not 5 s
  case "$min_rss_mb" in ''|*[!0-9]*) min_rss_mb=300 ;; esac
  proc_scan "$1" | awk -v claude="$2" -v self="$3" -v min_age="$min_age" -v min_rss_mb="$min_rss_mb" '
    function is_claude(q) { return exe[q] ~ /^\.?claude/ || args[q] ~ /claude-code\/cli\.js/ }
    { pid = $1; par[pid] = $2; et[pid] = $3; rss[pid] = $4; ins[pid] = $5
      cmd = $0; for (i = 1; i <= 5; i++) sub(/^[^ ]+ +/, "", cmd); args[pid] = cmd
      w = cmd; sub(/ .*/, "", w); sub(/.*\//, "", w); exe[pid] = w; order[++n] = pid }
    END {
      min_rss = min_rss_mb * 1024
      if (claude == "") {   # no CLAUDE_PID: the nearest ancestor of the hook that looks like claude
        p = self; while (p != "" && p > 1 && !is_claude(p)) p = par[p]
        if (p != "" && is_claude(p)) claude = p
      }
      if (claude == "") exit
      p = self; while (p != "" && p > 1) { skip[p] = 1; p = par[p] }
      for (k = 1; k <= n; k++) {
        pid = order[k]
        if (ins[pid] != 1 || skip[pid] || pid == claude || is_claude(pid)) continue
        if (et[pid] <= min_age && rss[pid] <= min_rss) continue
        c = pid; hops = 0   # the ancestor that is a direct child of claude, if any
        while (c != "" && c > 1 && par[c] != claude && hops++ < 64) c = par[c]
        if (par[c] == claude) {
          if (exe[c] !~ /^-?(ba|z|da|k)?sh$/ || args[c] !~ /shell-snapshot/) continue   # MCP server or wrapper
          if (c == pid) continue                                                      # tool shell waiting
        }
        printf "%s|%d|%d|%s\n", pid, et[pid] / 60, rss[pid] / 1024, substr(args[pid], 1, 100)
      }
    }' 2>/dev/null || true
}

# proc_cwd <pid>: its working directory, empty when unknown.
proc_cwd() {
  if [ -n "${ARFFORNIA_PROC_CWD:-}" ]; then
    awk -v p="$1" '$1 == p { sub(/^[^ ]+ /, ""); print; exit }' "$ARFFORNIA_PROC_CWD" 2>/dev/null || true
  else
    readlink "/proc/$1/cwd" 2>/dev/null || true
  fi
}

# names_own_dir <text>: the text holds one of the paths in OWN_DIRS, as a whole path or a parent
# (/ws/wt-mods is not in /ws/wt-mods-018).
names_own_dir() {
  local d rest
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    rest="$1"
    while :; do
      case "$rest" in *"$d"*) rest="${rest#*"$d"}" ;; *) break ;; esac
      case "$rest" in [A-Za-z0-9._-]*) ;; *) return 0 ;; esac
    done
  done <<EOF_OWN
$OWN_DIRS
EOF_OWN
  return 1
}

# arf_units: running systemd user units named arf-* that work in OWN_DIRS.
arf_units() {
  local sc="${ARFFORNIA_SYSTEMCTL:-systemctl}" unit info cg pid
  have "$sc" && [ -n "$OWN_DIRS" ] || return 0
  with_timeout 2 "$sc" --user list-units --state=running --no-legend --plain 'arf-*' 2>/dev/null \
    | awk '$1 ~ /^arf-/ { print $1 }' | while IFS= read -r unit; do
      info="$(with_timeout 2 "$sc" --user show "$unit" -p WorkingDirectory -p ExecStart -p MainPID -p ControlGroup 2>/dev/null </dev/null || true)"
      pid="$(printf '%s\n' "$info" | sed -n 's/^MainPID=//p')"
      cg="$(printf '%s\n' "$info" | sed -n 's/^ControlGroup=//p')"
      for pid in $pid $( [ -n "$cg" ] && head -n 20 "/sys/fs/cgroup$cg/cgroup.procs" 2>/dev/null || true); do
        info="$info
$(proc_cwd "$pid")"
      done
      names_own_dir "$info" && printf '%s\n' "$unit"
    done || true
}

# own_processes: keep the stray_processes lines whose working directory or command is in OWN_DIRS.
own_processes() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    names_own_dir "$(proc_cwd "${line%%|*}")
${line##*|}" && printf '%s\n' "$line"
  done
  return 0
}

# hygiene_check <agent label> [own dirs, one per line]: sets HYGIENE_MSG once per set of strays for
# this agent.
hygiene_check() {
  local who="$1" sid procs units key dir told text
  [ "${ARFFORNIA_NO_PROC_CHECK:-}" = "1" ] && return 0
  sid="$(json_get .session_id)"; [ -n "$sid" ] || return 0
  OWN_DIRS="${2:-}"
  case "$who" in
    sub-*)
      [ -n "$OWN_DIRS" ] || return 0
      procs="$(stray_processes "$sid" "${CLAUDE_PID:-}" "$$" | own_processes)" ;;
    *) procs="$(stray_processes "$sid" "${CLAUDE_PID:-}" "$$")" ;;
  esac
  units="$(arf_units)"
  [ -n "$procs$units" ] || return 0
  key="$( { printf '%s\n' "$procs" | cut -d'|' -f1,4; printf '%s\n' "$units"; } | hash_stdin)"
  dir="$(harness_state_base)/$(safe_name "$sid")"
  told="$dir/procs-told-$(safe_name "$who")"
  [ "$(cat "$told" 2>/dev/null || true)" = "$key" ] && return 0
  mkdir -p "$dir" 2>/dev/null && printf '%s\n' "$key" > "$told" 2>/dev/null || :
  text="Still running from this session:"
  case "$who" in sub-*) text="Still running from the worktree you changed (act only on what you started; your final message must still hold your full report, with one line about these):" ;; esac
  [ -n "$procs" ] && text="$text
$(printf '%s\n' "$procs" | awk -F'|' '{ printf "- pid %s, %s min, %s MB: %s\n", $1, $2, $3, $4 }')"
  [ -n "$units" ] && text="$text
$(printf '%s\n' "$units" | sed 's/^/- systemd user unit /')"
  # shellcheck disable=SC2034  # read by stop.sh and subagent-stop.sh
  HYGIENE_MSG="$text
Stop them or say why they must keep running (they eat the owner's RAM after the session). Docker containers do not show here: stop any docker stack you started (docker compose down)."
}
