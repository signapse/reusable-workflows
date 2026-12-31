#!/usr/bin/env bats
# A prod deploy nobody approved (SIG-2769) must not become a failed Deployment.
# Runs release-train-prod.yml's own steps, cut out of the file, so the
# workflow cannot drift from the test.
load 'helpers/load'

WF="$BATS_TEST_DIRNAME/../../../.github/workflows/release-train-prod.yml"

setup() {
  TMP="$(mktemp -d)"
  S="$TMP/_rw/actions/release-train/scripts"
  mkdir -p "$S"
}
teardown() { rm -rf "$TMP"; }

# step <id> <script it calls> <what that script prints>: runs the step.
step() {
  printf '#!/usr/bin/env bash\ncat <<"X"\n%s\nX\n' "$3" > "$S/$2"
  chmod +x "$S/$2"
  awk -v id="        id: $1" '$0 == id { f = 1; next }
       f && /^        run: \|$/ { r = 1; next }
       r && /^      [-#] / { exit }
       r { sub(/^          /, ""); print }' "$WF" > "$TMP/step.sh"
  [ -s "$TMP/step.sh" ]
  : > "$TMP/out"
  run env GITHUB_WORKSPACE="$TMP" GITHUB_OUTPUT="$TMP/out" GITHUB_STEP_SUMMARY=/dev/null \
    GITHUB_REPOSITORY=signapse/x GITHUB_RUN_ID=7 GITHUB_RUN_ATTEMPT=1 TIMEOUT_MINUTES=30 \
    DEPLOY_WORKFLOW=deploy-prod.yml bash "$TMP/step.sh"
}
# deploy <conclusion>...: the deploy step, with one run per conclusion.
deploy() {
  step dispatch prod-deploy.sh "$(jq -nc '$ARGS.positional | {ok: all(. == "success"), reason: "r",
    runs: map({service: "s", run_key: "k", run_id: "1", run_url: "u", conclusion: ., correlated_by: "run_key"})}' --args "$@")"
}

@test "not approved, nothing moved: the step passes and says so" {
  deploy awaiting_approval
  [ "$status" -eq 0 ]
  grep -qx 'awaiting_approval=true' "$TMP/out"
}

@test "a real failure, or a wait after a service moved, still fails the step" {
  for runs in failure cancelled "success failure" "success awaiting_approval"; do
    # shellcheck disable=SC2086 # one word per run.
    IFS=' ' deploy $runs
    [ "$status" -eq 1 ]
    ! grep -q awaiting_approval=true "$TMP/out" || false
  done
}

@test "deployed: passes, and is not waiting" {
  deploy success success
  [ "$status" -eq 0 ]
  ! grep -q awaiting_approval "$TMP/out"
}

@test "half finished: no partial=true, so the rollback job does not run" {
  step partial prod-partial.sh '{"state":"awaiting","moved":["api"],"reason":"r"}'
  [ "$status" -eq 0 ]
  grep -qx 'state=awaiting' "$TMP/out"
  ! grep -q '^partial=' "$TMP/out" || false
  step partial prod-partial.sh '{"state":"partial","moved":["api"],"reason":"r"}'
  grep -qx 'partial=true' "$TMP/out"
}

@test "the check that prod runs the tag is skipped when nothing was approved" {
  grep -A1 '^        id: verify$' "$WF" | grep -qF "steps.dispatch.outputs.awaiting_approval != 'true'"
}
