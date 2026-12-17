#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  WS="${BATS_TEST_TMPDIR}/ws"
  mkdir -p "$WS/.devcontainer/post-start.d"
  cp "${BATS_TEST_DIRNAME}/../src/templates/.devcontainer/post-start.sh" "$WS/.devcontainer/"
  printf 'echo hook-ran\n' >"$WS/.devcontainer/post-start.d/a.sh"
}

# The last hook prints nothing on success, so without this line the log looks stuck after startup has finished
@test "post-start ends its log with a done line after every hook has run" {
  run bash "$WS/.devcontainer/post-start.sh"
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = "hook-ran" ]
  [[ "${lines[-1]}" =~ ^post-start:\ done\ \(took\ [0-9]+s\)$ ]]
}
