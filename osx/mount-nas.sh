#!/bin/bash
# Mount an SMB share if it is not already alive.
#
# Config lives in ~/.config/nas-mount.env (gitignored, machine-local):
#   NAS_HOST           — required (e.g. 192.168.7.173)
#   NAS_USER           — required (SMB username, credentials come from Keychain)
#   NAS_SHARE          — required (share name, e.g. "data")
#   NAS_MOUNT_POINT    — optional, defaults to /Volumes/$NAS_SHARE
#   NAS_SENTINEL       — optional, defaults to $NAS_MOUNT_POINT/documents
#
# The mount table identifies the share. The sentinel checks that it responds.

set -u

CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/nas-mount.env"
[ -r "$CONFIG" ] || exit 0
# shellcheck disable=SC1090
. "$CONFIG"

: "${NAS_HOST:?NAS_HOST not set in $CONFIG}"
: "${NAS_USER:?NAS_USER not set in $CONFIG}"
: "${NAS_SHARE:?NAS_SHARE not set in $CONFIG}"
: "${NAS_MOUNT_POINT:=/Volumes/${NAS_SHARE}}"
: "${NAS_SENTINEL:=${NAS_MOUNT_POINT}/documents}"

SMB_URL="smb://${NAS_USER}@${NAS_HOST}/${NAS_SHARE}"
expected="smb://${NAS_HOST}/${NAS_SHARE}"
shopt -s nocasematch  # SMB names are case-insensitive. Compare local mount paths with test.

fail() {
    printf 'mount-nas: %s\n' "$1" >&2
    exit 1
}

# Return false for a free path. Stop on a collision before Finder can choose a numbered path.
expected_share_is_mounted() {
    local table line location source point fs actual remote server share
    local at_target="" elsewhere=""
    table=$(/sbin/mount) || fail "Cannot read the mount table."
    while IFS= read -r line; do
        location=${line%" ("*}
        source=${location%%" on /"*}
        point=${location#"$source on "}
        fs=${line##*" ("}
        fs=${fs%%[),]*}
        if [[ $fs == smbfs ]]; then
            remote=${source#//}
            server=${remote%%/*}
            share=${remote#*/}
            # macOS percent-encodes the share in the mount table. Drop any user info.
            printf -v share '%b' "${share//%/\\x}"
            actual="smb://${server##*@}/$share"
        else
            actual="$fs filesystem"
        fi
        if [ "$point" = "$NAS_MOUNT_POINT" ]; then
            at_target=$actual
        elif [[ $actual == "$expected" ]]; then
            elsewhere=$point
        fi
    done <<< "$table"
    if [[ -n $at_target && $at_target != "$expected" ]]; then
        fail "$NAS_MOUNT_POINT is occupied by $at_target. Expected $expected.${elsewhere:+ Found it at $elsewhere.}"
    fi
    [[ -z $elsewhere ]] || fail "$expected is mounted at $elsewhere. Its only expected path is $NAS_MOUNT_POINT."
    if [[ -n $at_target ]]; then
        [ -d "$NAS_SENTINEL" ] || fail "$expected is mounted at $NAS_MOUNT_POINT but $NAS_SENTINEL is unavailable."
        return 0
    fi
    if [[ -e $NAS_MOUNT_POINT || -L $NAS_MOUNT_POINT ]]; then
        fail "$NAS_MOUNT_POINT exists without the expected mount $expected."
    fi
    return 1
}

expected_share_is_mounted && exit 0

# Require a Keychain entry before attempting the mount. Without one, osascript
# would pop a GUI password prompt every StartInterval cycle.
if ! /usr/bin/security find-internet-password -s "$NAS_HOST" -a "$NAS_USER" >/dev/null 2>&1; then
    exit 0
fi

# Probe SMB (TCP/445) with a short connect timeout. Skip silently when the
# host is unreachable (off-LAN without Tailscale, NAS rebooting, laptop
# offline) to avoid macOS's "couldn't connect" popup that osascript would
# otherwise trigger. -G bounds the connect phase; 2s is generous even for
# Tailscale relay paths.
if ! /usr/bin/nc -z -G 2 "$NAS_HOST" 445 >/dev/null 2>&1; then
    exit 0
fi

# Another process can mount a volume while the network probe runs.
expected_share_is_mounted && exit 0
/usr/bin/osascript -e "mount volume \"$SMB_URL\"" >/dev/null 2>&1 || fail "Finder could not mount $expected."
expected_share_is_mounted || fail "Finder did not mount $expected at $NAS_MOUNT_POINT."
