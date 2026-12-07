#!/usr/bin/env bash
# loop/role.sh — run one loop role (reviewer, planner, …) as a fresh headless agent.
#
# Under Claude Code a role is a subagent: `.claude/agents/<role>.md`. Any other
# driver (Codex) has no such subagents, and a Claude driver may want a role graded
# by another vendor. This script runs the SAME prompt file in a fresh process —
# fresh context, so the writer is still not its own grader — and prints the
# role's final message (its verdict) on stdout. The brief — exactly what a
# subagent would be given: the step's text, the commit range — comes on stdin.
#
# Usage:
#   loop/role.sh reviewer <<'BRIEF'
#   Step 4 of tasks/phase-1_demo/PLAN.md: <verbatim step text>. Review the staged diff.
#   BRIEF
#   loop/role.sh reviewer --backend claude --model opus --effort high < brief.md
#   loop/role.sh reviewer --steps "4 5" < brief.md       # a batch: one INTENT per step
#   loop/role.sh planner --expect tasks/phase-2_x/PLAN.md < brief.md
#
# Backend: --backend, else $LOOP_ROLE_BACKEND, else the vendor that is NOT the
# driver ($LOOP_AGENT) when its CLI is installed — a grader from another model
# family has other blind spots — else the driver's own (a fresh process still
# keeps writer != grader). So two roles of one task can land on one vendor.
# Model and effort: --model/--effort, else the role file's `model:`/`effort:` for
# claude; for codex, $LOOP_ROLE_CODEX_MODEL (else Codex's default) and the role
# file's `effort:`.
#
# Permissions — flags, not a sandbox of their own. claude: the role file's
# `tools:` as --tools, no MCP servers from config files, `auto` permission mode;
# its Bash can still write. codex: no approvals (and no automatic reviewer to
# grant one), no user execpolicy rules, no network for shell commands, hosted web
# search only for `scout`; `read-only` for a role that only reads, and
# `workspace-write` (the tree, never `.git`) for one that writes a file
# (`Write`/`Edit` in its tools) or must re-run the checks (close-reviewer,
# verifier). $LOOP_ROLE_SANDBOX overrides the codex sandbox. Still in effect:
# a trusted project's `.codex/config.toml` (its MCP servers run outside the
# sandbox) and claude's project settings — review them like any file the loop runs.
#
# The verdict must carry the role's result, once: reviewer `INTENT:` (with
# --steps, `INTENT <n>:` for every step), close-reviewer `VERDICT: close|hold`,
# verifier `VERDICT: PASS|FAIL|INCONCLUSIVE`, adjudicator `RULING:`, plan-reviewer
# a finding line or `The plan is sound.`; planner and scout must have written the
# --expect file during the run. Anything else is a failure, never a pass.
#
# Inside a Codex sandbox the agent could not reach its model, so this exits 3 at
# once: re-run the same command with escalated permissions, as for `git commit`.
# Codex sets CODEX_SANDBOX_NETWORK_DISABLED=1 for escalated commands too, so the
# test is a write to the git dir, which its sandbox makes read-only (the error
# is shown: a git dir that is read-only for another reason fails the same way).
#
# Exit: 0 verdict printed · 1 the agent failed or its reply lacks the role's
# result (the reply and the output tail on stderr) · 2 usage · 3 sandboxed.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$REPO_ROOT" || exit 1
# shellcheck source=backends.sh
source "$SCRIPT_DIR/backends.sh"
AGENTS_DIR="${LOOP_AGENTS_DIR:-.claude/agents}"

usage() {
  echo "$*" >&2
  echo "usage: loop/role.sh <role> [--backend claude|codex] [--model M] [--effort E] [--steps \"N …\"] [--expect FILE] < brief" >&2
  exit 2
}
[[ "${1:-}" == -h || "${1:-}" == --help ]] && {
  awk 'NR == 1 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$SCRIPT_DIR/role.sh"
  exit 0
}
ROLE="${1:-}"
[[ -n "$ROLE" && "$ROLE" != -* ]] || usage "which role?"
shift
BACKEND="${LOOP_ROLE_BACKEND:-}"
MODEL=""
EFFORT=""
STEPS=""
EXPECT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend | --model | --effort | --steps | --expect)
      [[ $# -ge 2 && -n "$2" ]] || usage "$1 needs a value"
      case "$1" in
        --backend) BACKEND="$2" ;;
        --model) MODEL="$2" ;;
        --effort) EFFORT="$2" ;;
        --steps) STEPS="$2" ;;
        --expect) EXPECT="$2" ;;
      esac
      shift 2
      ;;
    *) usage "unknown arg: $1" ;;
  esac
done

FILE="$AGENTS_DIR/$ROLE.md"
[[ "$ROLE" =~ ^[A-Za-z0-9_-]+$ && -f "$FILE" ]] || usage "no role file $FILE"
# Frontmatter: the block between the first two `---` lines.
front() { awk -v k="$1" 'NR == 1 && $0 == "---" {f = 1; next} f && $0 == "---" {exit} f && index($0, k ": ") == 1 {print substr($0, length(k) + 3); exit}' "$FILE"; }
body="$(awk 'NR == 1 && $0 == "---" {f = 1; next} f && $0 == "---" {f = 0; next} !f {print}' "$FILE")"

case "$ROLE" in planner | scout) [[ -n "$EXPECT" ]] || usage "$ROLE needs --expect <the file it must write>" ;; esac
[[ "$STEPS" =~ ^[0-9]+( [0-9]+)*$ || -z "$STEPS" ]] || usage "--steps takes step numbers: \"4 5\""

brief="$(cat)"
[[ -n "${brief//[[:space:]]/}" ]] || usage "empty brief on stdin — give the role what a subagent would get (the step's text, the commit range)"

sandboxed() { # → 0 when the git dir is not writable under Codex; the error in $PROBE
  local gd
  [[ "${CODEX_SANDBOX_NETWORK_DISABLED:-}" == 1 ]] || return 1
  gd="$(git rev-parse --absolute-git-dir 2>/dev/null)" || return 1 # no git dir: nothing to test, try the run
  PROBE="$(mktemp "$gd/.role-probe.XXXXXX" 2>&1)" && rm -f "$PROBE" && return 1
  return 0
}
if sandboxed; then
  echo "!! cannot write the git dir ($PROBE): this looks like Codex's sandbox, where loop/role.sh cannot reach a model. Re-run this same command with escalated permissions (require_escalated), as for git commit." >&2
  exit 3
fi

if [[ -z "$BACKEND" ]]; then
  case "${LOOP_AGENT:-}" in
    codex) other=claude ;;
    *) other=codex ;;
  esac
  if command -v "$other" >/dev/null 2>&1; then BACKEND="$other"; else BACKEND="${LOOP_AGENT:-claude}"; fi
fi
case "$BACKEND" in claude | codex) ;; *) usage "unknown --backend: $BACKEND (claude, codex)" ;; esac
"${BACKEND}_check" || exit 1
[[ -n "$EFFORT" ]] || EFFORT="$(front effort)"
tools="$(front tools | tr -d ' ')"

LOG=""
LAST=""
PROMPT=""
child=""
trap 'rm -f ${LOG:+"$LOG"} ${LAST:+"$LAST"} ${PROMPT:+"$PROMPT"}' EXIT
# shellcheck disable=SC2317 # reason: invoked by traps
on_signal() {
  trap - TERM INT HUP
  [[ -n "$child" ]] && kill_tree "$child" && wait "$child" 2>/dev/null
  exit "$1"
}
trap 'on_signal 143' TERM
trap 'on_signal 130' INT
trap 'on_signal 129' HUP
LOG="$(mktemp "${TMPDIR:-/tmp}/loop-role.XXXXXX")" || exit 1
LAST="$(mktemp "${TMPDIR:-/tmp}/loop-role-final.XXXXXX")" || exit 1
PROMPT="$(mktemp "${TMPDIR:-/tmp}/loop-role-prompt.XXXXXX")" || exit 1

if [[ "$BACKEND" == claude ]]; then
  # The role's instructions go in the system prompt, the driver's brief in the
  # user turn: the writer's text cannot pose as the grader's instructions.
  [[ -n "$MODEL" ]] || MODEL="$(front model)"
  printf '%s\n' "$brief" >"$PROMPT"
  argv=(claude -p --append-system-prompt "$body")
  [[ -n "$MODEL" ]] && argv+=(--model "$MODEL")
  [[ -n "$EFFORT" ]] && argv+=(--effort "$EFFORT")
  [[ -n "$tools" ]] && argv+=(--tools "$tools")
  argv+=(--strict-mcp-config --permission-mode auto --disallowedTools=ScheduleWakeup,CronCreate)
else
  # Codex reads no AGENTS.md here (project_doc_max_bytes=0): name the rules.
  rules=""
  for f in ${LOOP_RULES:-RULES.md AGENTS.md}; do [[ -f "$f" ]] && rules="$rules \`$f\`"; done
  printf '%s\n\n%s\n\n## Your brief (from the loop driver)\n\n%s\n' "$body" \
    "${rules:+The rules of this project are not in your context: read${rules} first.}" "$brief" >"$PROMPT"
  sandbox="read-only"
  case ",$tools," in *,Write,* | *,Edit,*) sandbox="workspace-write" ;; esac
  case "$ROLE" in close-reviewer | verifier) sandbox="workspace-write" ;; esac
  sandbox="${LOOP_ROLE_SANDBOX:-$sandbox}"
  [[ -n "$MODEL" ]] || MODEL="${LOOP_ROLE_CODEX_MODEL:-}"
  argv=(codex exec)
  [[ -n "$MODEL" ]] && argv+=(-m "$MODEL")
  [[ -n "$EFFORT" ]] && argv+=(-c "model_reasoning_effort=$EFFORT")
  web=disabled
  [[ "$ROLE" == scout ]] && web=live
  argv+=(-s "$sandbox" -c approval_policy=never -c approvals_reviewer=user -c sandbox_workspace_write.network_access=false -c "web_search=$web"
    --ignore-rules --ignore-user-config -c project_doc_max_bytes=0 -o "$LAST" -)
fi

START="$PROMPT" # written just before the launch, never after: planner/scout output must be newer
# The final message lands in $LAST — claude -p prints it on stdout, codex exec
# writes it to -o and its transcript to stdout — and everything else in $LOG.
# The role reads where.sh like any agent: tell it which agent it is.
if [[ "$BACKEND" == claude ]]; then
  LOOP_AGENT="$BACKEND" "${argv[@]}" >"$LAST" 2>"$LOG" <"$PROMPT" &
else
  LOOP_AGENT="$BACKEND" "${argv[@]}" >"$LOG" 2>&1 <"$PROMPT" &
fi
child=$!
wait "$child"
rc=$?
child=""
verdict="$(cat "$LAST")"

one() { # one <ERE> — exactly one line of the reply matches
  [[ "$(grep -cE "$1" <<<"$verdict")" -eq 1 ]]
}
contract_ok() { # the role's result is in its reply, once (or it wrote its file)
  local lead='^[[:space:]`*>-]*' end='[[:space:]`*]*' stop='([^[:alnum:]-]|$)' n
  case "$ROLE" in
    reviewer)
      grep -qE "${lead}INTENT( [0-9]+)?:${end}(satisfied|shortfall|creep)${stop}" <<<"$verdict" || return 1
      for n in $STEPS; do one "${lead}INTENT $n:${end}(satisfied|shortfall|creep)${stop}" || return 1; done
      [[ -n "$STEPS" ]] || one "${lead}INTENT( [0-9]+)?:"
      ;;
    close-reviewer) one "${lead}VERDICT:" && one "${lead}VERDICT:${end}(close|hold)${stop}" ;;
    verifier) one "${lead}VERDICT:" && one "${lead}VERDICT:${end}(PASS|FAIL|INCONCLUSIVE)${stop}" ;;
    adjudicator) one "${lead}RULING:" && one "${lead}RULING:${end}(fits|re-scope|raise-with-basis|blocked)${stop}" ;;
    plan-reviewer)
      grep -qE "${lead}(CRITICAL|HIGH|MEDIUM|LOW)[[:space:]]" <<<"$verdict" ||
        grep -qxiE "${lead}the plan is sound\.?[[:space:]]*" <<<"$verdict"
      ;;
    planner | scout) [[ -f "$EXPECT" && "$EXPECT" -nt "$START" ]] ;;
    *) return 0 ;; # a project's own role: no known contract
  esac
}
fail() {
  tail -n 20 "$LOG" >&2
  [[ -n "${verdict//[[:space:]]/}" ]] && printf -- '---- reply ----\n%s\n' "$verdict" >&2
  echo "!! role $ROLE on $BACKEND: $1 — do not commit, close or tag on it" >&2
  exit 1
}
[[ "$rc" -eq 0 ]] || fail "exited $rc"
[[ -n "${verdict//[[:space:]]/}" ]] || fail "printed no verdict"
contract_ok || fail "its reply lacks the $ROLE result (see the role file's output format)"
printf '%s\n' "$verdict"
