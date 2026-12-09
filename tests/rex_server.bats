#!/usr/bin/env bats

# The Rex server drop-in: on Linux, bootstrap links a repo-owned systemd
# drop-in into ~/.config/systemd/user/rex.service.d/ so the packaged
# rex.service runs Rex's built-in Tailscale node. A machine counts as having
# Rex when the user systemd manager knows rex.service; others are left alone.
# The systemctl stub stands in for that manager, so the host's own Rex never
# leaks into a test.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export REPO_ROOT
  export HOME="$BATS_TEST_TMPDIR/home"
  export DOTFILES_DIR="$BATS_TEST_TMPDIR/dotfiles"
  export CONFIG_DIR="$HOME/.config"
  export LOCAL_BIN="$HOME/.local/bin"
  export PLATFORM="Linux"
  STUB_BIN="$BATS_TEST_TMPDIR/stubs"
  export SYSTEMCTL_LOG="$BATS_TEST_TMPDIR/systemctl.log"
  mkdir -p "$HOME" "$DOTFILES_DIR/rex/systemd" "$STUB_BIN"
  cp "$REPO_ROOT/rex/systemd/tailscale.conf" "$DOTFILES_DIR/rex/systemd/tailscale.conf"
  export PATH="$STUB_BIN:/usr/bin:/bin"
  without_rex_service
}

# systemctl stubs: each logs its arguments. `systemctl --user show-environment`
# succeeds when the user manager is reachable, and `systemctl --user cat
# rex.service` succeeds only when the machine also has Rex.
with_rex_service() {
  make_stub systemctl 'echo "$*" >>"$SYSTEMCTL_LOG"'
}

without_rex_service() {
  make_stub systemctl 'echo "$*" >>"$SYSTEMCTL_LOG"
[[ "$*" != "--user cat rex.service" ]]'
}

without_user_manager() {
  make_stub systemctl 'echo "$*" >>"$SYSTEMCTL_LOG"
echo "Failed to connect to bus: No medium found" >&2
exit 1'
}

make_stub() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$STUB_BIN/$1"
  chmod +x "$STUB_BIN/$1"
}

# Runs a command with the bootstrap library and the Linux platform library
# sourced, the way bootstrap.sh loads them.
run_bootstrap() {
  run bash -c 'source "$REPO_ROOT/scripts/lib/common.sh" &&
    source "$REPO_ROOT/scripts/lib/platform-linux.sh" && '"$1"
}

# Prints the lines of one audit section, from its header to the next header.
audit_section_lines() {
  sed -E 's/\x1b\[[0-9;]*m//g' <<<"$output" |
    awk -v name="$1" '/^━━━ / { show = index($0, name) > 0; next } show'
}

drop_in_dir() {
  printf '%s\n' "$CONFIG_DIR/systemd/user/rex.service.d"
}

@test "the rex group is a real drop-in directory with the repo drop-in linked into it" {
  source "$REPO_ROOT/scripts/lib/expected-state.sh"

  [[ $'\n'"$(expected_state_groups)"$'\n' == *$'\n'rex$'\n'* ]]
  [ "$(expected_state_rows rex)" = "$(printf 'real-dir\t-\t%s\nlink\t%s\t%s' \
    "$(drop_in_dir)" \
    "$DOTFILES_DIR/rex/systemd/tailscale.conf" \
    "$(drop_in_dir)/tailscale.conf")" ]
}

@test "the repo drop-in replaces ExecStart with the built-in Tailscale node named after the host" {
  local conf="$REPO_ROOT/rex/systemd/tailscale.conf"

  [ "$(grep -c '^ExecStart=' "$conf")" -eq 2 ]
  grep -Fxq 'ExecStart=' "$conf"
  grep -Eq '^ExecStart=/usr/bin/rex server run .*--tailscale --tailscale-hostname %l-rex$' "$conf"
}

@test "configure_rex_server skips a machine without rex" {
  run_bootstrap 'configure_rex_server'

  [ "$status" -eq 0 ]
  [[ "$output" == *"rex.service not found"* ]]
  [ ! -e "$(drop_in_dir)" ]
  [ "$(cat "$SYSTEMCTL_LOG")" = $'--user show-environment\n--user cat rex.service' ]
}

@test "configure_rex_server warns and skips when the user systemd manager is unreachable" {
  without_user_manager

  run_bootstrap 'configure_rex_server'

  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN:"*"user systemd manager"* ]]
  [ ! -e "$(drop_in_dir)" ]
}

@test "configure_rex_server links the drop-in and reloads systemd without restarting Rex" {
  with_rex_service

  run_bootstrap 'configure_rex_server'

  [ "$status" -eq 0 ]
  [ -d "$(drop_in_dir)" ] && [ ! -L "$(drop_in_dir)" ]
  [ "$(readlink "$(drop_in_dir)/tailscale.conf")" = "$DOTFILES_DIR/rex/systemd/tailscale.conf" ]
  [ "$(cat "$SYSTEMCTL_LOG")" = $'--user show-environment\n--user cat rex.service\n--user daemon-reload' ]
  [[ "$output" == *"systemctl --user restart rex.service"* ]]
}

@test "configure_rex_server warns and keeps going when the systemd reload fails" {
  make_stub systemctl 'echo "$*" >>"$SYSTEMCTL_LOG"
[[ "$*" != "--user daemon-reload" ]]'

  run_bootstrap 'configure_rex_server'

  [ "$status" -eq 0 ]
  [ -L "$(drop_in_dir)/tailscale.conf" ]
  [[ "$output" == *"WARN:"*"systemctl --user daemon-reload"* ]]
}

@test "the Linux platform step configures the Rex server" {
  run_bootstrap 'configure_userns_for_bwrap() { :; }
    configure_rex_server() { echo "rex server configured"; }
    apply_platform_config'

  [ "$status" -eq 0 ]
  [[ "$output" == *"rex server configured"* ]]
}

@test "configure_rex_server leaves a correct link alone on a rerun" {
  with_rex_service

  run_bootstrap 'configure_rex_server && configure_rex_server'

  [ "$status" -eq 0 ]
  [ "$(readlink "$(drop_in_dir)/tailscale.conf")" = "$DOTFILES_DIR/rex/systemd/tailscale.conf" ]
  [ -z "$(find "$(drop_in_dir)" -name '*.bak.*')" ]
}

@test "configure_rex_server backs up a hand-written drop-in to a name systemd ignores" {
  with_rex_service
  mkdir -p "$(drop_in_dir)"
  echo "hand-written" >"$(drop_in_dir)/tailscale.conf"

  run_bootstrap 'configure_rex_server'

  [ "$status" -eq 0 ]
  [ -L "$(drop_in_dir)/tailscale.conf" ]
  local backup
  backup="$(find "$(drop_in_dir)" -name 'tailscale.conf.bak.*')"
  [ "$(cat "$backup")" = "hand-written" ]
  [[ "$backup" != *.conf ]]
}

@test "the Linux audit checks the Rex drop-in when rex.service exists" {
  with_rex_service
  mkdir -p "$(drop_in_dir)"
  ln -s "$DOTFILES_DIR/rex/systemd/tailscale.conf" "$(drop_in_dir)/tailscale.conf"

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"✓"*"~/.config/systemd/user/rex.service.d exists"* ]]
  [[ "$section" == *"✓"*"~/.config/systemd/user/rex.service.d/tailscale.conf -> $DOTFILES_DIR/rex/systemd/tailscale.conf"* ]]
  [[ "$section" != *"✗"* ]]
}

@test "the Linux audit fails a missing Rex drop-in when rex.service exists" {
  with_rex_service

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"✗"*"rex.service.d/tailscale.conf"* ]]
}

@test "the Linux audit skips the Rex drop-in when rex.service does not exist" {
  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"rex.service not found"* ]]
  [[ "$section" != *"✗"* ]]
}

@test "the Linux audit warns instead of passing when the user systemd manager is unreachable" {
  without_user_manager

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"⚠"*"user systemd manager"* ]]
  [[ "$section" != *"✓"* ]]
  [[ "$section" != *"✗"* ]]
}

@test "the rex group's unit state is present, absent or unreachable" {
  source "$REPO_ROOT/scripts/lib/expected-state.sh"

  with_rex_service
  [ "$(rex_user_unit_state)" = present ]
  without_rex_service
  [ "$(rex_user_unit_state)" = absent ]
  without_user_manager
  [ "$(rex_user_unit_state)" = unreachable ]
}

@test "a machine without systemctl has no Rex unit" {
  source "$REPO_ROOT/scripts/lib/expected-state.sh"
  rm "$STUB_BIN/systemctl"

  [ "$(PATH="$STUB_BIN" rex_user_unit_state)" = absent ]
}
