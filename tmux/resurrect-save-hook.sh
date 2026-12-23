#!/usr/bin/env bash
# tmux-resurrect post-save-layout hook: patches the save file ($1) in place so
# restore brings panes back closer to how they were.
#
# - claude and codex panes resume their live conversation, as
#   `claude --resume <id>` and `codex resume <id>`. ps argv goes stale after
#   /clear, /new or an in-app resume, so the id comes from the running agent:
#   see claude_sessions and codex_session_id. Launch flags are dropped: ps
#   joins argv without quoting, and replaying a positional prompt or claude's
#   -p would resend it. Both replay from the agent's own cwd, which for claude
#   is the worktree if it entered one.
# - vi, vim, nvim or view launched with a non-flag argument (typically a
#   path) is replayed from the cwd of the process the pane started (normally
#   the shell) rather than its own. nvim-tree lcd's into a directory argument,
#   so `nvim docs/foo` would otherwise be replayed from inside docs/foo. Other
#   programs don't chdir themselves, so their own cwd is where they launched.
# - A pane with nothing running gets no command. resurrect finds a pane's
#   program by parent-pid prefix and can pick up another pane's.
# - Sessions named in @resurrect-skip-sessions are left out, for sessions some
#   other process recreates itself (say a cron job, which can be what starts
#   tmux after a reboot). Restoring them too would swap its pane for a bare
#   shell (a from-scratch restore overwrites the only pane) and leave shells it
#   then adds its panes next to, as second windows.

set -u

save_file=${1:?usage: $0 <resurrect save file>}
claude_dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
codex_dir=${CODEX_HOME:-$HOME/.codex}
uuid_re='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
# The start of a session id: all of it, or cut short in its last group.
codex_id_start_re='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{1,12}'
skip_sessions=$(tmux show-option -gqv @resurrect-skip-sessions)

# Listed before anything slow: panes are matched to the save file by index,
# and a pane that closes after resurrect listed them shifts the ones after it.
# pane_title is last because it can be empty, and a tab-IFS `read` drops an
# empty field anywhere else.
t=$'\t'
panes=$(tmux list-panes -a -F "#{session_name}$t#{window_index}$t#{pane_index}$t#{pane_pid}$t#{pane_title}")

# A tmux server that cron started has cron's PATH, without claude's install dir.
PATH=$PATH:$HOME/.local/bin

# "<pid> <session id>" per claude process with a session. `claude agents
# --json` is the interface Claude Code supports for reading session state from
# a script. The save waits on this hook, so the call is bounded where
# coreutils timeout exists; -k covers a claude that ignores the first signal.
bound=
command -v timeout >/dev/null 2>&1 && bound='timeout -k 2 10'
claude_listed=
claude_sessions=$(
  set -o pipefail
  $bound claude agents --json 2>/dev/null |
    jq -r '.[] | select(.kind == "interactive" and .pid and .sessionId) | "\(.pid) \(.sessionId)"' 2>/dev/null
) && claude_listed=1

# Print the id of the session claude process $1 is on, or nothing if it has
# none to come back to.
claude_session_id() {
  local sid
  # A print-mode run is listed like a session, but it is one-shot. Only /proc
  # keeps its arguments apart (a prompt can contain " -p "), so without /proc
  # it counts as a session.
  if grep -qzx -e -p -e --print "/proc/$1/cmdline" 2>/dev/null; then
    return 0
  fi
  sid=$(awk -v pid="$1" '$1 == pid { print $2; exit }' <<<"$claude_sessions")
  [[ $sid =~ $uuid_re ]] || return 0
  # No transcript yet (no prompt since start or fork) means --resume would fail;
  # the pane then keeps its saved argv.
  compgen -G "$claude_dir/projects/*/$sid.jsonl" >/dev/null || return 0
  echo "$sid"
}

# Print the id of the session shown in a codex pane titled $1, or nothing.
# The title is the one place a pane states its session: its process can be a
# client of an app server that other panes share. The id is there only when
# thread-id is among Codex's tui.terminal_title items, and Codex cuts a title
# item to 32 characters, so the title has only the start of the id. The
# session's rollout file is named after the whole id, and a session without
# one has nothing to resume. Another title item, such as the thread name, can
# hold an id too, so the title has to resolve to exactly one session.
codex_session_id() {
  local rest=$1 start files sid found=
  while [[ $rest =~ $codex_id_start_re ]]; do
    start=${BASH_REMATCH[0]}
    rest=${rest#*"$start"}
    files=$(compgen -G "$codex_dir/sessions/*/*/*/rollout-*-$start*.jsonl")
    case $files in
      # No rollout: not a Codex session id.
      '') continue ;;
      # A start that fits several sessions.
      *$'\n'*) return 0 ;;
    esac
    sid=${files%.jsonl}
    sid=${sid: -36}
    [[ $sid =~ $uuid_re ]] || continue
    [ -z "$found" ] || [ "$found" = "$sid" ] || return 0
    found=$sid
  done
  [ -z "$found" ] || echo "$found"
}

# /proc reads where available: pgrep and ps each scan every process.
children_of() {
  cat "/proc/$1/task/$1/children" 2>/dev/null || pgrep -P "$1"
}

proc_comm() {
  local comm
  comm=$(cat "/proc/$1/comm" 2>/dev/null || ps -o comm= -p "$1" 2>/dev/null)
  echo "${comm##*/}"
}

proc_cwd() {
  readlink "/proc/$1/cwd" 2>/dev/null && return
  command -v lsof >/dev/null 2>&1 &&
    lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p'
}

map=$(mktemp) || exit 1
# Plain redirection (not mktemp) so the file gets resurrect's umask mode; the
# resurrect dir is private, and its backup pruning only globs *.txt.
tmp=$save_file.hook.$$
trap 'rm -f "$map" "$tmp"' EXIT

# One line per live pane: session, window, pane, the agent in it (claude or
# codex), that agent's session id, escaped dir to replay from, and 1 if nothing
# runs in it.
while IFS=$t read -r s w p pane_pid title; do
  # With no panes listed, the here-string still feeds one empty line.
  [ -n "$pane_pid" ] || continue
  children=$(children_of "$pane_pid")
  agent= sid= dir= cwd_pid=$pane_pid
  # pane_pid is the agent itself when the pane was created to run it directly.
  for pid in $pane_pid $children; do
    case $(proc_comm "$pid") in
      claude) agent=claude sid=$(claude_session_id "$pid") ;;
      codex) agent=codex sid=$(codex_session_id "$title") ;;
    esac
    [ -n "$sid" ] && { cwd_pid=$pid; break; }
  done
  # An idle pane's dir only needs re-escaping; skip the slow lsof without /proc.
  if [ -n "$sid$children" ] || [ -d "/proc/$pane_pid" ]; then
    dir=$(proc_cwd "$cwd_pid")
    case $dir in
      /*) ;;
      *) dir= ;;
    esac
    case $dir in
      *$'\t'* | *$'\n'* | *\\*) dir= ;;
    esac
    # Restore reads this field with backslash-unescaping `read`.
    dir=${dir// /\\ }
  fi
  idle=0
  [ -z "$sid$children" ] && idle=1
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$w" "$p" "$agent" "$sid" "$dir" "$idle"
done <<<"$panes" >"$map"

# A listing that failed looks the same as panes with nothing to resume, and
# only a restore would show the difference.
if [ -z "$claude_listed" ] && cut -f4 "$map" | grep -qx claude; then
  msg='resurrect save hook: could not list claude sessions; claude panes keep their launch command'
  # Older tmux has no -d.
  tmux display-message -d 5000 "$msg" 2>/dev/null || tmux display-message "$msg"
fi

# Pane lines have 11 fields; dir ($8) and command ($11) carry a ':' guard. A
# line whose $8 lacks it was shifted by an empty pane title and is left alone,
# as is a pane that closed since resurrect listed it.
awk -F'\t' -v OFS='\t' -v skip_list="$skip_sessions" '
  BEGIN { n = split(skip_list, names, " "); for (i = 1; i <= n; i++) skip[names[i]] = 1 }
  FILENAME == ARGV[1] {
    k = $1 SUBSEP $2 SUBSEP $3; agent[k] = $4; sid[k] = $5; dir[k] = $6; idle[k] = $7
    if ($5 != "") live[$5] = 1
    next
  }
  # Untyped lines continue a multi-line pane command and go with their pane line.
  $1 == "pane" || $1 == "window" || $1 == "grouped_session" {
    drop = ($2 in skip) || ($1 == "grouped_session" && ($3 in skip))
  }
  $1 == "state" {
    drop = 0
    # Restore reads this line with a tab-IFS `read`, which collapses an empty
    # field, so a skipped client session gives way to the last session.
    if ($3 in skip) $3 = ""
    if ($2 in skip) { $2 = $3; $3 = "" }
  }
  drop { next }
  $1 == "pane" && NF == 11 && $8 ~ /^:/ && (($2 SUBSEP $3 SUBSEP $6) in idle) {
    k = $2 SUBSEP $3 SUBSEP $6
    if (sid[k] != "") {
      # Keep in sync with @resurrect-processes in tmux.conf, which restores only these forms.
      if (agent[k] == "codex") {
        $11 = ":codex resume " sid[k]
      } else {
        $11 = ":claude --resume " sid[k]
        # Two panes on one conversation would interleave writes into one transcript.
        if (sid[k] in seen) $11 = $11 " --fork-session"
        seen[sid[k]] = 1
      }
      if (dir[k] != "") $8 = ":" dir[k]
    } else if (idle[k]) {
      $11 = ":"
      # Same dir resurrect saw, minus its space collapsing and partial escaping.
      if (dir[k] != "") $8 = ":" dir[k]
    } else if ($11 ~ /^:claude --resume [0-9a-f-]+( --fork-session)?$/) {
      # Unresolved, so restore replays this argv as is. A pane live on the id
      # owns it, and a replayed fork writes to a new id, so neither claims it.
      split($11, argv, " ")
      if ($11 !~ / --fork-session$/) {
        if ((argv[3] in live) || (argv[3] in seen)) $11 = $11 " --fork-session"
        else seen[argv[3]] = 1
      }
    } else if (dir[k] != "" && $11 ~ /^:[^ ]+ (.* )?[^- ]/) {
      # Only when the replayed editor ($11, the child of the pane shell) is
      # also the foreground program ($10), which a nested shell breaks. Bare
      # nvim after :cd keeps its own cwd: that is where it was, and nothing
      # relative is replayed.
      split(substr($11, 2), argv, " ")
      n = split(argv[1], path, "/")
      if (path[n] == $10 && $10 ~ /^(vi|vim|nvim|view)$/) $8 = ":" dir[k]
    }
  }
  { print }
' "$map" "$save_file" >"$tmp" && mv "$tmp" "$save_file"
