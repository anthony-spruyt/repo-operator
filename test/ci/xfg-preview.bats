#!/usr/bin/env bats
# shellcheck disable=SC2016

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  CI="$REPO_ROOT/.github/workflows/ci.yaml"
}

# decide <event> <labels on the PR, as JSON> - runs the Decide step with stubbed gh and git, on a change outside the plan files
decide() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  yq -r '.jobs["xfg-preview"].steps[] | select(.id == "needed") | .run' "$CI" >"$BATS_TEST_TMPDIR/decide.sh"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_CALLS"
[[ -z "${FAKE_FAIL:-}" ]] || { echo "gh: HTTP 502" >&2; exit 1; }
[[ "$*" == "api --paginate repos/o/r/issues/7/labels --jq "* ]] || exit 1
jq -r "${*: -1}" <<<"$FAKE_LABELS"
EOF
  printf '#!/bin/sh\necho README.md\n' >"$bin/git"
  chmod +x "$bin/gh" "$bin/git"
  : >"$BATS_TEST_TMPDIR/calls"
  : >"$BATS_TEST_TMPDIR/output"
  cd "$REPO_ROOT" || return 1
  run env PATH="$bin:$PATH" FAKE_CALLS="$BATS_TEST_TMPDIR/calls" FAKE_LABELS="$2" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" \
    EVENT_NAME="$1" HEAD_REF=feat REPO=o/r PR_NUMBER=7 bash -e "$BATS_TEST_TMPDIR/decide.sh"
  echo "$output"
}

plan_label() {
  yq -r '.repos[] | select(.git == "https://github.com/anthony-spruyt/repo-operator.git") | .files[".github/workflows/label-rerun.yaml"].vars.label' "$REPO_ROOT/src/repos.yaml"
}

# preview_if <event> <ref> <lint result> <cancelled> - xfg-preview's if, rewritten to jq; any other function or context fails jq
preview_if() {
  local expr
  expr=$(yq -r '.jobs["xfg-preview"].if' "$CI")
  # GitHub adds success() to an if with no status function
  grep -qE '(always|cancelled|success|failure)\(\)' <<<"$expr" || expr="success() && ($expr)"
  expr=$(sed -E -e 's/always\(\)/true/g' -e 's/!cancelled\(\)/($cancelled | not)/g' -e 's/success\(\)/($lint == "success" and ($cancelled | not))/g' \
    -e 's/github\.event_name/$event/g' -e 's/github\.ref/$ref/g' -e 's/&&/and/g' -e 's/\|\|/or/g' -e "s/'/\"/g" <<<"$expr")
  jq -n --arg event "$1" --arg ref "$2" --arg lint "$3" --argjson cancelled "$4" "$expr"
}

@test "xfg-preview runs on a PR or branch dispatch whatever lint's result, and stops with a cancelled run" {
  while read -r event ref lint cancelled want; do
    run preview_if "$event" "$ref" "$lint" "$cancelled"
    [ "$output" = "$want" ] || {
      echo "event=$event ref=$ref lint=$lint cancelled=$cancelled: got '$output', want $want"
      return 1
    }
  done <<'EOF'
pull_request refs/pull/7/merge success false true
pull_request refs/pull/7/merge failure false true
pull_request refs/pull/7/merge success true false
pull_request refs/pull/7/merge failure true false
workflow_dispatch refs/heads/feat skipped false true
workflow_dispatch refs/heads/main skipped false false
push refs/heads/main success false false
EOF
}

@test "xfg-preview decides with xfg-preview-needed.sh from the PR's own changes" {
  run yq -o=json -I0 '.jobs["xfg-preview"].steps[] | select(.name == "Checkout") | .with["fetch-depth"]' "$CI"
  [ "$output" = "2" ]
  run yq -o=json -I0 '.jobs["xfg-preview"].steps[] | select(.id == "needed") | .env' "$CI"
  [ "$output" = '{"EVENT_NAME":"${{ github.event_name }}","HEAD_REF":"${{ github.head_ref }}","GH_TOKEN":"${{ github.token }}","REPO":"${{ github.repository }}","PR_NUMBER":"${{ github.event.pull_request.number }}"}' ]
  run yq -r '.jobs["xfg-preview"].steps[] | select(.id == "needed") | .run' "$CI"
  [[ "$output" == *"git diff --name-only HEAD^1 HEAD | .github/scripts/xfg-preview-needed.sh"* ]]
}

@test "the label label-rerun.yaml re-runs CI for, read live from the PR, turns the plan on" {
  decide pull_request "[{\"name\":\"blocked\"},{\"name\":\"$(plan_label)\"}]"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = "run=true" ]
}

@test "a PR without that label gets no plan" {
  decide pull_request '[{"name":"blocked"},{"name":"xfg/planned"}]'
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = "run=false" ]
}

@test "a failed label lookup fails the step, so it never skips the plan by mistake" {
  FAKE_FAIL=1 decide pull_request '[]'
  [ "$status" -ne 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
}

@test "outside a PR the plan runs without a label lookup" {
  decide workflow_dispatch '[]'
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = "run=true" ]
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

@test "xfg-preview can read the PR's labels and nothing more" {
  run yq -o=json -I0 '.jobs["xfg-preview"].permissions' "$CI"
  [ "$output" = '{"contents":"read","pull-requests":"read"}' ]
}

@test "xfg-preview always runs the config guard, and only the Plan App steps wait on the decision" {
  run yq -o=json -I0 '[.jobs["xfg-preview"].steps[] | [.name, (.if // null)]]' "$CI"
  [ "$output" = '[["Harden Runner",null],["Checkout",null],["Check xfg config",null],["Decide",null],["Preview notice","steps.needed.outputs.run == '"'true'"'"],["Preview Sync","steps.needed.outputs.run == '"'true'"'"],["Preview Secrets Sync","steps.needed.outputs.run == '"'true'"'"]]' ]
}

@test "repo-operator defines the xfg/plan label, so label sync keeps it" {
  run yq -r '.repos[] | select(.git == "https://github.com/anthony-spruyt/repo-operator.git") | .settings.labels["xfg/plan"].description' "$REPO_ROOT/src/repos.yaml"
  [ -n "$output" ]
  [ "$output" != "null" ]
}
