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
#   <b>_argv <prompt-file>       fill AGENT_ARGV with the command for one iteration
#   <b>_describe                 one banner line: the config the CLI will read
#
# Inputs, set by loop.sh: MODEL (may be empty), UNATTENDED (0|1), DRY_RUN (0|1).
# Under DRY_RUN the prompt is shown as "$(cat <file>)", not inlined.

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
  [[ -n "$MODEL" ]] && AGENT_ARGV+=(--model "$MODEL")
  # A timer tool keeps a headless `claude -p` alive until the timer fires: an agent
  # that sets a "fallback" ScheduleWakeup while its reviewer runs idles for the whole
  # delay after its marker (measured: 16-50 min per iteration). Deny the timer tools.
  AGENT_ARGV+=("${perm[@]}" --disallowedTools=ScheduleWakeup,CronCreate)
}
claude_describe() { echo "CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR:-<default>}"; }
