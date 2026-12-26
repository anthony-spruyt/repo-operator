#!/usr/bin/env bats

setup() {
  DOCKERFILE="${BATS_TEST_DIRNAME}/../src/templates/.devcontainer/Dockerfile"
  CONF_DIR="${BATS_TEST_TMPDIR}/ssh_config.d"
  CONFIG="${BATS_TEST_TMPDIR}/ssh_config"
  mkdir -p "$CONF_DIR"

  # Run the Dockerfile's ssh client step, writing to a temp dir instead of /etc
  step="$(awk '
    /^RUN / { run = 1; buf = "" }
    run {
      cont = sub(/\\$/, "")
      buf = buf $0
      if (!cont) { run = 0; if (buf ~ /ssh_config\.d/) print buf }
    }' "$DOCKERFILE")"
  [ -n "$step" ]
  step="${step#RUN }"
  sh -ec "${step//\/etc\/ssh\/ssh_config.d/$CONF_DIR}"
  cat "$CONF_DIR"/*.conf >"$CONFIG"
}

resolve() {
  ssh -G -T -F "$1" "$2"
}

host_key_settings() {
  resolve "$1" github.com | grep -E '^(stricthostkeychecking|userknownhostsfile|globalknownhostsfile) '
}

@test "github.com over SSH goes to the port 443 endpoint under the github.com host key" {
  run resolve "$CONFIG" github.com
  [ "$status" -eq 0 ]
  grep -qx 'hostname ssh.github.com' <<<"$output"
  grep -qx 'port 443' <<<"$output"
  grep -qx 'hostkeyalias github.com' <<<"$output"
}

@test "github.com keeps ssh's default host key checking" {
  want="$(host_key_settings /dev/null)"
  run host_key_settings "$CONFIG"
  [ -n "$want" ]
  [ "$output" = "$want" ]
}

@test "other hosts keep ssh's defaults" {
  want="$(resolve /dev/null example.com)"
  run resolve "$CONFIG" example.com
  [ "$status" -eq 0 ]
  [ "$output" = "$want" ]
}
