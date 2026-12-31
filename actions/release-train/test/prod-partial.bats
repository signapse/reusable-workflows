#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # each @test runs in its own subshell on purpose.
# Partial Deployment (SIG-2769): after a failed deploy-prod run or final check,
# prod-partial.sh waits for unfinished runs, re-reads the tags prod runs and
# says which dispatched services moved (partial), none, or unknown.
# $TMP/tags.json is what the prod-tags stub prints ($TMP/tags-fail makes it
# fail); $TMP/run-<id> holds "<status> <conclusion>" lines, one per poll (the
# last line repeats).
load 'helpers/load'

S="$BATS_TEST_DIRNAME/../scripts"

setup() {
  TMP="$(mktemp -d)"
  export TMP
  mkdir -p "$TMP/stub"
  export PATH="$TMP/stub:$PATH"
  cat > "$TMP/stub/gh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
case "$2" in */jobs)
  # Attempt 1 waits for approval if $TMP/awaiting. Without an attempt GitHub
  # returns the latest: $TMP/rerun makes that one an approved attempt 2.
  [ ! -f "$TMP/jobs-fail" ] || exit 1
  n=Deploy c=failure
  [ ! -f "$TMP/awaiting" ] || n="Check a prod approver approved this deploy"
  [[ "$2" == */attempts/1/jobs ]] || [ ! -f "$TMP/rerun" ] || c=success
  jq -nc --arg n "$n" --arg c "$c" '{jobs: [{steps: [{name: $n, conclusion: $c}]}]}'; exit 0 ;;
esac
id=$(sed -E 's#.*/actions/runs/([0-9]+)$#\1#' <<< "$2")
n=$(cat "$TMP/polls-$id" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$TMP/polls-$id"
line=$(sed -n "${n}p" "$TMP/run-$id"); [ -n "$line" ] || line=$(tail -n 1 "$TMP/run-$id")
[ "$3" = --jq ]
jq -nc --arg s "${line%% *}" --arg c "${line#* }" \
  '{status: $s, conclusion: (if $c == "" then null else $c end), run_attempt: 1}' | jq -r "$4"
EOS
  cat > "$TMP/stub/prod-tags" <<'EOS'
#!/usr/bin/env bash
[ -f "$TMP/tags-fail" ] && { echo "boom" >&2; exit 1; }
cat "$TMP/tags.json"
EOS
  cat > "$TMP/stub/sleep" <<'EOS'
#!/usr/bin/env bash
echo "$1" >> "$TMP/slept"
EOS
  chmod +x "$TMP/stub/"*
  export TAG=1.4.0 READ_TOKEN=r GH_TOKEN=p PROD_TAGS="$TMP/stub/prod-tags" POLL_SECONDS=10 WAIT_SECONDS=60
  export TO_DEPLOY='["api","ws"]'
}

teardown() { rm -rf "$TMP"; }

tags() { # tags <api-on-tag> <ws-on-tag>
  jq -nc --argjson a "$1" --argjson w "$2" '[{service: "api", on_tag: $a}, {service: "ws", on_tag: $w}, {service: "other", on_tag: true}]' > "$TMP/tags.json"
}
partial() { run "$S/prod-partial.sh"; }
field() { tail -n1 <<< "$output" | jq -r "$@"; }

@test "first service moved, second failed: partial, only dispatched services that run the tag" {
  tags true false
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":"failure"}]'
  partial
  [ "$status" -eq 0 ]
  [ "$(field .state)" = partial ]
  [ "$(field -c .moved)" = '["api"]' ]
}

@test "a failed run that already pushed its tag counts as moved" {
  tags true true
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":"failure"}]'
  partial
  [ "$(field .state)" = partial ]
  [ "$(field -c .moved)" = '["api","ws"]' ]
}

@test "nothing moved: none" {
  tags false false
  export RUNS='[{"service":"api","run_id":1,"conclusion":"failure"}]'
  partial
  [ "$(field .state)" = none ]
  [ "$(field -c .moved)" = '[]' ]
}

@test "a run still going is waited on; it pushes, then finishes: partial with it" {
  tags true true
  printf 'in_progress \nin_progress \ncompleted failure\n' > "$TMP/run-2"
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":""}]'
  partial
  [ "$(field .state)" = partial ]
  [ "$(field -c .moved)" = '["api","ws"]' ]
  [ "$(wc -l < "$TMP/slept" | tr -d ' ')" -eq 2 ]
}

@test "a run still going after the wait, its service not on the tag: unknown, never guessed" {
  tags true false
  echo 'in_progress ' > "$TMP/run-2"
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":""}]'
  partial
  [ "$(field .state)" = unknown ]
  [[ "$(field .reason)" == *"ws has not finished"* ]]
  [[ "$(field .reason)" == *"already on it: api"* ]]
}

@test "an uncorrelated dispatch (no run id) whose service is not on the tag: unknown" {
  tags false false
  export RUNS='[{"service":"api","run_id":"","conclusion":""}]'
  partial
  [ "$(field .state)" = unknown ]
  [ ! -f "$TMP/slept" ]
}

@test "tags unreadable after retries: unknown" {
  touch "$TMP/tags-fail"
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"}]' TAG_TRIES=3
  partial
  [ "$(field .state)" = unknown ]
  [[ "$(field .reason)" == *"could not read"* ]]
  [ "$(wc -l < "$TMP/slept" | tr -d ' ')" -eq 2 ]
}

@test "bad input exits 1" {
  TO_DEPLOY='nope' partial
  [ "$status" -eq 1 ]
}

@test "one moved, the next was never approved: awaiting, not a partial Deployment" {
  tags true false
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":"awaiting_approval"}]'
  partial
  [ "$(field .state)" = awaiting ]
  [ "$(field -c .moved)" = '["api"]' ]
  [[ "$(field .reason)" == *"no Prod approver approved ws"* ]]
}

@test "a run followed here that ends waiting for approval: awaiting too" {
  tags true false
  touch "$TMP/awaiting"
  printf 'queued \ncompleted failure\n' > "$TMP/run-2"
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":""}]'
  partial
  [ "$(field .state)" = awaiting ]
}

@test "never approved and nothing moved: none" {
  tags false false
  export RUNS='[{"service":"api","run_id":1,"conclusion":"awaiting_approval"}]'
  partial
  [ "$(field .state)" = none ]
}

@test "the approval check reads the attempt that failed, not a re-run started since" {
  tags true false
  touch "$TMP/awaiting" "$TMP/rerun"
  echo 'completed failure' > "$TMP/run-2"
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":""}]'
  partial
  [ "$(field .state)" = awaiting ]
}

@test "cannot tell a wait from a failure: retried to the limit, then unknown, never partial" {
  touch "$TMP/jobs-fail"
  echo 'completed failure' > "$TMP/run-2"
  export RUNS='[{"service":"api","run_id":1,"conclusion":"success"},{"service":"ws","run_id":2,"conclusion":""}]'
  for ws_on_tag in false true; do
    rm -f "$TMP/slept"
    tags true "$ws_on_tag"
    partial
    [ "$(field .state)" = unknown ]
    [[ "$(field .reason)" == *"ws"*"could not be read"* ]]
    [ "$(wc -l < "$TMP/slept" | tr -d ' ')" -eq 6 ]   # WAIT_SECONDS / POLL_SECONDS
  done
}
