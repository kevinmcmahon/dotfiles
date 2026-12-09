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
  export REX_PACKAGE_EXECSTART="/usr/bin/rex server run --log-format text"
  export REX_LOADED_COMMAND="$REX_PACKAGE_EXECSTART --tailscale --tailscale-hostname box-rex"
  export REX_MAIN_PID=0
  FAKE_REX_PID=""
  without_rex_service
}

teardown() {
  stop_rex_server
  assert_rex_left_running
}

# Stands in for a running Rex server: a real process that runs `sleep 300`.
# Its own file descriptors keep bats from waiting for it.
start_rex_server() {
  sleep 300 >/dev/null 2>&1 3>&- &
  FAKE_REX_PID=$!
  export REX_MAIN_PID=$FAKE_REX_PID
}

# Ends that process once, and leaves REX_MAIN_PID naming it.
stop_rex_server() {
  [[ -n "$FAKE_REX_PID" ]] || return 0
  kill "$FAKE_REX_PID"
  wait "$FAKE_REX_PID" 2>/dev/null || true
  FAKE_REX_PID=""
}

# Fails on any logged systemctl call beyond reading state and daemon-reload,
# such as one that starts, stops or restarts Rex and so ends every session.
# Runs after every test.
assert_rex_left_running() {
  [[ -e "$SYSTEMCTL_LOG" ]] || return 0
  local allowed='--user (show-environment|daemon-reload|cat rex\.service|show rex\.service .*)'
  run grep -vxE -e "$allowed" "$SYSTEMCTL_LOG"
  echo "$output"
  [ "$status" -eq 1 ]
}

# systemctl stubs: each logs its arguments. `systemctl --user show-environment`
# succeeds when the user manager is reachable, and `systemctl --user cat
# rex.service` succeeds only when the machine also has Rex.
#
# With Rex, `cat` prints the packaged unit the way systemd does: a "# <path>"
# header per file, the package's unit first and then the drop-in. The package
# runs REX_PACKAGE_EXECSTART (no ExecStart line when it is empty), and its
# comments include a line that looks like a file header, as the real unit's do.
# `cat` still succeeds when the repo drop-in is missing, so rex_user_unit_state
# reports Rex as present and the audit reaches its missing-file check.
#
# `show` reports REX_MAIN_PID (0 when Rex is stopped) and, as the command
# systemd would start, REX_LOADED_COMMAND.
with_rex_service() {
  make_stub systemctl 'echo "$*" >>"$SYSTEMCTL_LOG"
case "$*" in
  "--user show rex.service -p MainPID --value") echo "$REX_MAIN_PID" ;;
  "--user show rex.service -p ExecStart --value")
    echo "{ path=${REX_LOADED_COMMAND%% *} ; argv[]=$REX_LOADED_COMMAND ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }" ;;
esac
[[ "$*" == "--user cat rex.service" ]] || exit 0
printf "# /usr/lib/systemd/user/rex.service\n"
printf "# /usr/lib/systemd/system, which runs one shared server.\n"
printf "[Service]\n"
[[ -z "$REX_PACKAGE_EXECSTART" ]] || printf "ExecStart=%s\n" "$REX_PACKAGE_EXECSTART"
printf "\n# %s\n" "$HOME/.config/systemd/user/rex.service.d/tailscale.conf"
cat "$DOTFILES_DIR/rex/systemd/tailscale.conf" 2>/dev/null || true'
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
  grep -Fxq -- '--user daemon-reload' "$SYSTEMCTL_LOG"
}

@test "configure_rex_server reloads systemd before it compares commands" {
  with_rex_service
  start_rex_server

  run_bootstrap 'configure_rex_server'

  [ "$status" -eq 0 ]
  [[ "$(cat "$SYSTEMCTL_LOG")" == *"--user daemon-reload"*"--user show rex.service"* ]]
  [[ "$(sed '/daemon-reload/,$d' "$SYSTEMCTL_LOG")" != *"show rex.service"* ]]
}

@test "configure_rex_server asks for a restart when Rex runs an older command" {
  with_rex_service
  start_rex_server

  run_bootstrap 'set -euo pipefail; configure_rex_server'

  [ "$status" -eq 0 ]
  [[ "$output" == *"systemctl --user restart rex.service"*"ends every Rex session"* ]]
}

@test "configure_rex_server asks for no restart when Rex already runs the drop-in's command" {
  with_rex_service
  start_rex_server
  export REX_LOADED_COMMAND="sleep 300"

  run_bootstrap 'set -euo pipefail; configure_rex_server'

  [ "$status" -eq 0 ]
  [[ "$output" == *"Rex already runs"* ]]
  [[ "$output" != *"restart"* ]]
}

@test "configure_rex_server asks for no restart when rex.service is not running" {
  with_rex_service

  run_bootstrap 'set -euo pipefail; configure_rex_server'

  [ "$status" -eq 0 ]
  [[ "$output" == *"rex.service is not running"*"next start"* ]]
  [[ "$output" != *"restart"* ]]
}

@test "configure_rex_server asks for a restart when the running command cannot be read" {
  with_rex_service
  start_rex_server
  stop_rex_server

  run_bootstrap 'set -euo pipefail; configure_rex_server'

  [ "$status" -eq 0 ]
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

@test "the Linux audit passes a drop-in that keeps the package start command" {
  with_rex_service

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"✓"*"drop-in keeps the rex.service start command: $REX_PACKAGE_EXECSTART"* ]]
}

@test "the Linux audit warns when the package start command no longer matches the drop-in" {
  with_rex_service
  export REX_PACKAGE_EXECSTART="/usr/bin/rex server run --log-format json --log-max-size 50MiB"
  mkdir -p "$(drop_in_dir)"
  ln -s "$DOTFILES_DIR/rex/systemd/tailscale.conf" "$(drop_in_dir)/tailscale.conf"

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"⚠"*"rex.service start command changed to: $REX_PACKAGE_EXECSTART"* ]]
  [[ "$section" == *"rex/systemd/tailscale.conf"* ]]
  [[ "$section" != *"✗"* ]]
}

@test "the Linux audit warns when it cannot read the package start command" {
  with_rex_service
  export REX_PACKAGE_EXECSTART=""

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"⚠"*"could not read the rex.service start command"* ]]
}

@test "the Linux audit warns when the package start command drops arguments the drop-in still has" {
  with_rex_service
  export REX_PACKAGE_EXECSTART="/usr/bin/rex server run"

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"⚠"*"rex.service start command changed to: /usr/bin/rex server run ("* ]]
}

@test "last_exec_start reads ExecStart the way systemd does and stops at any drop-in" {
  source "$REPO_ROOT/scripts/lib/audit.sh"

  [ "$(printf 'ExecStart = /bin/a b  \n' | last_exec_start)" = "/bin/a b" ]
  [ "$(printf 'ExecStart=/bin/a\nExecStart=\n' | last_exec_start)" = "" ]
  [ "$(printf 'ExecStart=/bin/a\n# /etc/systemd/user/service.d/x.conf\nExecStart=/bin/b\n' | last_exec_start)" = "/bin/a" ]
  [ "$(printf 'ExecStart=/bin/a\n# /etc/systemd/user/rex-.service.d/x.conf\nExecStart=/bin/b\n' | last_exec_start)" = "/bin/a" ]
  [ "$(printf '# /usr/lib/systemd/system, which runs\nExecStart=/bin/a\n' | last_exec_start)" = "/bin/a" ]
  [ "$(printf 'ExecStart=/bin/a\nExecStart=/bin/b' | last_exec_start)" = "/bin/b" ]
}

@test "the Linux audit names a missing repo drop-in instead of blaming the package" {
  with_rex_service
  rm "$DOTFILES_DIR/rex/systemd/tailscale.conf"

  run bash "$REPO_ROOT/scripts/audit-linux.sh"

  local section
  section="$(audit_section_lines "Rex Server")"
  echo "$section"
  [[ "$section" == *"rex/systemd/tailscale.conf missing"* ]]
  [[ "$section" != *"start command changed"* ]]
  [[ "$output" != *"No such file or directory"* ]]
}
