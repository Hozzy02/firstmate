#!/usr/bin/env bash
# End-to-end lab for captain-call option cards (bin/fm-captain-call.sh), their
# projection into the fleet snapshot, and the option-pick applier
# (bin/fm-captain-call-apply.sh). Every home here is a disposable fixture with
# made-up tasks: nothing reads or writes a running home's holds, backlog, or
# state.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-captain-call)
# Disposable homes must sit outside the code root the secondmate-home validator
# sees, even when TMPDIR is inside an isolated source worktree.
FIXTURE_ROOT="$TMP_ROOT/fixture-root"
mkdir -p "$FIXTURE_ROOT"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
fm_fake_exit0 "$FAKEBIN" tmux treehouse no-mistakes gh gh-axi

HANDLE=0123456789abcdef0123456789abcdef
VERSION=fedcba9876543210fedcba9876543210
OTHER_VERSION=00000000000000000000000000000000
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
SERIAL=0

make_home() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  printf '%s\n' "$home"
}

make_mate() {  # <parent-home> <id>
  local parent=$1 id=$2 mate
  mate=$(make_home "$(basename "$parent")-$id-home")
  mkdir -p "$mate/bin"
  printf '# Firstmate fixture\n' > "$mate/AGENTS.md"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf -- '- %s - fixture domain (home: %s; scope: fixture; projects: sample; added 2026-07-13)\n' \
    "$id" "$mate" >> "$parent/data/secondmates.md"
  printf '%s\n' "$mate"
}

# Run a fleet command against one fixture home, the way a session in that home
# would: its own directory overrides set, and no other home's.
lab() {  # <home> <command> [args...]
  local home=$1
  shift
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$FIXTURE_ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$@"
}

hold() { local home=$1; shift; lab "$home" "$ROOT/bin/fm-captain-hold.sh" "$@"; }
call() { local home=$1; shift; lab "$home" "$ROOT/bin/fm-captain-call.sh" "$@"; }
apply() { local home=$1; shift; lab "$home" "$ROOT/bin/fm-captain-call-apply.sh" "$@"; }

switch_on() { printf 'on\n' > "$1/config/captain-call-answers"; }

held_task() {  # <home> <task-id>; prints its lifecycle identity
  hold "$1" hold "$2" --title "Made-up call $2" --reason "Pick route A or route B" \
    --repo sample >/dev/null || fail "fixture hold failed for $2"
  hold "$1" open "$2" --identity
}

route_card() {  # <home> <task-id> [extra set args...]
  local home=$1 id=$2
  shift 2
  call "$home" set "$id" --type decision --option "a=A: north route" \
    --option "b=B: south route" --recommend a "$@"
}

publish() {  # <file> <handle> <owner> <task-id> <lifecycle> <version>
  (umask 077; jq -n --arg handle "$2" --arg owner "$3" --arg task "$4" --arg lifecycle "$5" \
    --arg version "$6" '{schema: "fm-captain-call-published.v1",
      cards: {($handle): {owner: $owner, task_id: $task, lifecycle: $lifecycle, version: $version}}}' \
    > "$1")
}

answer_doc() {  # <file> <answer-id> <handle> <version> <option> <label> <at>
  jq -n --arg id "$2" --arg handle "$3" --arg version "$4" --arg option "$5" --arg label "$6" \
    --arg at "$7" '[{answer_id: $id, handle: $handle, version: $version, option: $option,
      label: $label, at: $at}]' > "$1"
}

# Sets ANSWER_ID. Called directly rather than in a command substitution, so
# the counter advances in this shell and no two picks share an id.
ANSWER_ID=
next_answer_id() {
  SERIAL=$((SERIAL + 1))
  ANSWER_ID=$(printf 'lab-answer-%04d' "$SERIAL")
}

# One pick of option b for a published card, applied in <home>. Prints the
# result line; the applier's own exit status is returned.
pick() {  # <home> <answer-id> <published-file> [option] [label] [version] [at] [handle]
  local home=$1 id=$2 published=$3 file
  file="$TMP_ROOT/answers-$id.json"
  answer_doc "$file" "$id" "${8:-$HANDLE}" "${6:-$VERSION}" "${4:-b}" "${5:-B: south route}" "${7:-$NOW}"
  apply "$home" apply --answers "$file" --published "$published" --source "lab dash"
}

assert_result() {  # <result-line> <result> <code> <label>
  printf '%s' "$1" | jq -e --arg result "$2" --arg code "$3" \
    '.result == $result and .code == $code' >/dev/null 2>&1 \
    || fail "$4: expected $2/$3, got: $1"
}

assert_still_held() {  # <home> <task-id> <label>
  hold "$1" open "$2" >/dev/null 2>&1 || fail "$3: $2 is no longer an open captain call"
}

# A fixture home whose task `route` is held, carded answerable, published under
# HANDLE, and switched on. Sets LAB_HOME, LAB_LIFECYCLE, and LAB_PUBLISHED.
ready_lab() {  # <name>
  LAB_HOME=$(make_home "$1")
  switch_on "$LAB_HOME"
  LAB_LIFECYCLE=$(held_task "$LAB_HOME" route)
  route_card "$LAB_HOME" route --answerable >/dev/null || fail "fixture card failed"
  LAB_PUBLISHED="$TMP_ROOT/$1-published.json"
  publish "$LAB_PUBLISHED" "$HANDLE" main route "$LAB_LIFECYCLE" "$VERSION"
}

# --- F1: the durable card ---------------------------------------------------

test_card_requires_an_open_captain_call() {
  local home out rc=0
  home=$(make_home card-needs-hold)
  out=$(route_card "$home" unheld 2>&1) || rc=$?
  expect_code 1 "$rc" "a card for a task that is not held"
  assert_contains "$out" "not an open captain call" "the refusal names the missing hold"
  rc=0
  call "$home" show unheld >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "show for a task with no card"
  assert_equals '{}' "$(call "$home" list 2>/dev/null)" "a home with no cards lists nothing"
  pass "a card can only be recorded for an open captain call"
}

test_card_defaults_to_not_answerable_and_publishes_its_fields() {
  local home lifecycle shown
  home=$(make_home card-default)
  switch_on "$home"
  lifecycle=$(held_task "$home" route)
  call "$home" set route --type decision --option "a=A:   north   route" --option "b=B: south route" \
    --recommend a >/dev/null || fail "recording a plain decision card failed"
  shown=$(call "$home" show route) || fail "show failed for a recorded card"
  printf '%s' "$shown" | jq -e --arg lifecycle "$lifecycle" '
    .task_id == "route" and .current == true and .type == "decision"
    and .options == [{value: "a", label: "A: north route"}, {value: "b", label: "B: south route"}]
    and .recommend_value == "a" and .close == "done" and .lifecycle == $lifecycle
    and .answerable == false' >/dev/null \
    || fail "a card recorded without --answerable must publish its fields and stay not answerable: $shown"
  call "$home" list | jq -e '.route.answerable == false and (.route | has("task_id") | not)' >/dev/null \
    || fail "list must publish the card as not answerable"
  [ "$(/bin/ls -l "$home/state/captain-calls/route.json" | cut -c1-10)" = "-rw-------" ] \
    || fail "the card record must be private to its owner"
  call "$home" clear route >/dev/null || fail "clear failed"
  assert_equals '{}' "$(call "$home" list 2>/dev/null)" "a cleared card is no longer published"
  pass "a card defaults to not answerable and publishes exactly its recorded fields"
}

test_merge_credential_and_release_cards_are_never_answerable() {
  local home lifecycle out rc type
  home=$(make_home card-never)
  switch_on "$home"
  lifecycle=$(held_task "$home" gate)
  for type in merge credential; do
    rc=0
    out=$(call "$home" set gate --type "$type" --option "yes=Approve" --answerable 2>&1) || rc=$?
    expect_code 1 "$rc" "marking a $type card answerable"
    assert_contains "$out" "can never be marked answerable" "the $type refusal states the rule"
  done
  rc=0
  out=$(call "$home" set gate --type decision --close release --option "yes=Go ahead" --answerable 2>&1) || rc=$?
  expect_code 1 "$rc" "marking a release card answerable"
  assert_contains "$out" "frees gated work" "the release refusal states why"
  assert_absent "$home/state/captain-calls/gate.json" "a refused card must record nothing"

  # A merge card may exist; it is published as not answerable.
  call "$home" set gate --type merge --close release --option "yes=Approve" >/dev/null \
    || fail "a merge card that does not ask to be answerable must be recordable"
  call "$home" list | jq -e '.gate.type == "merge" and .gate.answerable == false' >/dev/null \
    || fail "a merge card must publish as not answerable"

  # A record edited by hand to claim otherwise is not a valid card at all.
  for type in merge credential; do
    jq -n --arg type "$type" --arg lifecycle "$lifecycle" '{schema: "fm-captain-call.v1", task_id: "gate",
      type: $type, options: [{value: "yes", label: "Approve"}], close: "done",
      lifecycle: $lifecycle, answerable: true}' > "$home/state/captain-calls/gate.json"
    assert_equals '{}' "$(call "$home" list 2>/dev/null)" "a hand-edited answerable $type card is not published"
    rc=0
    call "$home" show gate >/dev/null 2>&1 || rc=$?
    expect_code 2 "$rc" "show for a hand-edited answerable $type card"
  done
  jq -n --arg lifecycle "$lifecycle" '{schema: "fm-captain-call.v1", task_id: "gate", type: "decision",
    options: [{value: "yes", label: "Go ahead"}], close: "release", lifecycle: $lifecycle,
    answerable: true}' > "$home/state/captain-calls/gate.json"
  assert_equals '{}' "$(call "$home" list 2>/dev/null)" "a hand-edited answerable release card is not published"
  pass "merge, credential, and release cards can never be marked answerable"
}

test_unknown_type_or_options_are_refused() {
  local home rc
  home=$(make_home card-unknown)
  held_task "$home" route >/dev/null
  refused() {  # <label> <set args...>
    local label=$1
    shift
    rc=0
    call "$home" set route "$@" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "$label must be refused"
    assert_absent "$home/state/captain-calls/route.json" "$label must record nothing"
  }
  refused "a card with no type" --option "a=A" --answerable
  refused "a card with an unknown type" --type question --option "a=A" --answerable
  refused "a card with no options" --type decision --answerable
  refused "an option with no label" --type decision --option "a="
  refused "an option with no value" --type decision --option "=A"
  refused "an option value that is not a slug" --type decision --option "a b=A"
  refused "the reserved reconcile value" --type decision --option "reconcile=Re-check"
  refused "a duplicated option value" --type decision --option "a=A" --option "a=Again"
  refused "a label with a control character" --type decision --option "a=A$(printf '\001')B"
  refused "a label over the length bound" --type decision \
    --option "a=$(printf '%0121d' 0)"
  refused "a recommendation that is not listed" --type decision --option "a=A" --recommend z
  refused "more options than a card may list" --type decision --option "1=1" --option "2=2" \
    --option "3=3" --option "4=4" --option "5=5" --option "6=6" --option "7=7" --option "8=8" \
    --option "9=9"
  refused "an unknown close mode" --type decision --option "a=A" --close later
  pass "a card whose type or options are unknown is refused"
}

test_answers_switch_gates_the_published_flag() {
  local home out value
  home=$(make_home card-switch)
  held_task "$home" route >/dev/null
  out=$(route_card "$home" route --answerable) || fail "recording an answerable card failed"
  assert_contains "$out" "answers are switched off" "recording names the switched-off home"
  call "$home" list | jq -e '.route.answerable == false' >/dev/null \
    || fail "a home with no switch must publish every card as not answerable"
  for value in off yes ON 1 ''; do
    printf '%s\n' "$value" > "$home/config/captain-call-answers"
    call "$home" list | jq -e '.route.answerable == false' >/dev/null \
      || fail "switch content '$value' must not turn answers on"
    ! call "$home" enabled || fail "switch content '$value' must not read as enabled"
  done
  switch_on "$home"
  call "$home" enabled || fail "the exact value on must read as enabled"
  call "$home" list | jq -e '.route.answerable == true' >/dev/null \
    || fail "a switched-on home must publish an answerable decision card as answerable"
  pass "answers stay off in a home until its switch reads exactly on"
}

test_card_goes_stale_when_the_call_is_released_and_reheld() {
  local home first second
  home=$(make_home card-stale)
  switch_on "$home"
  first=$(held_task "$home" route)
  route_card "$home" route --answerable >/dev/null || fail "fixture card failed"
  printf 'go ahead\n' > "$TMP_ROOT/card-stale-decision"
  hold "$home" answer route --decision-file "$TMP_ROOT/card-stale-decision" --release >/dev/null \
    || fail "fixture release failed"
  assert_equals '{}' "$(call "$home" list 2>/dev/null)" "a released call's card is not published"
  second=$(held_task "$home" route)
  assert_not_equals "$first" "$second" "a re-held call must carry a new lifecycle identity"
  assert_equals '{}' "$(call "$home" list 2>/dev/null)" "the earlier lifecycle's card is not published for the new call"
  call "$home" show route | jq -e '.current == false and .answerable == false' >/dev/null \
    || fail "show must report the earlier lifecycle's card as stale and not answerable"
  route_card "$home" route --answerable >/dev/null || fail "re-recording the card failed"
  call "$home" list | jq -e --arg lifecycle "$second" '.route.lifecycle == $lifecycle and .route.answerable' >/dev/null \
    || fail "a card recorded for the new lifecycle must be published"
  pass "a card is bound to one lifecycle of its call and goes stale with it"
}

test_snapshot_carries_cards_for_main_and_secondmate_homes() {
  local home mate main_lifecycle mate_lifecycle snapshot summary
  home=$(make_home snapshot-main)
  : > "$home/data/secondmates.md"
  mate=$(make_mate "$home" mate)
  switch_on "$home"
  switch_on "$mate"
  main_lifecycle=$(held_task "$home" route)
  route_card "$home" route --answerable >/dev/null || fail "main card failed"
  hold "$home" hold plain --title "Made-up call with no card" --reason "Pick one" --repo sample >/dev/null
  mate_lifecycle=$(held_task "$mate" mate-route)
  route_card "$mate" mate-route --answerable >/dev/null || fail "mate card failed"

  summary=$(lab "$mate" "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary) \
    || fail "the secondmate home summary failed"
  printf '%s' "$summary" | jq -e --arg lifecycle "$mate_lifecycle" '
    [.decisions_open[] | select(.id == "mate-route")] | length == 1
    and .[0].captain_call == {type: "decision",
      options: [{value: "a", label: "A: north route"}, {value: "b", label: "B: south route"}],
      recommend_value: "a", close: "done", lifecycle: $lifecycle, answerable: true}' >/dev/null \
    || fail "a secondmate home must supply its card on the open decision: $summary"

  lab "$mate" "$ROOT/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1 \
    || fail "publishing the secondmate ledger failed"
  snapshot=$(lab "$home" "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "the fleet snapshot failed"
  printf '%s' "$snapshot" | jq -e --arg lifecycle "$main_lifecycle" '
    ([.backlog.records[] | select(.id == "route")][0].captain_call
      | .type == "decision" and .answerable == true and .lifecycle == $lifecycle
        and (.options | length) == 2)
    and ([.backlog.records[] | select(.id == "plain")][0] | has("captain_call") | not)' >/dev/null \
    || fail "the main backlog row must carry its card and a cardless row none: $snapshot"
  printf '%s' "$snapshot" | jq -e --arg lifecycle "$mate_lifecycle" '
    [.secondmate_current.records[] | select(.id == "mate")][0].decisions_open
    | [.[] | select(.id == "mate-route")][0].captain_call
    | .answerable == true and .lifecycle == $lifecycle and .close == "done"' >/dev/null \
    || fail "the parent snapshot must carry the secondmate card: $snapshot"

  rm -f "$home/config/captain-call-answers"
  lab "$home" "$ROOT/bin/fm-fleet-snapshot.sh" --json \
    | jq -e '[.backlog.records[] | select(.id == "route")][0].captain_call.answerable == false' >/dev/null \
    || fail "a switched-off home must publish its card as not answerable in the snapshot"
  pass "the snapshot carries each current card in the main home and in a secondmate home"
}

# --- F2 and F3: the applier and its results ----------------------------------

test_applied_answer_records_local_words_and_a_result() {
  local line backlog results
  ready_lab apply-ok
  line=$(pick "$LAB_HOME" lab-applied-01 "$LAB_PUBLISHED") || fail "applying a valid pick failed"
  assert_result "$line" applied ok "a valid pick"
  printf '%s' "$line" | jq -e '.answer_id == "lab-applied-01" and (.at | test("^[0-9-]+T[0-9:]+Z$"))
    and (keys | sort) == ["answer_id", "at", "code", "result"]' >/dev/null \
    || fail "a result carries exactly the answer id, result, code, and time: $line"
  ! hold "$LAB_HOME" open route >/dev/null 2>&1 || fail "an applied pick must close the call"
  backlog=$(cat "$LAB_HOME/data/backlog.md")
  assert_contains "$backlog" "Captain answered this call through lab dash lab-applied-01." \
    "the durable decision names the channel and the answer id"
  assert_contains "$backlog" "Answer: b" "the durable decision records the card's own option value"
  assert_contains "$backlog" "Answer as shown to the captain: B: south route" \
    "the durable decision records the card's own label"
  assert_contains "$backlog" "Resolution mode: answered" "the card's declared close mode closes the call"
  results=$(apply "$LAB_HOME" results) || fail "results failed"
  printf '%s' "$results" | jq -e 'length == 1 and .[0].answer_id == "lab-applied-01"
    and .[0].result == "applied" and .[0].code == "ok" and (.[0].at | type) == "string"' >/dev/null \
    || fail "the results record must list the applied answer: $results"
  [ "$(/bin/ls -l "$LAB_HOME/state/captain-call-answers/lab-applied-01.json" | cut -c1-10)" = "-rw-------" ] \
    || fail "a result record must be private to its owner"
  pass "an applied pick records the fleet's own words and a readable result"
}

test_replayed_answer_is_answered_from_the_record() {
  local first again other before
  ready_lab replay
  first=$(pick "$LAB_HOME" lab-replay-01 "$LAB_PUBLISHED") || fail "the first delivery failed"
  assert_result "$first" applied ok "the first delivery"
  before=$(cat "$LAB_HOME/data/backlog.md")
  again=$(pick "$LAB_HOME" lab-replay-01 "$LAB_PUBLISHED") || fail "the replay failed"
  assert_equals "$first" "$again" "a replayed answer id returns its recorded result unchanged"
  # The same id carrying a different pick is still answered from the record.
  again=$(pick "$LAB_HOME" lab-replay-01 "$LAB_PUBLISHED" a "A: north route") || fail "the altered replay failed"
  assert_equals "$first" "$again" "a replayed answer id cannot carry a different pick"
  assert_equals "$before" "$(cat "$LAB_HOME/data/backlog.md")" "a replay must not touch the backlog"
  other=$(pick "$LAB_HOME" lab-replay-02 "$LAB_PUBLISHED" a "A: north route") || fail "the second answer failed"
  assert_result "$other" superseded already-answered "a second answer for an answered call"
  assert_equals "$before" "$(cat "$LAB_HOME/data/backlog.md")" "a superseded answer must not touch the backlog"
  apply "$LAB_HOME" results | jq -e 'map(.answer_id) == ["lab-replay-01", "lab-replay-02"]' >/dev/null \
    || fail "results must list each answer id once, oldest first"
  pass "a replayed answer is answered from its record and a later answer is superseded"
}

test_refusals_fail_closed_with_a_code() {
  local line id published before
  ready_lab refusals
  before=$(cat "$LAB_HOME/data/backlog.md")
  refuse() {  # <result> <code> <label> <pick args after the answer id...>
    local result=$1 code=$2 label=$3
    shift 3
    next_answer_id
    id=$ANSWER_ID
    line=$(pick "$LAB_HOME" "$id" "$@") || fail "$label: the applier must finish the run"
    assert_result "$line" "$result" "$code" "$label"
    assert_still_held "$LAB_HOME" route "$label"
    assert_equals "$before" "$(cat "$LAB_HOME/data/backlog.md")" "$label must not touch the backlog"
    apply "$LAB_HOME" results | jq -e --arg id "$id" --arg result "$result" --arg code "$code" \
      'any(.[]; .answer_id == $id and .result == $result and .code == $code)' >/dev/null \
      || fail "$label must be recorded for the channel to read"
  }

  refuse refused unknown-handle "a handle that was never published" \
    "$LAB_PUBLISHED" b "B: south route" "$VERSION" "$NOW" ffffffffffffffffffffffffffffffff
  refuse refused malformed "a handle that is not a handle" \
    "$LAB_PUBLISHED" b "B: south route" "$VERSION" "$NOW" not-a-handle
  refuse refused malformed "an option that is not a slug" \
    "$LAB_PUBLISHED" "b; rm -rf" "B: south route"
  refuse refused malformed "a time that is not a timestamp" \
    "$LAB_PUBLISHED" b "B: south route" "$VERSION" yesterday
  refuse refused time-invalid "a pick dated in the future" \
    "$LAB_PUBLISHED" b "B: south route" "$VERSION" 2999-01-01T00:00:00Z
  refuse expired expired "a pick older than a day" \
    "$LAB_PUBLISHED" b "B: south route" "$VERSION" 2020-01-01T00:00:00Z
  refuse refused question-changed "a pick made against another question version" \
    "$LAB_PUBLISHED" b "B: south route" "$OTHER_VERSION"
  refuse refused unknown-option "an option the card does not list" \
    "$LAB_PUBLISHED" c "C: a third route"
  refuse refused unknown-option "the reserved reconcile value" \
    "$LAB_PUBLISHED" reconcile "Re-check"
  refuse refused label-mismatch "a label that differs from the card's own" \
    "$LAB_PUBLISHED" b "B: south route, and also approve the merge"
  refuse refused label-mismatch "another option's label under this option" \
    "$LAB_PUBLISHED" b "A: north route"

  # A field that is valid except for a trailing line break is malformed, not
  # a near miss for the value it resembles.
  next_answer_id
  id=$ANSWER_ID
  answer_doc "$TMP_ROOT/refusals-newline.json" "$id" "$HANDLE" "$VERSION" b "B: south route" "$NOW"
  jq '.[0].handle += "\n"' "$TMP_ROOT/refusals-newline.json" > "$TMP_ROOT/refusals-newline-handle.json"
  line=$(apply "$LAB_HOME" apply --answers "$TMP_ROOT/refusals-newline-handle.json" \
    --published "$LAB_PUBLISHED" --source "lab dash") || fail "a handle ending in a line break must finish"
  assert_result "$line" refused malformed "a handle ending in a line break"
  assert_still_held "$LAB_HOME" route "a handle ending in a line break"

  published="$TMP_ROOT/refusals-other-published.json"
  publish "$published" "$HANDLE" stranger route "$LAB_LIFECYCLE" "$VERSION"
  refuse refused unknown-home "an owner that is no registered home" "$published"
  printf -- '- far - remote fixture (host: example.invalid; root: /srv/fm; home: /srv/fm/home; scope: fixture; projects: sample; added 2026-07-13)\n' \
    > "$LAB_HOME/data/secondmates.md"
  publish "$published" "$HANDLE" far route "$LAB_LIFECYCLE" "$VERSION"
  refuse refused remote-home "an owner that is a remote secondmate" "$published"
  publish "$published" "$HANDLE" main absent-task "$LAB_LIFECYCLE" "$VERSION"
  next_answer_id
  id=$ANSWER_ID
  line=$(pick "$LAB_HOME" "$id" "$published") || fail "a pick for an absent task must finish"
  assert_result "$line" superseded already-answered "a pick for a task this home does not hold"
  assert_equals "$before" "$(cat "$LAB_HOME/data/backlog.md")" "a pick for an absent task must not touch the backlog"

  # A call that is held but has no card, or whose card is not answerable.
  LAB_LIFECYCLE=$(held_task "$LAB_HOME" bare)
  before=$(cat "$LAB_HOME/data/backlog.md")
  publish "$published" "$HANDLE" main bare "$LAB_LIFECYCLE" "$VERSION"
  next_answer_id
  id=$ANSWER_ID
  line=$(pick "$LAB_HOME" "$id" "$published") || fail "a pick for a cardless call must finish"
  assert_result "$line" refused no-card "a pick for a call with no card"
  assert_still_held "$LAB_HOME" bare "a pick for a call with no card"
  route_card "$LAB_HOME" bare >/dev/null || fail "fixture card failed"
  next_answer_id
  id=$ANSWER_ID
  line=$(pick "$LAB_HOME" "$id" "$published") || fail "a pick for a chat-only card must finish"
  assert_result "$line" refused not-answerable "a pick for a card not marked answerable"
  call "$LAB_HOME" set bare --type merge --close release --option "b=B: south route" >/dev/null \
    || fail "fixture merge card failed"
  next_answer_id
  id=$ANSWER_ID
  line=$(pick "$LAB_HOME" "$id" "$published") || fail "a pick for a merge card must finish"
  assert_result "$line" refused not-answerable "a pick for a merge card"
  assert_still_held "$LAB_HOME" bare "a pick for a merge card"
  assert_equals "$before" "$(cat "$LAB_HOME/data/backlog.md")" "a refused pick must not touch the backlog"

  # The whole home switched off refuses everything, even a valid pick.
  rm -f "$LAB_HOME/config/captain-call-answers"
  publish "$published" "$HANDLE" main route "$(hold "$LAB_HOME" open route --identity)" "$VERSION"
  next_answer_id
  id=$ANSWER_ID
  line=$(pick "$LAB_HOME" "$id" "$published") || fail "a pick in a switched-off home must finish"
  assert_result "$line" refused answers-off "a valid pick in a switched-off home"
  assert_still_held "$LAB_HOME" route "a valid pick in a switched-off home"
  pass "every refusal fails closed with its code and leaves the call untouched"
}

test_stale_identity_never_lands_on_a_later_question() {
  local line second
  ready_lab stale-identity
  printf 'go ahead\n' > "$TMP_ROOT/stale-identity-decision"
  hold "$LAB_HOME" answer route --decision-file "$TMP_ROOT/stale-identity-decision" --release >/dev/null \
    || fail "fixture release failed"
  second=$(held_task "$LAB_HOME" route)
  # The task is held again as a new question. The old card and the old
  # publication both name the earlier lifecycle.
  line=$(pick "$LAB_HOME" lab-stale-0001 "$LAB_PUBLISHED") || fail "the stale pick must finish"
  assert_result "$line" refused lifecycle-changed "a pick published against an earlier hold"
  assert_still_held "$LAB_HOME" route "a pick published against an earlier hold"
  # A fresh publication cannot make the earlier lifecycle's card answerable.
  publish "$LAB_PUBLISHED" "$HANDLE" main route "$second" "$VERSION"
  line=$(pick "$LAB_HOME" lab-stale-0002 "$LAB_PUBLISHED") || fail "the stale-card pick must finish"
  assert_result "$line" refused not-answerable "a pick against a card from an earlier hold"
  # A fresh card cannot make the earlier publication answerable.
  route_card "$LAB_HOME" route --answerable >/dev/null || fail "re-recording the card failed"
  publish "$LAB_PUBLISHED" "$HANDLE" main route "$LAB_LIFECYCLE" "$VERSION"
  line=$(pick "$LAB_HOME" lab-stale-0003 "$LAB_PUBLISHED") || fail "the stale-publication pick must finish"
  assert_result "$line" refused lifecycle-changed "a pick whose publication names an earlier hold"
  assert_still_held "$LAB_HOME" route "a pick whose publication names an earlier hold"
  assert_no_grep "lab dash" "$LAB_HOME/data/backlog.md" "no stale pick may reach the durable record"
  # Only a publication, a card, and a live call that all agree are applied.
  publish "$LAB_PUBLISHED" "$HANDLE" main route "$second" "$VERSION"
  line=$(pick "$LAB_HOME" lab-stale-0004 "$LAB_PUBLISHED") || fail "the current pick failed"
  assert_result "$line" applied ok "a pick whose publication, card, and call agree"
  pass "a pick bound to an earlier lifecycle can never land on a later question"
}

test_expiry_boundary_is_one_day() {
  local file line
  ready_lab expiry
  file="$TMP_ROOT/expiry-answers.json"
  answer_doc "$file" lab-expiry-0001 "$HANDLE" "$VERSION" b "B: south route" 2026-07-13T12:00:00Z
  line=$(FM_CAPTAIN_CALL_NOW=2026-07-14T12:00:00Z apply "$LAB_HOME" apply --answers "$file" \
    --published "$LAB_PUBLISHED" --source "lab dash") || fail "the day-old pick must finish"
  assert_result "$line" expired expired "a pick exactly a day old"
  assert_still_held "$LAB_HOME" route "a pick exactly a day old"
  answer_doc "$file" lab-expiry-0002 "$HANDLE" "$VERSION" b "B: south route" 2026-07-14T12:05:01Z
  line=$(FM_CAPTAIN_CALL_NOW=2026-07-14T12:00:00Z apply "$LAB_HOME" apply --answers "$file" \
    --published "$LAB_PUBLISHED" --source "lab dash") || fail "the early pick must finish"
  assert_result "$line" refused time-invalid "a pick dated beyond the allowed clock difference"
  answer_doc "$file" lab-expiry-0003 "$HANDLE" "$VERSION" b "B: south route" 2026-07-13T12:00:01Z
  line=$(FM_CAPTAIN_CALL_NOW=2026-07-14T12:00:00Z apply "$LAB_HOME" apply --answers "$file" \
    --published "$LAB_PUBLISHED" --source "lab dash") || fail "the in-window pick failed"
  assert_result "$line" applied ok "a pick one second inside the window"
  pass "a pick is applied only while it is under a day old"
}

test_secondmate_answer_is_applied_in_the_owning_home() {
  local home mate lifecycle published line main_before
  home=$(make_home mate-parent)
  : > "$home/data/secondmates.md"
  mate=$(make_mate "$home" mate)
  switch_on "$home"
  held_task "$home" route >/dev/null
  route_card "$home" route --answerable >/dev/null || fail "main card failed"
  lifecycle=$(held_task "$mate" route)
  route_card "$mate" route --answerable >/dev/null || fail "mate card failed"
  published="$TMP_ROOT/mate-published.json"
  publish "$published" "$HANDLE" mate route "$lifecycle" "$VERSION"
  main_before=$(cat "$home/data/backlog.md")

  # The invoking home's own switch gates every pick, whoever owns the call.
  switch_on "$mate"
  rm -f "$home/config/captain-call-answers"
  line=$(pick "$home" lab-mate-00000 "$published") || fail "the switched-off-invoker pick must finish"
  assert_result "$line" refused answers-off "a pick applied from a home that has not switched answers on"
  assert_still_held "$mate" route "a pick applied from a switched-off home"
  switch_on "$home"
  rm -f "$mate/config/captain-call-answers"

  line=$(pick "$home" lab-mate-00001 "$published") || fail "the switched-off-mate pick must finish"
  assert_result "$line" refused answers-off "a pick for a secondmate home that has not switched answers on"
  assert_still_held "$mate" route "a pick for a switched-off secondmate home"

  switch_on "$mate"
  line=$(pick "$home" lab-mate-00002 "$published") || fail "the secondmate pick failed"
  assert_result "$line" applied ok "a pick for a secondmate-owned call"
  ! hold "$mate" open route >/dev/null 2>&1 || fail "the secondmate's call must be closed in its own home"
  assert_grep "Captain answered this call through lab dash lab-mate-00002." "$mate/data/backlog.md" \
    "the decision must be recorded in the owning home's backlog"
  assert_equals "$main_before" "$(cat "$home/data/backlog.md")" \
    "the same task id in the invoking home must be untouched"
  assert_still_held "$home" route "the invoking home's own call with the same task id"
  assert_absent "$mate/state/captain-call-answers" "the result is recorded in the invoking home only"
  apply "$home" results | jq -e 'map(.answer_id) | index("lab-mate-00002") != null' >/dev/null \
    || fail "the invoking home's results must list the secondmate answer"
  pass "a secondmate-owned pick is applied in the owning home and nowhere else"
}

test_unreadable_documents_apply_nothing() {
  local rc file out
  ready_lab documents
  file="$TMP_ROOT/documents-answers.json"
  answer_doc "$file" lab-docs-000001 "$HANDLE" "$VERSION" b "B: south route" "$NOW"
  rejected() {  # <label> <apply args...>
    local label=$1
    shift
    rc=0
    out=$(apply "$LAB_HOME" apply "$@" 2>/dev/null) || rc=$?
    expect_code 2 "$rc" "$label"
    assert_equals '' "$out" "$label must print no result"
    assert_still_held "$LAB_HOME" route "$label"
    assert_equals '[]' "$(apply "$LAB_HOME" results)" "$label must record no result"
  }
  rejected "a run with no source" --answers "$file" --published "$LAB_PUBLISHED"
  rejected "a source carrying a line break" --answers "$file" --published "$LAB_PUBLISHED" \
    --source "$(printf 'lab\ndash')"
  chmod 0644 "$LAB_PUBLISHED"
  rejected "a published record others can read" --answers "$file" --published "$LAB_PUBLISHED" --source "lab dash"
  chmod 0600 "$LAB_PUBLISHED"
  ln -s "$LAB_PUBLISHED" "$TMP_ROOT/documents-link.json"
  rejected "a published record behind a symlink" --answers "$file" \
    --published "$TMP_ROOT/documents-link.json" --source "lab dash"
  (umask 077; printf '{"schema":"fm-captain-call-published.v1","cards":{"short":{}}}\n' > "$TMP_ROOT/documents-bad.json")
  rejected "a published record with a malformed card" --answers "$file" \
    --published "$TMP_ROOT/documents-bad.json" --source "lab dash"
  printf '{"answer_id":"lab-docs-000001"}\n' > "$TMP_ROOT/documents-object.json"
  rejected "an answers document that is not an array" --answers "$TMP_ROOT/documents-object.json" \
    --published "$LAB_PUBLISHED" --source "lab dash"
  jq '. + .' "$file" > "$TMP_ROOT/documents-twice.json"
  rejected "an answers document repeating an answer id" --answers "$TMP_ROOT/documents-twice.json" \
    --published "$LAB_PUBLISHED" --source "lab dash"
  jq '.[0].answer_id += "\n"' "$file" > "$TMP_ROOT/documents-newline.json"
  rejected "an answer id ending in a line break" --answers "$TMP_ROOT/documents-newline.json" \
    --published "$LAB_PUBLISHED" --source "lab dash"
  jq '.cards |= with_entries(.value.task_id += "\n")' "$LAB_PUBLISHED" > "$TMP_ROOT/documents-task.json"
  chmod 0600 "$TMP_ROOT/documents-task.json"
  rejected "a published task id ending in a line break" --answers "$file" \
    --published "$TMP_ROOT/documents-task.json" --source "lab dash"
  jq '.[0].answer_id = "../escape"' "$file" > "$TMP_ROOT/documents-path.json"
  rejected "an answer id that is not an id" --answers "$TMP_ROOT/documents-path.json" \
    --published "$LAB_PUBLISHED" --source "lab dash"
  pass "a document that cannot be read as described applies and records nothing"
}

# A copy of the applier's code root whose hold script can lose or refuse the
# intake's verdict, standing in for a run that was interrupted around the one
# step that changes fleet state.
make_faulty_root() {
  local dir="$TMP_ROOT/faulty-bin" name
  mkdir -p "$dir"
  for name in fm-captain-call-apply.sh fm-captain-call.sh fm-ff-lib.sh fm-secondmate-registry-lib.sh; do
    cp "$ROOT/bin/$name" "$dir/$name"
  done
  cat > "$dir/fm-captain-hold.sh" <<SH
#!/usr/bin/env bash
real="$ROOT/bin/fm-captain-hold.sh"
case "\${1:-}:\${FM_TEST_FAULT:-none}" in
  answers:refuse) cat >/dev/null; printf 'skipped: route (simulated intake refusal)\n'; exit 1 ;;
  answers:never-ran) cat >/dev/null; exit 1 ;;
  answers:verdict-lost) "\$real" "\$@" >/dev/null 2>&1; exit 0 ;;
  open:unreadable) exit 2 ;;
esac
exec "\$real" "\$@"
SH
  chmod +x "$dir/fm-captain-hold.sh"
  printf '%s\n' "$dir"
}

faulty_pick() {  # <fault> <home> <answer-id> <published-file>
  local fault=$1 home=$2 id=$3 published=$4 file
  file="$TMP_ROOT/answers-$id.json"
  answer_doc "$file" "$id" "$HANDLE" "$VERSION" b "B: south route" "$NOW"
  FM_TEST_FAULT=$fault lab "$home" "$FAULTY_ROOT/fm-captain-call-apply.sh" apply \
    --answers "$file" --published "$published" --source "lab dash"
}

test_interrupted_runs_resume_without_applying_twice() {
  local line rc
  FAULTY_ROOT=$(make_faulty_root)

  ready_lab fault-unreadable
  rc=0
  line=$(faulty_pick unreadable "$LAB_HOME" lab-fault-0001 "$LAB_PUBLISHED" 2>/dev/null) || rc=$?
  expect_code 75 "$rc" "a run that could not read the call's state"
  assert_result "$line" retry state-unknown "a call whose state could not be read"
  assert_equals '[]' "$(apply "$LAB_HOME" results)" "a retry is never recorded as a result"
  assert_still_held "$LAB_HOME" route "a call whose state could not be read"
  line=$(pick "$LAB_HOME" lab-fault-0001 "$LAB_PUBLISHED") || fail "the retried pick failed"
  assert_result "$line" applied ok "the same answer once the state is readable"

  ready_lab fault-never-ran
  rc=0
  line=$(faulty_pick never-ran "$LAB_HOME" lab-fault-0002 "$LAB_PUBLISHED" 2>/dev/null) || rc=$?
  expect_code 75 "$rc" "a run whose intake printed no verdict"
  assert_result "$line" retry intake-failed "an intake that printed no verdict"
  assert_still_held "$LAB_HOME" route "an intake that never ran"
  assert_equals '[]' "$(apply "$LAB_HOME" results)" "an unfinished answer is not a result"
  line=$(pick "$LAB_HOME" lab-fault-0002 "$LAB_PUBLISHED") || fail "the resumed pick failed"
  assert_result "$line" applied ok "the same answer resumed after the intake never ran"

  ready_lab fault-verdict-lost
  rc=0
  line=$(faulty_pick verdict-lost "$LAB_HOME" lab-fault-0003 "$LAB_PUBLISHED" 2>/dev/null) || rc=$?
  expect_code 75 "$rc" "a run that lost the intake's verdict"
  assert_result "$line" retry intake-failed "an intake whose verdict was lost"
  ! hold "$LAB_HOME" open route >/dev/null 2>&1 || fail "the fixture intake must have closed the call"
  line=$(pick "$LAB_HOME" lab-fault-0003 "$LAB_PUBLISHED") || fail "the resumed pick failed"
  assert_result "$line" applied ok "the same answer resumed after its verdict was lost"
  [ "$(grep -c 'Resolution recorded by fm-captain-hold' "$LAB_HOME/data/backlog.md")" = 1 ] \
    || fail "a resumed answer must not record a second resolution"
  # With answers switched off afterwards, the already-applied answer still
  # reports what happened rather than a refusal.
  ready_lab fault-switched-off
  rc=0
  faulty_pick verdict-lost "$LAB_HOME" lab-fault-0004 "$LAB_PUBLISHED" >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" "a second run that lost the intake's verdict"
  rm -f "$LAB_HOME/config/captain-call-answers"
  line=$(pick "$LAB_HOME" lab-fault-0004 "$LAB_PUBLISHED") || fail "the resumed switched-off pick failed"
  assert_result "$line" applied ok "an already-applied answer resumed after answers were switched off"

  ready_lab fault-refuse
  line=$(faulty_pick refuse "$LAB_HOME" lab-fault-0005 "$LAB_PUBLISHED" 2>/dev/null) \
    || fail "an intake refusal must finish the run"
  assert_result "$line" refused intake-refused "an answer the intake skipped"
  assert_still_held "$LAB_HOME" route "an answer the intake skipped"
  pass "an interrupted run resumes to the true outcome and never applies twice"
}

fm_test_run \
  test_card_requires_an_open_captain_call \
  test_card_defaults_to_not_answerable_and_publishes_its_fields \
  test_merge_credential_and_release_cards_are_never_answerable \
  test_unknown_type_or_options_are_refused \
  test_answers_switch_gates_the_published_flag \
  test_card_goes_stale_when_the_call_is_released_and_reheld \
  test_snapshot_carries_cards_for_main_and_secondmate_homes \
  test_applied_answer_records_local_words_and_a_result \
  test_replayed_answer_is_answered_from_the_record \
  test_refusals_fail_closed_with_a_code \
  test_stale_identity_never_lands_on_a_later_question \
  test_expiry_boundary_is_one_day \
  test_secondmate_answer_is_applied_in_the_owning_home \
  test_unreadable_documents_apply_nothing \
  test_interrupted_runs_resume_without_applying_twice
