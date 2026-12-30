#!/usr/bin/env bats
# Deploy logs stay short: an `aws lambda` call prints its whole reply unless the
# reply is discarded (> /dev/null, or a file) or cut down with --query.
load 'helpers/load'

ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"

# Prints file:line for every call in the given files that keeps its whole
# reply. Skipped: `wait` prints nothing and `invoke` prints only a status.
# `out=$(aws ... 2>&1)` is allowed: it keeps the error text for a message.
# ponytail: does not check that such an `out` is never echoed on success.
long_replies() {
  awk '
    FNR == 1 { cmd = "" }
    /^[[:space:]]*#/ { next }
    {
      if (cmd == "") start = FNR
      cmd = cmd $0
      if (sub(/\\$/, "", cmd)) next
      line = cmd; cmd = ""
      if (line !~ /aws +lambda +[a-z]/ || line ~ /aws +lambda +(wait|invoke) /) next
      if (line ~ /--query +[^ ]*Environment/ || line ~ /--query +.?(Configuration|@).?( |$)/) { print FILENAME ":" start; next }
      if (line ~ /--query /) next
      if (line ~ /(^|[^0-9&>])1?>>? *[^ &>]/) next
      if (line ~ /\$\(aws .* 2>&1\)/) next
      print FILENAME ":" start
    }' "$@"
}

@test "long_replies finds whole replies and accepts short ones" {
  cat > "$BATS_TEST_TMPDIR/calls.sh" <<'SH'
aws lambda publish-version --function-name f
aws lambda update-function-code \
  --function-name f 2>/dev/null
R=$(aws lambda get-function --function-name f)
CMD="aws lambda update-function-configuration --function-name f"
aws lambda get-function --query Configuration --output json
aws lambda get-function --query 'Configuration.Environment'
aws lambda publish-version --function-name f > /dev/null
aws lambda update-function-code \
  --function-name f >/dev/null 2>&1
aws lambda get-function --query 'Configuration.State'
out=$(aws lambda get-function --function-name f 2>&1)
aws lambda wait function-updated --function-name f
SH
  run long_replies "$BATS_TEST_TMPDIR/calls.sh"
  [ "$(sed 's/.*://' <<< "$output" | xargs)" = "1 2 4 5 6 7" ] || { echo "$output"; return 1; }
}

@test "no workflow, action or script prints a whole aws lambda reply" {
  files=()
  while IFS= read -r f; do files+=("$f"); done < <(find "$ROOT/.github/workflows" "$ROOT/actions" -type f \
    \( -name '*.yml' -o -name '*.yaml' -o -name '*.sh' \) -not -path '*/test/*')
  [ "${#files[@]}" -gt 0 ]
  run long_replies "${files[@]}"
  [ -z "$output" ] || { echo "$output"; return 1; }
}
