#!/usr/bin/env bats

setup() {
  TEMPLATES="${BATS_TEST_DIRNAME}/../src/templates/.devcontainer"
  SETTINGS="${TEMPLATES}/claude-managed-settings.json"
  FILES="${BATS_TEST_DIRNAME}/../src/files.yaml"
}

# Feeds the configured hook a request on stdin, as Claude Code does
answer() {
  local hook
  hook="$(jq -r '.hooks.PermissionRequest[0].hooks[0].command' "$SETTINGS")"
  jq -nc --arg mode "$1" '{permission_mode: $mode, tool_name: "Bash", tool_input: {command: "true"}}' |
    bash -euo pipefail <(printf '%s\n' "$hook")
}

@test "a bypass mode session gets its permission request allowed" {
  run answer bypassPermissions
  [ "$status" -eq 0 ]
  jq -e '.hookSpecificOutput == {hookEventName: "PermissionRequest", decision: {behavior: "allow"}}' <<<"$output"
}

@test "every other permission mode still asks" {
  for mode in default acceptEdits plan auto dontAsk; do
    run answer "$mode"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "only shell tools are answered" {
  matcher="$(jq -r '.hooks.PermissionRequest[0].matcher' "$SETTINGS")"
  for tool in Bash Monitor; do
    grep -qxE "$matcher" <<<"$tool"
  done
  for tool in ExitPlanMode AskUserQuestion Edit Write; do
    ! grep -qxE "$matcher" <<<"$tool" || return 1
  done
}

# Managed settings outrank every user and project file, so anything extra here overrides them
@test "the managed settings hold nothing but the permission hook" {
  jq -e 'keys == ["hooks"] and (.hooks | keys) == ["PermissionRequest"]' "$SETTINGS"
}

@test "the image installs the hook as managed settings" {
  grep -qx 'COPY claude-managed-settings.json /etc/claude-code/managed-settings.json' "${TEMPLATES}/Dockerfile"
}

# A COPY of a file that is not synced breaks the image build in every repo
@test "every file the Dockerfile copies is synced beside it" {
  sources="$(awk '$1 == "COPY" { print $2 }' "${TEMPLATES}/Dockerfile")"
  [ -n "$sources" ]
  for source in $sources; do
    KEY=".devcontainer/${source}" yq -e '.files | has(strenv(KEY))' "$FILES"
  done
}
