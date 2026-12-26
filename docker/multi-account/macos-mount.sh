#!/usr/bin/env bash
# Mount or unmount Cloud Fuse SMB share(s) on macOS using mount_smbfs.
#
# Reads shared server/auth settings from ./.env and per-account share/mountpoint
# settings from ./accounts/*.env.
#
# Usage:
#   ./macos-mount.sh                    # mount all shares in accounts/*.env
#   ./macos-mount.sh --unmount          # unmount all shares in accounts/*.env
#   ./macos-mount.sh <name>             # mount only accounts/<name>.env
#   ./macos-mount.sh <name> --unmount   # unmount only accounts/<name>.env
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SHARED_ENV="$SCRIPT_DIR/.env"
ACCOUNTS_DIR="$SCRIPT_DIR/accounts"

ACTION="mount"
TARGET="all"
for arg in "$@"; do
    case "$arg" in
        --unmount|-u) ACTION="unmount" ;;
        --all)        TARGET="all" ;;
        -h|--help)
            sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) TARGET="$arg" ;;
    esac
done

# Parse selected keys from an env file without executing shell code.
read_env_var() {
    local file="$1" key="$2" line val
    [ -f "$file" ] || return 0
    line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n 1 || true)"
    [ -z "$line" ] && return 0
    val="${line#*=}"
    val="${val%$'\r'}"
    if [[ "$val" == \"*\" && "$val" == *\" ]] || [[ "$val" == \'*\' && "$val" == *\' ]]; then
        val="${val:1:${#val}-2}"
    fi
    printf '%s' "$val"
}

is_mounted() {
    mount | grep -Fq " on $1 (smbfs"
}

SERVER="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_SERVER)"
PORT="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_PORT)"
SMB_USER="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_USER)"
SMB_PASS="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_PASSWORD)"
SERVER="${SERVER:-127.0.0.1}"
PORT="${PORT:-445}"

process_account() {
    local env_file="$1"
    local name share mp url
    name="$(basename "$env_file" .env)"
    share="$(read_env_var "$env_file" CLOUD_FUSE_SMB_SHARE)"
    mp="$(read_env_var "$env_file" CLOUD_FUSE_SMB_MOUNTPOINT)"
    share="${share:-$name}"
    mp="${mp:-$HOME/GoogleDrive-$name}"

    if [ "$ACTION" = "unmount" ]; then
        if is_mounted "$mp"; then
            diskutil unmount "$mp" >/dev/null 2>&1 || umount "$mp"
            echo "[$name] unmounted $mp"
        else
            echo "[$name] not mounted at $mp"
        fi
        return 0
    fi

    if is_mounted "$mp"; then
        echo "[$name] already mounted at $mp"
        return 0
    fi

    if ! nc -z "$SERVER" "$PORT" >/dev/null 2>&1; then
        echo "[$name] SMB not ready at $SERVER:$PORT (skipping)"
        return 0
    fi

    mkdir -p "$mp"
    if [ -n "$SMB_USER" ]; then
        if [ "$PORT" = "445" ]; then
            url="//$SMB_USER:$SMB_PASS@$SERVER/$share"
        else
            url="//$SMB_USER:$SMB_PASS@$SERVER:$PORT/$share"
        fi
        mount_smbfs -o soft,noowners,nosuid,nodev "$url" "$mp"
    else
        if [ "$PORT" = "445" ]; then
            url="//$SERVER/$share"
        else
            url="//$SERVER:$PORT/$share"
        fi
        mount_smbfs -N -o soft,noowners,nosuid,nodev "$url" "$mp"
    fi
    echo "[$name] mounted //$SERVER:$PORT/$share at $mp"
}

shopt -s nullglob
if [ "$TARGET" = "all" ]; then
    ENV_FILES=("$ACCOUNTS_DIR"/*.env)
else
    ENV_FILES=("$ACCOUNTS_DIR/$TARGET.env")
    if [ ! -f "${ENV_FILES[0]}" ]; then
        echo "macos-mount: account env file not found: $ACCOUNTS_DIR/$TARGET.env" >&2
        exit 1
    fi
fi

if [ "${#ENV_FILES[@]}" -eq 0 ]; then
    echo "macos-mount: no *.env files found in $ACCOUNTS_DIR" >&2
    exit 0
fi

rc=0
for f in "${ENV_FILES[@]}"; do
    process_account "$f" || rc=1
done
exit "$rc"
