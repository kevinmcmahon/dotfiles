#!/usr/bin/env bats

setup() {
  helper="$BATS_TEST_DIRNAME/../osx/mount-nas.sh"
  export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR"
  export target="$BATS_TEST_TMPDIR/Family Data"
  export fixture_table="$BATS_TEST_TMPDIR/mounts" calls="$BATS_TEST_TMPDIR/calls"
  export BASH_ENV="$BATS_TEST_TMPDIR/mac-commands"
  cat >"$XDG_CONFIG_HOME/nas-mount.env" <<'EOF'
NAS_HOST=192.0.2.8
NAS_USER=test
NAS_SHARE='Family Data'
NAS_MOUNT_POINT="$target"
EOF
  # Run the deployed script's entry point without accessing Keychain, SMB, or Finder.
  cat >"$BASH_ENV" <<'EOF'
function /sbin/mount { cat "$fixture_table"; }
function /usr/bin/security { echo keychain >>"$calls"; }
function /usr/bin/nc { echo probe >>"$calls"; }
function /usr/bin/osascript {
  echo finder >>"$calls"
  cp "$fixture_table.after" "$fixture_table"
  mkdir -p "${finder_point:-$target}/documents"
}
EOF
  : >"$fixture_table"
  : >"$calls"
  expected="//test@192.0.2.8/Family%20Data"
}

@test "the old host at the target is a conflict even with a healthy sentinel and the right share at -1" {
  mkdir -p "$target/documents"
  old="//test@old-nas/Family%20Data on $target (smbfs, nodev)"
  numbered="$expected on $target-1 (smbfs, nodev)"
  for entries in "$old"$'\n'"$numbered" "$numbered"$'\n'"$old"; do
    printf '%s\n' "$entries" >"$fixture_table"
    run "$helper"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$target-1"* && "$output" == *old-nas* && "$output" == *192.0.2.8* ]]
    [ ! -s "$calls" ]
  done
}

@test "the intended SMB share at the exact path takes the quiet healthy path" {
  mkdir -p "$target/documents"
  echo "$expected on $target (smbfs, nodev)" >"$fixture_table"
  run "$helper"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -s "$calls" ]
}

@test "a different share on the correct host or a local filesystem at the target is a conflict" {
  for entry in "//test@192.0.2.8/other on $target (smbfs, nodev)" "/dev/disk9 on $target (apfs, local)"; do
    echo "$entry" >"$fixture_table"
    run "$helper"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$target"* ]]
    [ ! -s "$calls" ]
  done
}

@test "an ordinary directory or symlink reserving the target prevents a numbered mount" {
  mkdir "$target"
  run "$helper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$target"* ]]
  [ ! -s "$calls" ]
  rmdir "$target"
  ln -s "$BATS_TEST_TMPDIR/missing" "$target"
  run "$helper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$target"* ]]
  [ ! -s "$calls" ]
}

@test "a correct share already mounted elsewhere is reported without another mount request" {
  echo "$expected on $target-1 (smbfs, nodev)" >"$fixture_table"
  run "$helper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$target-1"* ]]
  [ ! -s "$calls" ]
}

@test "a second copy of the right share is reported even when the target is healthy" {
  mkdir -p "$target/documents"
  printf '%s\n' "$expected on $target (smbfs, nodev)" "$expected on $target-1 (smbfs, nodev)" >"$fixture_table"
  run "$helper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$target-1"* ]]
  [ ! -s "$calls" ]
}

@test "an unavailable sentinel on the intended mount never triggers a duplicate" {
  echo "$expected on $target (smbfs, nodev)" >"$fixture_table"
  run "$helper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$target/documents"* ]]
  [ ! -s "$calls" ]
}

@test "a collision during the SMB probe is reported before asking Finder to mount" {
  cat >>"$BASH_ENV" <<'EOF'
function /usr/bin/nc { echo "//test@other/Family%20Data on $target (smbfs, nodev)" >"$fixture_table"; }
EOF
  run "$helper"
  [ "$status" -ne 0 ]
  [[ "$output" == *other* && "$output" == *"$target"* ]]
  [ "$(cat "$calls")" = keychain ]
}

@test "a successful Finder request must put the share at the exact path" {
  export finder_point="$target-1"
  echo "$expected on $target-1 (smbfs, nodev)" >"$fixture_table.after"
  run "$helper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$target-1"* && "$output" == *"smb://192.0.2.8/Family Data"* ]]
  [[ "$(cat "$calls")" == *finder* ]]
}

@test "a missing share mounts through Finder and passes the exact-path check" {
  echo "$expected on $target (smbfs, nodev)" >"$fixture_table.after"
  run "$helper"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$calls")" = $'keychain\nprobe\nfinder' ]
}
