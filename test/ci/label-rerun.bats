#!/usr/bin/env bats
# shellcheck disable=SC2016

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SRC="$REPO_ROOT/src"
  TEMPLATE="$SRC/templates/.github/workflows/label-rerun.yaml"
  STEP="$BATS_TEST_TMPDIR/rerun.sh"
  CALLS="$BATS_TEST_TMPDIR/calls"
}

# eval_if <expr> <added label> <PR head repo> - the job's if, rewritten to jq; any other function or context fails jq
eval_if() {
  local jq_expr
  jq_expr=$(sed -E -e 's/github\.event\.label\.name/$label/g' -e 's/github\.event\.pull_request\.head\.repo\.full_name/$head/g' \
    -e 's/github\.repository/$repo/g' -e 's/&&/and/g' -e 's/\|\|/or/g' -e "s/'/\"/g" <<<"$1")
  jq -n --arg label "$2" --arg head "$3" --arg repo o/r "$jq_expr"
}

# fake_gh - extracts the step and stubs sleep and the gh api calls it makes, applying --jq; any other call fails
fake_gh() {
  yq -r '.jobs.rerun.steps[] | select(.name == "Re-run CI") | .run' "$TEMPLATE" >"$STEP"
  [ -s "$STEP" ]
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 0\n' >"$BATS_TEST_TMPDIR/bin/sleep"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$FAKE_CALLS"
if [[ -n "${FAKE_FAIL:-}" && "$*" =~ $FAKE_FAIL ]]; then
  echo "gh: HTTP 502" >&2
  exit 1
fi
shift
method="" endpoint="" jq_expr=.
declare -A param=()
while [[ $# -gt 0 ]]; do
  case "$1" in
  -X) method="$2" && shift ;;
  -f | -F) param["${2%%=*}"]="${2#*=}" && shift ;;
  --jq) jq_expr="$2" && shift ;;
  *) endpoint="$1" ;;
  esac
  shift
done
# gh posts when given fields without a method
[[ -n "$method" ]] || { [[ ${#param[@]} -eq 0 ]] && method=GET || method=POST; }
case "$method $endpoint" in
"GET repos/o/r/actions/workflows/ci.yaml/runs")
  [[ "${param[event]}" == pull_request ]]
  own='"head_repository":{"full_name":"o/r"}'
  if [[ -n "${param[head_sha]:-}" ]]; then
    [[ "${param[head_sha]}" == head ]]
    run="{\"id\":42,\"head_branch\":\"feat\",$own}"
    (($(grep -c 'head_sha=' "$FAKE_CALLS") <= ${FAKE_LATE:-0})) && run=""
    # Another PR's run on the same commit, listed first
    [[ -z "${FAKE_TWIN:-}" ]] || run="{\"id\":43,\"head_branch\":\"twin\",$own}${run:+,$run}"
  else
    [[ "${param[branch]}" == feat ]]
    latest=${FAKE_LATEST-head}
    run=""
    [[ -z "$latest" ]] || run="{\"head_sha\":\"$latest\",\"head_branch\":\"feat\",$own}"
  fi
  other='{"id":99,"head_sha":"other","head_branch":"feat","head_repository":{"full_name":"fork/r"}}'
  [[ -z "${FAKE_FORK:-}" ]] || run="$other${run:+,$run}"
  json=$(jq -c --arg branch "${param[branch]:-}" '.workflow_runs |= map(select($branch == "" or .head_branch == $branch))' <<<"{\"workflow_runs\":[$run]}")
  ;;
"GET repos/o/r/actions/runs/42")
  read -r -a statuses <<<"${FAKE_STATUSES:-completed}"
  i=$(($(grep -c 'runs/42 --jq' "$FAKE_CALLS") - 1))
  ((i < ${#statuses[@]})) || i=$((${#statuses[@]} - 1))
  json="{\"status\":\"${statuses[i]}\"}"
  ;;
"POST repos/o/r/actions/runs/42/cancel" | "POST repos/o/r/actions/runs/42/rerun") json='{}' ;;
*) echo "unexpected call: $method $endpoint" >&2 && exit 1 ;;
esac
jq -r "$jq_expr" <<<"$json"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/gh" "$BATS_TEST_TMPDIR/bin/sleep"
}

run_step() {
  : >"$CALLS"
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" FAKE_CALLS="$CALLS" REPO=o/r HEAD_SHA=head HEAD_REF=feat bash -e "$STEP"
  echo "$output"
}

# posts - the write calls the step made, in order
posts() {
  sed -nE 's|^api -X POST .*/([a-z]+)$|\1|p' "$CALLS" | paste -sd' ' -
}

@test "no ci.yaml triggers on labeled: not this repo's, the template, or a group or repo overlay" {
  for f in "$REPO_ROOT/.github/workflows/ci.yaml" "$SRC/templates/.github/workflows/ci.yaml"; do
    run yq -r '(.on.pull_request.types // []) | any_c(. == "labeled")' "$f"
    [ "$output" = "false" ]
  done
  for f in "$SRC/files.yaml" "$SRC/groups.yaml" "$SRC/repos.yaml"; do
    run jq -c '[.. | objects | .[".github/workflows/ci.yaml"]? | objects | .content? | objects | .on? | .. | strings | select(. == "labeled")]' <(yq -o=json '.' "$f")
    [ "$output" = "[]" ]
  done
}

@test "only repo-operator and xfg sync label-rerun.yaml, each with a label its settings define" {
  run yq -r '.repos[] | select(.files[".github/workflows/label-rerun.yaml"] != null) | .files[".github/workflows/label-rerun.yaml"] as $f | [(.git | sub("^.*/"; "") | sub("\.git$"; "")), $f.vars.label, $f.template, $f.content, (.settings.labels | has($f.vars.label))] | join(" ")' "$SRC/repos.yaml"
  [ "$output" = $'repo-operator xfg/plan true @templates/.github/workflows/label-rerun.yaml true\nxfg run-integration true @templates/.github/workflows/label-rerun.yaml true' ]
  run grep -l 'label-rerun' "$SRC/files.yaml" "$SRC/groups.yaml"
  [ "$status" -eq 1 ]
}

@test "label-rerun.yaml runs on labeled PRs into main, with actions: write as its only permission" {
  run yq -o=json -I0 '[.on, .permissions, (.jobs | keys), .jobs.rerun.permissions]' "$TEMPLATE"
  [ "$output" = '[{"pull_request":{"types":["labeled"],"branches":["main"]}},{},["rerun"],{"actions":"write"}]' ]
}

@test "label-rerun.yaml checks out nothing, reads no secret and interpolates nothing into its script" {
  run yq -o=json -I0 '[.jobs.rerun.steps[] | (.uses // "run") | sub("@.*$"; "")]' "$TEMPLATE"
  [ "$output" = '["anthony-spruyt/repo-operator/.github/actions/harden-runner","run"]' ]
  run grep -c 'secrets\.' "$TEMPLATE"
  [ "$output" = "0" ]
  run yq -r '.jobs.rerun.steps[].run // ""' "$TEMPLATE"
  [[ "$output" != *'${{'* ]]
}

@test "the rerun job runs only for its label, and never for a fork's PR" {
  expr=$(yq -r '.jobs.rerun.if' "$TEMPLATE")
  expr=${expr//'${xfg:label}'/xfg/plan}
  while read -r label head want; do
    run eval_if "$expr" "$label" "$head"
    [ "$output" = "$want" ] || {
      echo "label=$label head=$head: got '$output', want $want"
      return 1
    }
  done <<'EOF'
xfg/plan o/r true
blocked o/r false
xfg/plan fork/r false
blocked fork/r false
EOF
}

@test "the group is per PR and sits on the job, so a run for another label never takes its pending slot" {
  run yq -o=json -I0 '[.concurrency, .jobs.rerun.concurrency]' "$TEMPLATE"
  [ "$output" = '[null,{"group":"label-rerun-${{ github.event.pull_request.number }}","cancel-in-progress":false}]' ]
}

@test "the step looks up the pull request's head commit and branch" {
  run yq -o=json -I0 '.jobs.rerun.steps[] | select(.name == "Re-run CI") | .env | [.HEAD_SHA, .HEAD_REF]' "$TEMPLATE"
  [ "$output" = '["${{ github.event.pull_request.head.sha }}","${{ github.event.pull_request.head.ref }}"]' ]
}

@test "a finished run is re-run as it is" {
  fake_gh
  run_step
  [ "$status" -eq 0 ]
  [ "$(posts)" = "rerun" ]
}

@test "the PR's own run is picked when another branch has a run on the same commit" {
  fake_gh
  FAKE_TWIN=1 run_step
  [ "$status" -eq 0 ]
  [ "$(posts)" = "rerun" ]
  grep -qx 'api -X POST repos/o/r/actions/runs/42/rerun' "$CALLS"
}

@test "a running run is cancelled, and re-run only once it has stopped" {
  fake_gh
  FAKE_STATUSES="in_progress in_progress completed" run_step
  [ "$status" -eq 0 ]
  [ "$(posts)" = "cancel rerun" ]
  [ "$(awk '/\/rerun$/ { exit } /runs\/42 --jq/ { n++ } END { print n + 0 }' "$CALLS")" -eq 3 ]
}

@test "a run GitHub has not listed yet is waited for" {
  fake_gh
  FAKE_LATE=2 run_step
  [ "$status" -eq 0 ]
  [ "$(posts)" = "rerun" ]
}

@test "no run for the head commit fails the job and re-runs nothing" {
  fake_gh
  FAKE_LATE=1000 run_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::no CI run"* ]]
  [ -z "$(posts)" ]
}

@test "a failed API call fails the job with an error" {
  fake_gh
  while IFS='|' read -r call want; do
    FAKE_FAIL="$call" run_step
    [ "$status" -eq 1 ] && [[ "$output" == *"::error::$want"* ]] || {
      echo "$call failing: status $status"
      return 1
    }
    [ "$call" = '/rerun$' ] || [ -z "$(posts)" ]
  done <<'EOF'
head_sha=|cannot list the CI runs of head
runs/42 --jq|cannot read CI run 42
pull_request -f branch=|cannot list the CI runs of the PR branch
/rerun$|cannot re-run CI run 42
EOF
}

@test "an empty run list for the PR branch fails the job and re-runs nothing" {
  fake_gh
  FAKE_LATEST="" run_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::no CI run listed for the PR branch"* ]]
  [ -z "$(posts)" ]
}

@test "a cancel refused because the run just finished still re-runs it" {
  fake_gh
  FAKE_STATUSES="in_progress completed" FAKE_FAIL='/cancel$' run_step
  [ "$status" -eq 0 ]
  [ "$(posts)" = "cancel rerun" ]
}

@test "a cancel that fails on a running run fails the job" {
  fake_gh
  FAKE_STATUSES="in_progress" FAKE_FAIL='/cancel$' run_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::cannot cancel"* ]]
  [ "$(posts)" = "cancel" ]
}

@test "a run that never stops fails the job and is not re-run" {
  fake_gh
  FAKE_STATUSES="in_progress" run_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"did not stop"* ]]
  [ "$(posts)" = "cancel" ]
}

@test "a newer commit has its own run, so the old one is not re-run over it" {
  fake_gh
  FAKE_LATEST=newer run_step
  [ "$status" -eq 0 ]
  [ -z "$(posts)" ]
}

@test "a fork's run listed for the same commit or branch name is ignored" {
  fake_gh
  FAKE_FORK=1 run_step
  [ "$status" -eq 0 ]
  [ "$(posts)" = "rerun" ]
}

@test "the rendered label-rerun.yaml passes actionlint with the synced config" {
  target="$BATS_TEST_TMPDIR/target"
  mkdir -p "$target/.github/workflows"
  cp "$SRC/templates/.github/actionlint.yaml" "$target/.github/actionlint.yaml"
  sed 's|${xfg:label}|xfg/plan|g' "$TEMPLATE" >"$target/.github/workflows/label-rerun.yaml"
  git init -q "$target"
  cd "$target"
  run actionlint -no-color
  echo "$output"
  [ "$status" -eq 0 ]
}
