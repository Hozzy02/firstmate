#!/usr/bin/env bash
# fm-captain-call.sh - the durable option card of an open captain call.
#
# A captain call is an ordinary backlog task held for the captain
# (bin/fm-captain-hold.sh owns that lifecycle). This script owns one adjunct
# record per held task: the machine-readable card saying what kind of call it
# is and which options the captain may pick. The Bearings board composes the
# same fields per run; this record is what exists between runs, so a channel
# that shows a question outside chat reads the fleet's own options instead of
# inventing them. The invoking agent decides the options; nothing here reads
# hold reasons, reports, or chat to guess them.
#
# Usage:
#   fm-captain-call.sh set <task-id> --type decision|merge|credential \
#     --option <value>=<label> [--option <value>=<label>]... \
#     [--recommend <value>] [--close done|release] [--answerable]
#   fm-captain-call.sh clear <task-id>
#   fm-captain-call.sh show <task-id>
#   fm-captain-call.sh list
#   fm-captain-call.sh enabled
#
# `set` records or replaces the card of a task that is an open captain call in
# this home, and refuses any other task. It takes 1 to 8 options; a value is a
# slug of at most 128 characters, unique on the card, and never the reserved
# `reconcile`; a label is one line of at most 120 UTF-16 units with no control
# characters, stored with its spacing collapsed. `--close` is the close mode an
# answer to this card uses at the keyed-answer intake (default `done`). The
# card is bound to the call's LIFECYCLE identity as
# `fm-captain-hold.sh open --identity` prints it, and a hold that carries no
# hold-set stamp is refused, because it has no identity to bind.
#
# ANSWERABLE IS OFF UNLESS EVERY CONDITION HOLDS. `--answerable` asks for the
# card to be answerable through an option-pick channel outside chat. It is
# refused for a `merge` or `credential` card and for a card whose close mode is
# `release`, because those answers approve a merge, grant a credential, or free
# gated work; `.agents/skills/captain-hold-lifecycle/SKILL.md` owns that policy.
# The stored flag is only a request. Every read derives the published flag
# again from the record itself, so a hand-edited file cannot widen it: the
# published `answerable` is true only when the record asks for it, the type is
# `decision`, the close mode is `done`, the card is current, and this home has
# switched answers on with the one line `on` in `config/captain-call-answers`
# (docs/configuration.md "Captain-call answers"). Absent, unreadable, or any
# other content means off.
#
# A card is CURRENT while the task is still an open captain call whose
# lifecycle identity equals the one the card was bound to. Answering,
# releasing, or re-holding the task makes the card stale without touching this
# record: a stale card is never published and can no longer be answered.
#
# `show` prints one card as JSON with `schema`, `task_id`, and `current` beside
# the published fields `type`, `options[] {value,label}`, optional
# `recommend_value`, `close`, `lifecycle`, and `answerable`. Exit 0 means the
# card exists and is valid, 1 means this home has no card for the task, and 2
# means the record is unsafe or invalid or the call's state could not be
# established.
#
# `list` prints one JSON object mapping each task id that has a current card
# to that card's published fields. bin/fm-fleet-snapshot.sh attaches each entry
# as `captain_call` on the matching captain-held record. A card that is stale,
# invalid, or whose call state cannot be established is left out and named on
# stderr, because a card wrongly published is worse than one withheld.
#
# `clear` removes the card. Nothing else does: a stale card is inert.
#
# `enabled` prints nothing and exits 0 when this home has switched answers on,
# 1 otherwise.
#
# The record is `state/captain-calls/<task-id>.json`, private to this home and
# mode 0600. bin/fm-captain-call-apply.sh is the only consumer that acts on a
# card; its header owns how a pick becomes a keyed answer.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

CALL_DIR="$STATE/captain-calls"
CALL_SCHEMA=fm-captain-call.v1
ANSWERS_SWITCH="$CONFIG/captain-call-answers"
MAX_OPTIONS=8

# One definition of a valid stored card and of what a card publishes, shared by
# every command so a write and a read can never disagree about either.
# shellcheck disable=SC2016  # jq program text, not shell expansion.
CALL_JQ_DEFS='
  def slug: type == "string" and test("\\A[A-Za-z0-9._-]{1,128}\\z");
  def utf16_length: [explode[] | if . > 65535 then 2 else 1 end] | add // 0;
  def collapse_spacing: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
  def label_ok:
    type == "string" and length > 0 and utf16_length <= 120
    and (test("[[:cntrl:]]") | not) and . == collapse_spacing;
  def lifecycle_ok:
    type == "string"
    and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?#[0-9]+\\z");
  def valid_call($schema; $id; $max):
    type == "object"
    and .schema == $schema
    and .task_id == $id
    and (.type == "decision" or .type == "merge" or .type == "credential")
    and (.options | type == "array" and length >= 1 and length <= $max)
    and ([.options[]
          | type == "object" and (keys | sort) == ["label", "value"]
            and (.value | slug) and .value != "reconcile" and (.label | label_ok)] | all)
    and (([.options[].value] | unique | length) == (.options | length))
    and ((has("recommend_value") | not)
         or (.recommend_value as $recommend | [.options[].value] | index($recommend) != null))
    and (.close == "done" or .close == "release")
    and (.lifecycle | lifecycle_ok)
    and (.answerable | type == "boolean")
    and (if .answerable then .type == "decision" and .close == "done" else true end);
  def published($current; $enabled):
    {type, options: [.options[] | {value, label}]}
    + (if has("recommend_value") then {recommend_value} else {} end)
    + {close, lifecycle,
       answerable: (.answerable == true and .type == "decision" and .close == "done"
                    and $current and $enabled)};
'

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-captain-call: %s\n' "$*" >&2
  exit 1
}

validate_task_id() {  # <task-id>
  case "$1" in
    ''|*[!A-Za-z0-9._-]*) fail "task id must be a non-empty privacy-safe slug: $1" ;;
  esac
  [ "${#1}" -le 128 ] || fail "task id must be at most 128 characters: $1"
}

call_path() { printf '%s/%s.json\n' "$CALL_DIR" "$1"; }

# Answers are on in this home only for the exact one-line value `on`.
answers_enabled() {
  local value
  [ -f "$ANSWERS_SWITCH" ] && [ ! -L "$ANSWERS_SWITCH" ] || return 1
  value=$(head -n 1 "$ANSWERS_SWITCH" 2>/dev/null) || return 1
  [ "$value" = on ]
}

enabled_json() {
  if answers_enabled; then printf 'true\n'; else printf 'false\n'; fi
}

# The call's live lifecycle identity. Sets LIVE_IDENTITY and returns the
# predicate's own status: 0 open, 1 not an open captain call, 2 cannot tell.
LIVE_IDENTITY=
live_identity() {  # <task-id>
  local rc=0
  LIVE_IDENTITY=$("$SCRIPT_DIR/fm-captain-hold.sh" open "$1" --identity 2>/dev/null) || rc=$?
  case "$rc" in
    0) return 0 ;;
    1|3) LIVE_IDENTITY=; return 1 ;;
    *) LIVE_IDENTITY=; return 2 ;;
  esac
}

# Read and validate one stored card into CALL_RECORD. Returns 1 when this home
# has no card for the task and 2 when the record is unsafe or invalid.
CALL_RECORD=
read_call() {  # <task-id>
  local id=$1 path
  path=$(call_path "$id")
  CALL_RECORD=
  [ -e "$path" ] || [ -L "$path" ] || return 1
  [ -d "$CALL_DIR" ] && [ ! -L "$CALL_DIR" ] || return 2
  [ -f "$path" ] && [ ! -L "$path" ] || return 2
  CALL_RECORD=$(jq -ce --arg schema "$CALL_SCHEMA" --arg id "$id" --argjson max "$MAX_OPTIONS" \
    "$CALL_JQ_DEFS"'select(valid_call($schema; $id; $max))' "$path" 2>/dev/null) || return 2
  [ -n "$CALL_RECORD" ] || return 2
}

command_set() {
  local id='' type='' recommend='' close='done' answerable=false options='[]' pair value label
  local identity rc record dest tmp count
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  id=$1
  shift
  validate_task_id "$id"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --type) shift; type=${1:-} ;;
      --recommend) shift; recommend=${1:-} ;;
      --close) shift; close=${1:-} ;;
      --answerable) answerable=true ;;
      --option)
        shift
        pair=${1:-}
        case "$pair" in
          *=*) : ;;
          *) fail "--option takes <value>=<label>: $pair" ;;
        esac
        value=${pair%%=*}
        label=${pair#*=}
        options=$(jq -cn --argjson options "$options" --arg value "$value" --arg label "$label" \
          "$CALL_JQ_DEFS"'$options + [{value: $value, label: ($label | collapse_spacing)}]') \
          || fail "cannot read option $value"
        ;;
      *) usage >&2; exit 2 ;;
    esac
    [ "$#" -gt 0 ] || { usage >&2; exit 2; }
    shift
  done
  case "$type" in
    decision|merge|credential) : ;;
    *) fail "--type must be decision, merge, or credential" ;;
  esac
  case "$close" in
    done|release) : ;;
    *) fail "--close must be done or release" ;;
  esac
  count=$(printf '%s' "$options" | jq 'length')
  [ "$count" -ge 1 ] || fail "at least one --option is required: a card with no listed options records nothing a captain can pick"
  [ "$count" -le "$MAX_OPTIONS" ] || fail "a card lists at most $MAX_OPTIONS options"
  if [ "$answerable" = true ]; then
    [ "$type" = decision ] \
      || fail "a $type card can never be marked answerable: merge and credential approvals stay in chat"
    [ "$close" = 'done' ] \
      || fail "a card whose close mode is release can never be marked answerable: its answer frees gated work, so it stays in chat"
  fi

  rc=0
  live_identity "$id" || rc=$?
  case "$rc" in
    0) : ;;
    1) fail "task $id is not an open captain call in this home; hold it through bin/fm-captain-hold.sh hold first" ;;
    *) fail "cannot establish whether task $id is an open captain call" ;;
  esac
  identity=$LIVE_IDENTITY
  case "$identity" in
    '#'*|'') fail "captain call $id carries no hold-set stamp, so it has no lifecycle identity to bind a card to; re-hold it through bin/fm-captain-hold.sh hold" ;;
  esac

  record=$(jq -cn --arg schema "$CALL_SCHEMA" --arg id "$id" --arg type "$type" \
    --argjson options "$options" --arg recommend "$recommend" --arg close "$close" \
    --arg lifecycle "$identity" --argjson answerable "$answerable" \
    --arg recorded "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    {schema: $schema, task_id: $id, type: $type, options: $options}
    + (if $recommend == "" then {} else {recommend_value: $recommend} end)
    + {close: $close, lifecycle: $lifecycle, answerable: $answerable, recorded: $recorded}') \
    || fail "cannot compose the card for $id"
  printf '%s' "$record" | jq -e --arg schema "$CALL_SCHEMA" --arg id "$id" --argjson max "$MAX_OPTIONS" \
    "$CALL_JQ_DEFS"'valid_call($schema; $id; $max)' >/dev/null 2>&1 \
    || fail "the card for $id is not valid: each option needs a unique slug value that is not 'reconcile' and a one-line label of at most 120 UTF-16 units, and --recommend must name a listed value"

  (umask 077; mkdir -p "$CALL_DIR") || fail "cannot create $CALL_DIR"
  [ -d "$CALL_DIR" ] && [ ! -L "$CALL_DIR" ] || fail "captain call dir is unsafe: $CALL_DIR"
  dest=$(call_path "$id")
  [ ! -L "$dest" ] || fail "captain call record is unsafe: $dest"
  tmp=$(umask 077; mktemp "$CALL_DIR/.call.XXXXXX") || fail "cannot stage the card for $id"
  if ! { printf '%s\n' "$record" > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    fail "cannot record the card for $id"
  fi
  printf 'recorded: %s type=%s options=%s close=%s answerable=%s\n' \
    "$id" "$type" "$count" "$close" "$answerable"
  if [ "$answerable" = true ] && ! answers_enabled; then
    printf 'note: answers are switched off in this home, so %s publishes as not answerable until config/captain-call-answers reads on\n' "$id"
  fi
}

command_clear() {
  local id=${1:-} path
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_task_id "$id"
  path=$(call_path "$id")
  if [ -d "$CALL_DIR" ] && [ ! -L "$CALL_DIR" ]; then
    rm -f -- "$path" || fail "cannot remove the card for $id"
  fi
  printf 'cleared: %s\n' "$id"
}

command_show() {
  local id=${1:-} rc=0 current=false
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_task_id "$id"
  read_call "$id" || rc=$?
  case "$rc" in
    0) : ;;
    1) exit 1 ;;
    *) printf 'fm-captain-call: the card for %s is unsafe or invalid\n' "$id" >&2; exit 2 ;;
  esac
  rc=0
  live_identity "$id" || rc=$?
  case "$rc" in
    0) [ "$LIVE_IDENTITY" != "$(printf '%s' "$CALL_RECORD" | jq -r '.lifecycle')" ] || current=true ;;
    1) : ;;
    *) printf 'fm-captain-call: cannot establish whether task %s is an open captain call\n' "$id" >&2; exit 2 ;;
  esac
  printf '%s' "$CALL_RECORD" | jq -c --arg schema "$CALL_SCHEMA" --arg id "$id" \
    --argjson current "$current" --argjson enabled "$(enabled_json)" \
    "$CALL_JQ_DEFS"'{schema: $schema, task_id: $id, current: $current} + published($current; $enabled)'
}

command_list() {
  local out='{}' path id rc enabled
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  if [ ! -e "$CALL_DIR" ] && [ ! -L "$CALL_DIR" ]; then
    printf '{}\n'
    return 0
  fi
  [ -d "$CALL_DIR" ] && [ ! -L "$CALL_DIR" ] || fail "captain call dir is unsafe: $CALL_DIR"
  enabled=$(enabled_json)
  for path in "$CALL_DIR"/*.json; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    id=$(basename "$path" .json)
    case "$id" in
      ''|*[!A-Za-z0-9._-]*) printf 'fm-captain-call: skipped an unrecognized record name\n' >&2; continue ;;
    esac
    rc=0
    read_call "$id" || rc=$?
    if [ "$rc" -ne 0 ]; then
      printf 'fm-captain-call: skipped %s: the card is unsafe or invalid\n' "$id" >&2
      continue
    fi
    rc=0
    live_identity "$id" || rc=$?
    case "$rc" in
      0) : ;;
      1) printf 'fm-captain-call: skipped %s: no longer an open captain call\n' "$id" >&2; continue ;;
      *) printf 'fm-captain-call: skipped %s: its call state could not be established\n' "$id" >&2; continue ;;
    esac
    if [ "$LIVE_IDENTITY" != "$(printf '%s' "$CALL_RECORD" | jq -r '.lifecycle')" ]; then
      printf 'fm-captain-call: skipped %s: the card belongs to an earlier lifecycle of this call\n' "$id" >&2
      continue
    fi
    out=$(jq -cn --argjson out "$out" --argjson record "$CALL_RECORD" --arg id "$id" \
      --argjson enabled "$enabled" \
      "$CALL_JQ_DEFS"'$out + {($id): ($record | published(true; $enabled))}') \
      || fail "cannot project the card for $id"
  done
  printf '%s\n' "$out"
}

command -v jq >/dev/null 2>&1 || fail "jq is required"

case "${1:-}" in
  set) shift; command_set "$@" ;;
  clear) shift; command_clear "$@" ;;
  show) shift; command_show "$@" ;;
  list) shift; command_list "$@" ;;
  enabled) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; answers_enabled ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
