#!/usr/bin/env bash
# Is a deploy-prod run waiting for a person's approval (SIG-2769)? Source this
# file after common.sh.
#
# GitHub has no required reviewers for private repos on our plan, so
# signapse-core-k8s's deploy-prod.yml fails at one step until a Prod approver
# chooses "Re-run failed jobs". That run changed nothing: it is not a failed
# deploy. The step's name is the only sign of it in the API: change it in
# deploy-prod.yml and here together.
APPROVAL_STEP="${APPROVAL_STEP:-Check a prod approver approved this deploy}"

# awaiting_approval <repo> <run id> [attempt]: 0 yes, 1 no, 2 could not tell.
# Pass the attempt whose conclusion was read: an approver may re-run it in between.
awaiting_approval() {
  local jobs rc=0
  jobs=$(gh api "repos/$1/actions/runs/$2${3:+/attempts/$3}/jobs" 2> /dev/null) || return 2
  # shellcheck disable=SC2016 # jq bindings, not shell expansion.
  jq -e --arg s "$APPROVAL_STEP" '[.jobs[].steps[]? | select(.name == $s and .conclusion == "failure")] | length > 0' \
    <<< "$jobs" > /dev/null 2>&1 || rc=$?
  [ "$rc" -le 1 ] || rc=2
  return "$rc"
}
