#!/usr/bin/env bash
# dev-deploy-wait.sh
#
# Waits, with a hard time limit, until dev is running this build's image
# (main-<RUN_NUMBER>-<SHA>) or a newer main-<n> build, which contains it because
# main is linear.
#
# Signal: Flux image automation commits the tag it picked into the GitOps repo
# (signapse-core-k8s workloads/dev/<service>/helmrelease-patch.yaml). Each
# WATCH_PATHS file must name main-<n> with n >= RUN_NUMBER. Empty WATCH_PATHS
# skips this wait: the caller deployed dev itself before calling (Lambda
# services, SIG-3193), so there is no Flux commit to wait for. It then needs
# DEPLOYED_BY_CALLER=true, VERSION_URL or SETTLE_SECONDS > 0, so a Flux caller
# whose paths came through empty by mistake fails instead. That commit is the
# only cluster-side fact readable from GitHub without cluster credentials. Flux
# then needs up to source (1m) + Kustomization (2m) + HelmRelease (2m) intervals
# plus the pod rollout to apply it, so the script then:
#   * polls VERSION_URL until the value VERSION_JQ picks from its JSON body
#     is this SHA or exactly main-<n>[-<sha>] with n >= RUN_NUMBER, when the
#     service exposes one; otherwise
#   * waits SETTLE_SECONDS.
#
# Env:
#   GITOPS_REPO      owner/repo of the Flux repo (default signapse/signapse-core-k8s)
#   GITOPS_REF       branch Flux writes to (default main)
#   WATCH_PATHS      newline- or comma-separated file paths in GITOPS_REPO; empty
#                    skips the Flux wait (the caller deployed dev before calling)
#   DEPLOYED_BY_CALLER  true when the caller deployed dev itself (default false)
#   RUN_NUMBER, SHA  identify this build's tag (required)
#   VERSION_URL      optional URL whose JSON body names the running build
#   VERSION_JQ       jq path to that value in the body (default .version)
#   SETTLE_SECONDS   wait after the Flux commit when VERSION_URL is unset (default 420)
#   TIMEOUT_SECONDS  total budget (default 1200)
#   POLL_SECONDS     poll interval (default 20)
# Needs GH_TOKEN with contents:read on GITOPS_REPO.
# Exit 0 when dev runs the build, 1 on timeout or bad input.

# shellcheck source=SCRIPTDIR/../lib/common.sh
source "$(dirname "$0")/../lib/common.sh"

need gh
need curl
need jq

GITOPS_REPO="${GITOPS_REPO:-signapse/signapse-core-k8s}"
GITOPS_REF="${GITOPS_REF:-main}"
: "${RUN_NUMBER:?RUN_NUMBER not set}"
: "${SHA:?SHA not set}"
SETTLE_SECONDS="${SETTLE_SECONDS:-420}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-1200}"
POLL_SECONDS="${POLL_SECONDS:-20}"
VERSION_URL="${VERSION_URL:-}"
VERSION_JQ="${VERSION_JQ:-.version}"
DEPLOYED_BY_CALLER="${DEPLOYED_BY_CALLER:-false}"
case "$DEPLOYED_BY_CALLER" in true | false) ;; *) die "DEPLOYED_BY_CALLER must be true or false, got '$DEPLOYED_BY_CALLER'" ;; esac

for n in "$RUN_NUMBER" "$SETTLE_SECONDS" "$TIMEOUT_SECONDS" "$POLL_SECONDS"; do
  case "$n" in "" | *[!0-9]*) die "numeric env expected, got '$n'" ;; esac
done
[ "$POLL_SECONDS" -gt 0 ] || die "POLL_SECONDS must be > 0"

paths=$(printf '%s\n' "${WATCH_PATHS:-}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' || true)
if [ -z "$paths" ] && [ "$DEPLOYED_BY_CALLER" != true ] && [ -z "$VERSION_URL" ] && [ "$SETTLE_SECONDS" -eq 0 ]; then
  die "WATCH_PATHS is empty and nothing else confirms the dev deploy: list the GitOps files Flux updates (dev_watch_paths), or, if this repo deploys dev itself, set dev_deployed_by_caller: true, dev_version_url or dev_settle_seconds > 0"
fi

elapsed=0
tick() {
  # Sleep one poll interval; fail once the budget is spent.
  if [ "$elapsed" -ge "$TIMEOUT_SECONDS" ]; then
    die "timed out after ${TIMEOUT_SECONDS}s: $1"
  fi
  sleep "$POLL_SECONDS"
  elapsed=$((elapsed + POLL_SECONDS))
}

# Largest main-<n> run number named in the text on stdin, or empty.
max_run() {
  (grep -oE 'main-[0-9]+-[0-9a-f]{40}' || true) | cut -d- -f2 | sort -n | tail -1
}

summary() { [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"; }

errf=$(mktemp)
trap 'rm -f "$errf"' EXIT

# Phase 1: Flux has committed this build (or newer) for every watched file.
# No watched files: nothing to wait for (see WATCH_PATHS above).
[ -n "$paths" ] || log "no WATCH_PATHS: skipping the Flux wait, the caller deployed dev"
pending="$paths"
while [ -n "$pending" ]; do
  still=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    err=""
    if ! body=$(gh api -H 'Accept: application/vnd.github.raw+json' \
      "repos/${GITOPS_REPO}/contents/${p}?ref=${GITOPS_REF}" 2>"$errf"); then
      body=""
      err=$(cat "$errf")
      # Access and path problems never fix themselves: fail now rather than
      # burn the whole budget and blame the PR author for a deploy failure.
      if [[ "$err" =~ HTTP\ (401|403|404) ]]; then
        die "cannot read ${GITOPS_REPO}/${p}@${GITOPS_REF} (HTTP ${BASH_REMATCH[1]}): check dev_watch_paths and that the read app is installed on ${GITOPS_REPO}. ${err}"
      fi
      log "transient error reading ${p}, retrying: ${err}"
    fi
    n=$(printf '%s' "$body" | max_run)
    if [ -n "$n" ] && [ "$n" -ge "$RUN_NUMBER" ]; then
      log "Flux committed main-${n} to ${p}"
    else
      log "waiting for Flux: ${p} is at main-${n:-?}, want >= main-${RUN_NUMBER}"
      still+="$p"$'\n'
    fi
  done <<< "$pending"
  pending="$still"
  [ -n "$pending" ] || break
  tick "Flux did not commit main-${RUN_NUMBER} (or newer) to: $(printf '%s' "$pending" | paste -sd, -)"
done

# Phase 2: the cluster has applied it.
if [ -n "$VERSION_URL" ]; then
  while :; do
    body=$(curl -fsS --max-time 10 "$VERSION_URL" 2>/dev/null || true)
    # Only the running-build field counts, and only as a whole value: the
    # full sha, or exactly main-<n> / main-<n>-<sha>. Tags elsewhere in the
    # body (a pending build, a branch name) are ignored.
    # A value with a newline (or a path yielding several values) is never a
    # single build id, so it is rejected rather than trimmed to a line.
    # Validated inside jq, before command substitution can strip a trailing
    # newline: exactly one string value, with no newline anywhere in it.
    running=$(printf '%s' "$body" | jq -r "[($VERSION_JQ) // empty]
      | if length == 1 and (.[0] | type) == \"string\" and (.[0] | test(\"[\\\\n\\\\r]\") | not)
        then .[0] else empty end" 2>/dev/null || true)
    n=""
    if [[ "$running" =~ ^main-([0-9]+)(-[0-9a-f]{40})?$ ]]; then n="${BASH_REMATCH[1]}"; fi
    if [ "$running" = "$SHA" ] || { [ -n "$n" ] && [ "$n" -ge "$RUN_NUMBER" ]; }; then
      log "dev runs ${running} at ${VERSION_URL}"
      summary "Dev deploy confirmed: ${VERSION_URL} reports \`${running}\` (wanted main-${RUN_NUMBER} or newer)."
      break
    fi
    log "waiting for ${VERSION_URL} to report ${SHA:0:7} or main-${RUN_NUMBER}+"
    tick "${VERSION_URL} never reported ${SHA} or main-${RUN_NUMBER} (or newer)"
  done
else
  remaining=$((TIMEOUT_SECONDS - elapsed))
  settle=$SETTLE_SECONDS
  [ "$settle" -le "$remaining" ] || settle=$remaining
  if [ -n "$paths" ]; then
    log "no VERSION_URL; allowing ${settle}s for Flux to apply the commit and roll pods"
    summary "**Dev deploy NOT confirmed: fixed-wait fallback used.** Flux committed main-${RUN_NUMBER} (or newer); with no \`dev_version_url\` set, waited ${settle}s for the rollout and assumed it finished. Smoke may have run against the previous build if the rollout was slow."
  else
    log "no VERSION_URL; allowing ${settle}s after the caller's own deploy"
    summary "**Dev deploy not confirmed by Flux:** no \`dev_watch_paths\`, so the caller's own deploy is trusted; with no \`dev_version_url\` set, waited ${settle}s and assumed it is serving."
  fi
  sleep "$settle"
fi

log "dev is running main-${RUN_NUMBER} or newer"
