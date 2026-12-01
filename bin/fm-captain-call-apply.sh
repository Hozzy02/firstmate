#!/usr/bin/env bash
# fm-captain-call-apply.sh - turn option picks made outside chat into keyed
# captain answers, after re-checking each one against this fleet's own records.
#
# An option-pick channel (a dashboard, for example) shows a captain call under
# an opaque handle and later hands back the option the captain picked. That
# pick arrives over a network, so nothing in it is trusted: this script checks
# it against the publisher's private record of what was published and against
# live fleet state, and only then feeds the one keyed-answer intake,
# `bin/fm-captain-hold.sh answers`, in the home that owns the call. It maps
# nothing by guesswork, chooses no close mode a card did not declare, and
# closes nothing itself. The words recorded as the captain's decision are the
# option value and label held in this fleet's own card
# (bin/fm-captain-call.sh); no incoming text is ever recorded.
#
# IT NEVER RUNS ON ITS OWN. Nothing in this repository schedules, arms, or
# calls it: no watcher, session-start step, launchd job, or cron entry. It acts
# only when invoked, and even then refuses every pick unless the home has
# switched answers on (`config/captain-call-answers`, owned by
# bin/fm-captain-call.sh).
#
# Usage:
#   fm-captain-call-apply.sh apply --answers <file> --published <file> --source <provenance>
#   fm-captain-call-apply.sh results
#
# `apply` reads two local files and prints one JSON result line per answer.
#
#   --answers    what the channel returned, a JSON array of at most 100 objects
#                with exactly these keys:
#                  answer_id  the channel's id for this pick, [A-Za-z0-9_-]{8,64}
#                  handle     the opaque card handle, 32 lowercase hex
#                  version    the question version the pick was made against,
#                             32 lowercase hex
#                  option     the picked option value
#                  label      the option label the channel says it showed
#                  at         when the pick was saved, YYYY-MM-DDTHH:MM:SSZ
#   --published  the publisher's private record of what it sent, written on
#                this machine: {"schema":"fm-captain-call-published.v1",
#                "cards":{"<handle>":{"owner","task_id","lifecycle","version"}}}.
#                `owner` is `main` for the invoking home or a registered
#                secondmate id, `lifecycle` is the card's published lifecycle
#                identity, and `version` is the question version as last
#                published. The file must be a regular file owned by the
#                invoking user with no group or other permission bits.
#   --source     provenance text of at most 64 characters naming the channel;
#                the durable decision records it followed by the answer id.
#
# A document that cannot be read as described applies nothing and exits 2.
#
# Each answer is refused at the first check that fails, in this order:
#
#   answers switched off in the invoking home        refused     answers-off
#   a field missing or malformed                     refused     malformed
#   the handle is not in the published record        refused     unknown-handle
#   `at` is unreadable or over 5 minutes ahead       refused     time-invalid
#   the pick is 24 hours old or older                expired     expired
#   the version differs from the published one       refused     question-changed
#   the owner is no registered local home            refused     unknown-home
#   the owner is a remote secondmate                 refused     remote-home
#   answers switched off in the owning home          refused     answers-off
#   the task is no longer held for the captain       superseded  already-answered
#   the call's lifecycle identity changed            refused     lifecycle-changed
#   the owning home has no valid card for the task   refused     no-card
#   the card is not answerable                       refused     not-answerable
#   the option is not listed on the card             refused     unknown-option
#   the label shown differs from the card's label    refused     label-mismatch
#   the keyed-answer intake skipped the answer       refused     intake-refused
#   the intake closed the call                       applied     ok
#
# Lifecycle identity is compared three ways: the published record, the card,
# and the live call must all agree, so a pick made against an earlier hold of
# the same task can never land on a later question.
#
# Two outcomes are not final and are reported as `retry` without being
# recorded: `state-unknown`, when a home's backlog could not be read, and
# `intake-failed`, when the intake ran but printed no verdict. Nothing was
# applied in the first case and the second resumes safely, so the caller should
# present the same answer again. `apply` exits 0 when every answer reached a
# final result and 75 when any answer needs a retry.
#
# REPLAYS ARE HARMLESS. Every final result is recorded under its answer id
# before it is printed, and an answer id that already has a final result is
# answered from that record without touching fleet state. Before the intake is
# fed, an `applying` intent is recorded with the exact keyed line. A later run
# that finds an intent settles it before any other check: when the call is no
# longer held it asks the intake again with that identical line, which the
# intake recognizes as an exact repeat and can no longer use to close anything,
# and when the call is still held the answer goes through every check again.
#
# `results` prints every final result as a JSON array of
# {answer_id, result, code, at}, oldest first, where `at` is when this fleet
# recorded the result. That is the record a channel reads to report back.
#
# Records live in `state/captain-call-answers/<answer-id>.json` in the invoking
# home, mode 0600. They hold no question text, label, or captain words.
# Nothing here prunes them: an answer id replayed after its record was removed
# is still refused once it is 24 hours old.
#
# FM_CAPTAIN_CALL_NOW (YYYY-MM-DDTHH:MM:SSZ) overrides the clock for tests.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-ff-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-ff-lib.sh"  # validate_secondmate_home and the registry parser

LEDGER_DIR="$STATE/captain-call-answers"
LEDGER_SCHEMA=fm-captain-call-answer.v1
PUBLISHED_SCHEMA=fm-captain-call-published.v1
MAX_ANSWERS=100
MAX_ANSWERS_BYTES=262144
MAX_PUBLISHED_BYTES=1048576
MAX_AGE_SECONDS=86400
MAX_SKEW_SECONDS=300

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-captain-call-apply: %s\n' "$*" >&2
  exit 1
}

bad_input() {
  printf 'fm-captain-call-apply: %s\n' "$*" >&2
  exit 2
}

if [ "$(uname 2>/dev/null || true)" = Darwin ]; then
  file_owner_mode() { /usr/bin/stat -f '%u %Lp' "$1" 2>/dev/null; }
else
  file_owner_mode() { stat -c '%u %a' "$1" 2>/dev/null; }
fi

file_bytes() { LC_ALL=C wc -c < "$1" | tr -d ' '; }

now_stamp() {
  if [ -n "${FM_CAPTAIN_CALL_NOW:-}" ]; then
    printf '%s\n' "$FM_CAPTAIN_CALL_NOW"
  else
    date -u +%Y-%m-%dT%H:%M:%SZ
  fi
}

ledger_path() { printf '%s/%s.json\n' "$LEDGER_DIR" "$1"; }

prepare_ledger() {
  (umask 077; mkdir -p "$LEDGER_DIR") || fail "cannot create $LEDGER_DIR"
  [ -d "$LEDGER_DIR" ] && [ ! -L "$LEDGER_DIR" ] || fail "answer ledger dir is unsafe: $LEDGER_DIR"
}

# Read one ledger record into LEDGER_RECORD. Returns 1 when the answer id has
# no record. A record that exists but cannot be trusted stops the run, because
# treating it as absent would let a recorded answer be applied a second time.
LEDGER_RECORD=
read_ledger() {  # <answer-id>
  local path
  path=$(ledger_path "$1")
  LEDGER_RECORD=
  [ -e "$path" ] || [ -L "$path" ] || return 1
  [ -f "$path" ] && [ ! -L "$path" ] || fail "answer ledger record is unsafe: $path"
  LEDGER_RECORD=$(jq -ce --arg schema "$LEDGER_SCHEMA" --arg id "$1" '
    select(type == "object" and .schema == $schema and .answer_id == $id
           and (.state == "applying" or .state == "final"))' "$path" 2>/dev/null) \
    || fail "answer ledger record is unreadable: $path"
  [ -n "$LEDGER_RECORD" ] || fail "answer ledger record is unreadable: $path"
}

write_ledger() {  # <answer-id> <record-json>
  local dest tmp
  dest=$(ledger_path "$1")
  tmp=$(umask 077; mktemp "$LEDGER_DIR/.answer.XXXXXX") || fail "cannot stage the result for $1"
  if ! { printf '%s\n' "$2" > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    fail "cannot record the result for $1"
  fi
}

# Record a final result, then print it. The order is the contract: a result is
# never reported before it is durable.
finish() {  # <answer-id> <result> <code> <context-json>
  local record
  record=$(jq -cn --arg schema "$LEDGER_SCHEMA" --arg id "$1" --arg result "$2" --arg code "$3" \
    --arg at "$(now_stamp)" --argjson context "$4" \
    '$context + {schema: $schema, answer_id: $id, state: "final", result: $result, code: $code, at: $at}') \
    || fail "cannot compose the result for $1"
  write_ledger "$1" "$record"
  printf '%s' "$record" | jq -c '{answer_id, result, code, at}'
}

RETRIES=0
retry_later() {  # <answer-id> <code>
  RETRIES=$((RETRIES + 1))
  jq -cn --arg id "$1" --arg code "$2" '{answer_id: $id, result: "retry", code: $code, at: null}'
}

# Run a fleet command in the home that owns a call. The invoking home's
# directory overrides must not follow it there.
in_home() {  # <home> <command> [args...]
  local home=$1
  shift
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$home" "$@"
}

# bin/fm-captain-call.sh owns what "answers switched on" means for a home.
home_answers_enabled() {  # <home>
  in_home "$1" "$SCRIPT_DIR/fm-captain-call.sh" enabled
}

# Resolve an owner to its home. Sets OWNER_HOME, or OWNER_REFUSAL on failure.
OWNER_HOME=
OWNER_REFUSAL=
resolve_owner() {  # <owner>
  OWNER_HOME=
  OWNER_REFUSAL=unknown-home
  if [ "$1" = main ]; then
    OWNER_HOME=$FM_HOME
    return 0
  fi
  secondmate_registry_line_for_id "$DATA/secondmates.md" "$1" || return 1
  if [ "$SECONDMATE_REGISTRY_REMOTE" -ne 0 ]; then
    OWNER_REFUSAL=remote-home
    return 1
  fi
  validate_secondmate_home "$1" "$SECONDMATE_REGISTRY_HOME" 2>/dev/null || return 1
  OWNER_HOME=$VALIDATED_HOME
}

epoch_of() {  # <YYYY-MM-DDTHH:MM:SSZ>
  jq -rn --arg at "$1" '$at | fromdateiso8601' 2>/dev/null
}

# Feed one keyed line to the intake in the owning home and map its verdict.
# Prints nothing; sets INTAKE_RESULT and INTAKE_CODE (empty result = no verdict).
INTAKE_RESULT=
INTAKE_CODE=
feed_intake() {  # <home> <task-id> <value> <label> <mode> <source>
  local home=$1 task=$2 value=$3 label=$4 mode=$5 source=$6 output line
  INTAKE_RESULT=
  INTAKE_CODE=
  output=$(printf '%s\t%s\t%s\t%s\n' "$task" "$value" "$label" "$mode" \
    | in_home "$home" "$SCRIPT_DIR/fm-captain-hold.sh" answers --source "$source") || true
  while IFS= read -r line; do
    case "$line" in
      "closed: $task")
        INTAKE_RESULT=applied
        INTAKE_CODE=ok
        return 0
        ;;
      "skipped: $task (already closed)"|"skipped: $task (not held for the captain)")
        INTAKE_RESULT=superseded
        INTAKE_CODE=already-answered
        return 0
        ;;
      "skipped: $task"*|"refused: $task"*)
        INTAKE_RESULT=refused
        INTAKE_CODE=intake-refused
        return 0
        ;;
    esac
  done <<EOF
$output
EOF
}

# Settle an answer this script already accepted and recorded an intent for.
# Returns 0 when it printed an outcome and 1 when the call is still held, in
# which case the caller runs every check again before feeding the intake.
resume_intent() {  # <answer-id> <intent-json> <source>
  local id=$1 intent=$2 source=$3 owner task context rc=0
  owner=$(printf '%s' "$intent" | jq -r '.owner')
  task=$(printf '%s' "$intent" | jq -r '.task_id')
  context=$(printf '%s' "$intent" | jq -c '{handle, option, owner, task_id, lifecycle}')
  if ! resolve_owner "$owner"; then
    retry_later "$id" state-unknown
    return 0
  fi
  in_home "$OWNER_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" open "$task" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 1 ;;
    1|3) : ;;
    *) retry_later "$id" state-unknown; return 0 ;;
  esac
  feed_intake "$OWNER_HOME" "$task" "$(printf '%s' "$intent" | jq -r '.value')" \
    "$(printf '%s' "$intent" | jq -r '.label')" "$(printf '%s' "$intent" | jq -r '.mode')" "$source $id"
  if [ "$INTAKE_RESULT" = applied ]; then
    finish "$id" applied ok "$context"
  else
    finish "$id" superseded already-answered "$context"
  fi
}

process_answer() {  # <answer-json> <published-file> <source> <invoking-enabled>
  local answer=$1 published=$2 source=$3 enabled=$4
  local id handle version option label at card owner task lifecycle context
  local now_epoch at_epoch rc identity shown local_label mode keyed_source intent

  id=$(printf '%s' "$answer" | jq -r '.answer_id')

  rc=0
  read_ledger "$id" || rc=$?
  intent=
  if [ "$rc" -eq 0 ]; then
    if [ "$(printf '%s' "$LEDGER_RECORD" | jq -r '.state')" = final ]; then
      printf '%s' "$LEDGER_RECORD" | jq -c '{answer_id, result, code, at}'
      return 0
    fi
    intent=$LEDGER_RECORD
    ! resume_intent "$id" "$intent" "$source" || return 0
  fi

  context='{}'
  if [ "$enabled" != 1 ]; then
    finish "$id" refused answers-off "$context"
    return 0
  fi

  if ! printf '%s' "$answer" | jq -e '
      (keys | sort) == ["answer_id", "at", "handle", "label", "option", "version"]
      and (.handle | type == "string" and test("\\A[0-9a-f]{32}\\z"))
      and (.version | type == "string" and test("\\A[0-9a-f]{32}\\z"))
      and (.option | type == "string" and test("\\A[A-Za-z0-9._-]{1,128}\\z"))
      and (.label | type == "string" and length >= 1 and length <= 512)
      and (.at | type == "string"
           and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z"))
    ' >/dev/null 2>&1; then
    finish "$id" refused malformed "$context"
    return 0
  fi
  handle=$(printf '%s' "$answer" | jq -r '.handle')
  version=$(printf '%s' "$answer" | jq -r '.version')
  option=$(printf '%s' "$answer" | jq -r '.option')
  label=$(printf '%s' "$answer" | jq -r '.label')
  at=$(printf '%s' "$answer" | jq -r '.at')
  context=$(jq -cn --arg handle "$handle" --arg option "$option" '{handle: $handle, option: $option}')

  card=$(jq -c --arg handle "$handle" '.cards[$handle] // empty' "$published")
  if [ -z "$card" ]; then
    finish "$id" refused unknown-handle "$context"
    return 0
  fi
  owner=$(printf '%s' "$card" | jq -r '.owner')
  task=$(printf '%s' "$card" | jq -r '.task_id')
  lifecycle=$(printf '%s' "$card" | jq -r '.lifecycle')
  context=$(printf '%s' "$context" | jq -c --arg owner "$owner" --arg task "$task" \
    --arg lifecycle "$lifecycle" '. + {owner: $owner, task_id: $task, lifecycle: $lifecycle}')

  # An intent names the one card this answer id was accepted for. An answer
  # that now names a different card is not the same answer.
  if [ -n "$intent" ] && ! printf '%s' "$intent" | jq -e --argjson context "$context" '
      .handle == $context.handle and .option == $context.option and .owner == $context.owner
      and .task_id == $context.task_id and .lifecycle == $context.lifecycle' >/dev/null 2>&1; then
    finish "$id" refused malformed "$context"
    return 0
  fi

  now_epoch=$(epoch_of "$(now_stamp)") || fail "cannot read the clock"
  at_epoch=$(epoch_of "$at") || at_epoch=
  if [ -z "$at_epoch" ] || [ "$at_epoch" -gt $((now_epoch + MAX_SKEW_SECONDS)) ]; then
    finish "$id" refused time-invalid "$context"
    return 0
  fi
  if [ $((now_epoch - at_epoch)) -ge "$MAX_AGE_SECONDS" ]; then
    finish "$id" expired expired "$context"
    return 0
  fi

  if [ "$version" != "$(printf '%s' "$card" | jq -r '.version')" ]; then
    finish "$id" refused question-changed "$context"
    return 0
  fi

  if ! resolve_owner "$owner"; then
    finish "$id" refused "$OWNER_REFUSAL" "$context"
    return 0
  fi
  if ! home_answers_enabled "$OWNER_HOME"; then
    finish "$id" refused answers-off "$context"
    return 0
  fi

  keyed_source="$source $id"
  rc=0
  identity=$(in_home "$OWNER_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" open "$task" --identity 2>/dev/null) || rc=$?
  case "$rc" in
    0) : ;;
    1|3)
      finish "$id" superseded already-answered "$context"
      return 0
      ;;
    *)
      retry_later "$id" state-unknown
      return 0
      ;;
  esac
  if [ "$identity" != "$lifecycle" ]; then
    finish "$id" refused lifecycle-changed "$context"
    return 0
  fi

  rc=0
  shown=$(in_home "$OWNER_HOME" "$SCRIPT_DIR/fm-captain-call.sh" show "$task" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$shown" ]; then
    finish "$id" refused no-card "$context"
    return 0
  fi
  if ! printf '%s' "$shown" | jq -e --arg lifecycle "$lifecycle" '
      .current == true and .lifecycle == $lifecycle and .answerable == true
      and .type == "decision" and .close == "done"' >/dev/null 2>&1; then
    finish "$id" refused not-answerable "$context"
    return 0
  fi
  local_label=$(printf '%s' "$shown" | jq -r --arg option "$option" \
    '[.options[] | select(.value == $option) | .label] | if length == 1 then .[0] else empty end')
  if [ -z "$local_label" ] || [ "$option" = reconcile ]; then
    finish "$id" refused unknown-option "$context"
    return 0
  fi
  if [ "$label" != "$local_label" ]; then
    finish "$id" refused label-mismatch "$context"
    return 0
  fi
  mode=$(printf '%s' "$shown" | jq -r '.close')

  # The keyed line is built only from this fleet's own card: its option value,
  # its label, and its declared close mode.
  write_ledger "$id" "$(printf '%s' "$context" | jq -c --arg schema "$LEDGER_SCHEMA" --arg id "$id" \
    --arg value "$option" --arg label "$local_label" --arg mode "$mode" --arg at "$(now_stamp)" \
    '. + {schema: $schema, answer_id: $id, state: "applying", value: $value, label: $label, mode: $mode, at: $at}')"
  feed_intake "$OWNER_HOME" "$task" "$option" "$local_label" "$mode" "$keyed_source"
  if [ -z "$INTAKE_RESULT" ]; then
    retry_later "$id" intake-failed
    return 0
  fi
  finish "$id" "$INTAKE_RESULT" "$INTAKE_CODE" "$context"
}

command_apply() {
  local answers='' published='' source='' enabled=0 count index answer owner_mode
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --answers) shift; answers=${1:-} ;;
      --published) shift; published=${1:-} ;;
      --source) shift; source=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    [ "$#" -gt 0 ] || { usage >&2; exit 2; }
    shift
  done
  [ -n "$answers" ] && [ -n "$published" ] && [ -n "$source" ] || { usage >&2; exit 2; }
  case "$source" in
    *[!A-Za-z0-9\ ._-]*) bad_input "--source may hold only letters, digits, spaces, dots, underscores, and dashes" ;;
  esac
  [ "${#source}" -le 64 ] || bad_input "--source must be at most 64 characters"

  [ -f "$answers" ] && [ ! -L "$answers" ] || bad_input "the answers file is not a regular file: $answers"
  [ "$(file_bytes "$answers")" -le "$MAX_ANSWERS_BYTES" ] || bad_input "the answers file is too large"
  jq -e --argjson max "$MAX_ANSWERS" '
    type == "array" and length <= $max
    and ([.[] | type == "object" and (.answer_id | type == "string" and test("\\A[A-Za-z0-9_-]{8,64}\\z"))] | all)
    and (([.[].answer_id] | unique | length) == length)
  ' "$answers" >/dev/null 2>&1 \
    || bad_input "the answers file is not an array of at most $MAX_ANSWERS objects with distinct valid answer ids"

  [ -f "$published" ] && [ ! -L "$published" ] || bad_input "the published record is not a regular file: $published"
  owner_mode=$(file_owner_mode "$published") || bad_input "the published record cannot be inspected"
  [ "${owner_mode%% *}" = "$(id -u)" ] || bad_input "the published record is not owned by the invoking user"
  case "${owner_mode##* }" in
    [0-7]00) : ;;
    *) bad_input "the published record must carry no group or other permission bits" ;;
  esac
  [ "$(file_bytes "$published")" -le "$MAX_PUBLISHED_BYTES" ] || bad_input "the published record is too large"
  jq -e --arg schema "$PUBLISHED_SCHEMA" '
    type == "object" and .schema == $schema and (.cards | type == "object")
    and ([.cards | to_entries[]
          | (.key | test("\\A[0-9a-f]{32}\\z"))
            and (.value | type == "object"
                 and (.owner | type == "string" and test("\\A[A-Za-z0-9._-]{1,128}\\z"))
                 and (.task_id | type == "string" and test("\\A[A-Za-z0-9._-]{1,128}\\z"))
                 and (.lifecycle | type == "string"
                      and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?#[0-9]+\\z"))
                 and (.version | type == "string" and test("\\A[0-9a-f]{32}\\z")))] | all)
  ' "$published" >/dev/null 2>&1 \
    || bad_input "the published record does not match $PUBLISHED_SCHEMA"

  prepare_ledger
  if "$SCRIPT_DIR/fm-captain-call.sh" enabled; then enabled=1; fi
  count=$(jq 'length' "$answers")
  index=0
  while [ "$index" -lt "$count" ]; do
    answer=$(jq -c --argjson index "$index" '.[$index]' "$answers")
    process_answer "$answer" "$published" "$source" "$enabled"
    index=$((index + 1))
  done
  [ "$RETRIES" -eq 0 ] || exit 75
}

command_results() {
  local path
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  if [ ! -e "$LEDGER_DIR" ] && [ ! -L "$LEDGER_DIR" ]; then
    printf '[]\n'
    return 0
  fi
  [ -d "$LEDGER_DIR" ] && [ ! -L "$LEDGER_DIR" ] || fail "answer ledger dir is unsafe: $LEDGER_DIR"
  for path in "$LEDGER_DIR"/*.json; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    jq -c --arg schema "$LEDGER_SCHEMA" '
      select(type == "object" and .schema == $schema and .state == "final")
      | {answer_id, result, code, at}' "$path" 2>/dev/null || true
  done | jq -cs 'sort_by([.at, .answer_id])'
}

command -v jq >/dev/null 2>&1 || fail "jq is required"

case "${1:-}" in
  apply) shift; command_apply "$@" ;;
  results) shift; command_results "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
