# shellcheck shell=bash
# loop/backends.sh — how loop.sh starts each agent CLI. Sourced, never run.
#
# loop.sh starts the command itself, in the background, so its signal traps and
# lock handling cover every backend the same way: no wrapper process sits
# between the harness and the CLI. A backend is a set of functions named
# <backend>_<verb>; adding one means adding these:
#
#   <b>_check                    exit 0 when the CLI is usable, else say why on stderr
#   <b>_perms                    the permission flags, one line (the banner prints it)
#   <b>_argv <prompt-file>       fill AGENT_ARGV with the command for one iteration, and
#                                AGENT_STDIN with the file to feed it ("" = none)
#   <b>_describe                 one banner line: the config the CLI will read
#   <b>_marker_line              print the line the marker is read from (optional;
#                                default: the last `<<LOOP:` line of the whole output)
#   <b>_limit_text               print the text a failed run is checked for a usage or
#                                rate limit in (optional; default: the whole output)
#   <b>_login_re                 ERE of env names that are the CLI's own login, left out
#                                of loop.sh's credential warning (optional)
#   <b>_push_default             0 if the loop must not push unless --push (optional; 1)
#
# Inputs, set by loop.sh: MODEL (may be empty), UNATTENDED (0|1), DRY_RUN (0|1),
# OUT_FILE (the run's whole output), LAST_FILE (emptied before every run; a
# backend that writes its final message to a file writes it there).
# Under DRY_RUN the prompt is shown as "$(cat <file>)", not inlined.

# ── shared ───────────────────────────────────────────────────────────────────
# kill_tree <pid> — stop a process and everything it started: TERM each process
# once as it is found, KILL what is left after $KILL_GRACE seconds (default 10),
# and return only when none runs (1 if some still run 5 s after the KILL). An
# escalated tool call or a nested `loop/role.sh` agent is a grandchild of the
# CLI: signalling only the CLI would leave it running after the loop released
# its lock. The tree is re-read on every pass, so a process forked while the
# others shut down is caught too; once its parent is gone, only its session
# finds it — loop.sh starts the agent as a session leader (setsid) where it can.
# Each pass lists the whole tree before signalling any of it, so no child is
# orphaned (and lost) by its parent's death before it was seen.
descendants() { # descendants <pid> — children, grandchildren, …
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do
    echo "$c"
    descendants "$c"
  done
}
running() { # running <pid> — alive and not a zombie
  local s
  s="$(ps -o stat= -p "$1" 2>/dev/null)"
  [[ -n "$s" && "$s" != Z* ]]
}
kill_tree() {
  local seen=" " live p q n=0 grace=$((${KILL_GRACE:-10} * 10))
  while :; do
    live=""
    for p in $(
      for q in $1 $seen; do echo "$q" && descendants "$q"; done
      ps -eo pid=,sid= 2>/dev/null | awk -v s="$1" '$2 == s {print $1}'
    ); do
      running "$p" || continue
      [[ "$live" == *" $p "* ]] || live="$live $p "
      [[ "$seen" == *" $p "* ]] && continue
      seen="$seen$p "
      kill -TERM "$p" 2>/dev/null
    done
    [[ -z "$live" ]] && return 0
    # shellcheck disable=SC2086 # reason: a pid list, split on purpose
    [[ "$n" -ge "$grace" ]] && kill -KILL $live 2>/dev/null
    [[ "$n" -ge $((grace + 50)) ]] && return 1
    sleep 0.1
    n=$((n + 1))
  done
}

# ── claude ───────────────────────────────────────────────────────────────────
claude_check() {
  command -v claude >/dev/null || {
    echo "claude CLI not on PATH" >&2
    return 1
  }
}
claude_perms() {
  # `auto` keeps a classifier in the loop (supervised); --skip-permissions
  # removes it (unattended) — then the human-only boundary in AGENTS.md and the
  # BLOCKED marker are the only guardrail.
  if [[ "$UNATTENDED" -eq 1 ]]; then echo "--dangerously-skip-permissions"; else echo "--permission-mode auto"; fi
}
claude_argv() {
  local prompt perm
  if [[ "$DRY_RUN" -eq 1 ]]; then prompt="\"\$(cat $1)\""; else prompt="$(cat "$1")"; fi
  read -r -a perm <<<"$(claude_perms)"
  AGENT_ARGV=(claude -p "$prompt")
  AGENT_STDIN=""
  [[ -n "$MODEL" ]] && AGENT_ARGV+=(--model "$MODEL")
  # A timer tool keeps a headless `claude -p` alive until the timer fires: an agent
  # that sets a "fallback" ScheduleWakeup while its reviewer runs idles for the whole
  # delay after its marker (measured: 16-50 min per iteration). Deny the timer tools.
  AGENT_ARGV+=("${perm[@]}" --disallowedTools=ScheduleWakeup,CronCreate)
}
claude_describe() { echo "CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR:-<default>}"; }
claude_login_re() { echo '^(ANTHROPIC|CLAUDE)_'; }

# ── codex ────────────────────────────────────────────────────────────────────
# Supervised = --approve-for-me: the workspace-write sandbox (no .git writes, no
# network) with every escalation — a `git commit`, a nested `loop/role.sh` call —
# judged by Codex's automatic reviewer instead of a person; the counterpart of
# claude's `auto`, and like it a classifier: it can approve a push or a
# destructive command. Hence pushing is off unless --push (codex_push_default),
# and unattended (no sandbox, no approvals) belongs inside a container or VM.
# --ignore-user-config: the user's config.toml (plugins, MCP servers, model
# defaults) stays out of a headless run; the login in $CODEX_HOME still applies.
# project_doc_max_bytes=0: Codex injects no AGENTS.md, so what it read is exactly
# what where.sh lists (LOOP_AGENT=codex puts the rules in `.read`) — never a copy
# cut at the size limit, never one skipped for an untrusted project.
# The prompt goes on stdin (`-`), so no prompt text can be parsed as an option.
codex_check() {
  command -v codex >/dev/null || {
    echo "codex CLI not on PATH" >&2
    return 1
  }
}
codex_perms() {
  if [[ "$UNATTENDED" -eq 1 ]]; then echo "--dangerously-bypass-approvals-and-sandbox"; else echo "--approve-for-me"; fi
}
codex_argv() {
  local perm
  read -r -a perm <<<"$(codex_perms)"
  AGENT_ARGV=(codex exec)
  AGENT_STDIN="$1"
  [[ -n "$MODEL" ]] && AGENT_ARGV+=(-m "$MODEL")
  AGENT_ARGV+=("${perm[@]}" --ignore-user-config -c project_doc_max_bytes=0 -o "$LAST_FILE" -)
}
codex_describe() { echo "CODEX_HOME=${CODEX_HOME:-<default>} (its config.toml ignored)"; }
# `codex exec` prints its whole transcript; -o holds only the final message. The
# marker counts only as that message's exact last non-blank line, so neither a
# marker quoted while working nor one quoted in the closing prose is taken.
codex_marker_line() {
  awk 'NF {l = $0} END {print l}' "$LAST_FILE" | grep -xE '<<LOOP:[A-Z_]+>>[[:space:]]*' || true
}
# A failed run's limit message is the CLI's own error line (`ERROR: …`), not a word
# anywhere in the transcript ("quota" in a file the agent read is no usage limit).
codex_limit_text() { grep -E '^ERROR: ' "$OUT_FILE" | tail -n 3; }
codex_login_re() { echo '^(OPENAI_API_KEY|CODEX_API_KEY)$'; }
codex_push_default() { echo 0; }
