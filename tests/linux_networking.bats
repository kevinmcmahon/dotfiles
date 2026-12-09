#!/usr/bin/env bats

# The script skips a step when the host already has it done: mosh-server on
# PATH, or tailscale on PATH and connected. The script therefore runs with a
# PATH of only bash and the stubs below, so the result does not depend on what
# the host has installed. bats itself keeps the normal PATH.
setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  TEST_BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$TEST_BIN"
  ln -s "$(command -v bash)" "$TEST_BIN/bash"

  # The script requires curl to exist; a dry run never calls it or apt-get.
  local stub
  for stub in apt-get curl; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$TEST_BIN/$stub"
    chmod +x "$TEST_BIN/$stub"
  done
}

@test "deferred Tailscale login installs components without prompting or enabling UFW" {
  run env PATH="$TEST_BIN" "$REPO_ROOT/scripts/setup-linux-networking.sh" \
    --defer-tailscale-login --skip-fail2ban --dry-run

  [ "$status" -eq 0 ]
  [[ "$output" == *"Tailscale login deferred"* ]]
  [[ "$output" == *"apt-get install -y mosh"* ]]
  [[ "$output" != *"Run 'sudo tailscale up' now"* ]]
  [[ "$output" != *"ufw --force enable"* ]]
}
