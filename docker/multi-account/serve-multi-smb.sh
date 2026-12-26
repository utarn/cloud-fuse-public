#!/usr/bin/env bash
# Multi-account entrypoint for cloud-fuse (Docker + single Samba on port 445).
#
# Reads every /accounts/*.env file, starts one `cloud-fuse serve` daemon per
# account (each with its own FUSE mount at /mnt/<slug>, config TOML under
# /config/<account>.toml, state dir under /var/lib/cloud-fuse/<account>/, and
# runtime sockets under /run/cloud-fuse/<account>.*), and exports all mounts as
# separate SMB shares from ONE smbd instance on port 445.
#
# Requires Bash 4+ (Ubuntu 24.04 container ships Bash 5.2).
set -euo pipefail

ACCOUNTS_DIR="${CLOUD_FUSE_ACCOUNTS_DIR:-/accounts}"
HOST_ACCOUNTS_DIR="${CLOUD_FUSE_HOST_ACCOUNTS_DIR:-/host-accounts}"
CONFIG_DIR=/config
STATE_DIR=/var/lib/cloud-fuse
RUNTIME_DIR=/run/cloud-fuse
SMB_USER="${CLOUD_FUSE_SMB_USER:-}"
SMB_PASSWORD="${CLOUD_FUSE_SMB_PASSWORD:-}"

MODE="${1:-serve}"
if [ "$MODE" != "serve" ]; then
    echo "serve-multi-smb: unsupported mode '$MODE' (only 'serve' is available)" >&2
    exit 2
fi

DAEMON_PIDS=()
SMB_PID=""

shutdown() {
    local rc=$?
    trap - EXIT INT TERM
    # Stop smbd first so SMB clients disconnect before the FUSE mounts go away.
    if [ -n "$SMB_PID" ]; then
        kill -TERM "$SMB_PID" 2>/dev/null || true
    fi
    for pid in "${DAEMON_PIDS[@]:-}"; do
        [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null || true
    done
    [ -n "$SMB_PID" ] && wait "$SMB_PID" 2>/dev/null || true
    for pid in "${DAEMON_PIDS[@]:-}"; do
        [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
    done
    exit "$rc"
}
trap shutdown EXIT INT TERM

# Parse a single KEY=VALUE from an env file without executing shell code.
read_env_var() {
    local file="$1" key="$2" line val
    line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n 1 || true)"
    [ -z "$line" ] && return 0
    val="${line#*=}"
    val="${val%$'\r'}"
    if [[ "$val" == \"*\" && "$val" == *\" ]] || [[ "$val" == \'*\' && "$val" == *\' ]]; then
        val="${val:1:${#val}-2}"
    fi
    printf '%s' "$val"
}

shopt -s nullglob
ENV_FILES=("$ACCOUNTS_DIR"/*.env)
if [ "${#ENV_FILES[@]}" -eq 0 ]; then
    echo "serve-multi-smb: no *.env files found in $ACCOUNTS_DIR" >&2
    exit 1
fi

install -d -m 0700 "$CONFIG_DIR" "$RUNTIME_DIR"
umask 077

declare -A SEEN_SHARES=()
declare -A SEEN_ACCOUNTS=()
SHARE_SECTIONS=""

start_account() {
    local env_file="$1"
    local slug account client_id client_secret share cache_max
    local mountpoint state_account_dir license_file cred_src cred_dst config_tmp
    local pid deadline

    slug="$(basename "$env_file" .env)"
    slug="$(printf '%s' "$slug" | tr -c 'A-Za-z0-9._-' '_')"
    account="$(read_env_var "$env_file" CLOUD_FUSE_ACCOUNT)"
    client_id="$(read_env_var "$env_file" CLOUD_FUSE_CLIENT_ID)"
    client_secret="$(read_env_var "$env_file" CLOUD_FUSE_CLIENT_SECRET)"
    share="$(read_env_var "$env_file" CLOUD_FUSE_SMB_SHARE)"
    cache_max="$(read_env_var "$env_file" CLOUD_FUSE_CACHE_MAX_SIZE)"
    share="${share:-$slug}"

    if [ -z "$account" ] || [ -z "$client_id" ] || [ -z "$client_secret" ]; then
        echo "serve-multi-smb: [$slug] missing CLOUD_FUSE_ACCOUNT, CLOUD_FUSE_CLIENT_ID, or CLOUD_FUSE_CLIENT_SECRET" >&2
        exit 2
    fi
    case "${share,,}" in
        ""|global|homes|printers|ipc\$)
            echo "serve-multi-smb: [$slug] invalid SMB share name '$share'" >&2
            exit 2
            ;;
    esac
    if [ -n "${SEEN_SHARES[${share,,}]+x}" ]; then
        echo "serve-multi-smb: [$slug] duplicate SMB share '$share' (already used by ${SEEN_SHARES[${share,,}]})" >&2
        exit 2
    fi
    if [ -n "${SEEN_ACCOUNTS[${account,,}]+x}" ]; then
        echo "serve-multi-smb: [$slug] duplicate account '$account' (already used by ${SEEN_ACCOUNTS[${account,,}]})" >&2
        exit 2
    fi
    SEEN_SHARES["${share,,}"]="$slug"
    SEEN_ACCOUNTS["${account,,}"]="$slug"

    mountpoint="/mnt/$slug"
    state_account_dir="$STATE_DIR/$account"
    license_file="$CONFIG_DIR/licenses/$account.jwt"
    cred_src="$HOST_ACCOUNTS_DIR/$account/credentials.json"
    cred_dst="$state_account_dir/credentials.json"

    if [ ! -r "$license_file" ]; then
        echo "serve-multi-smb: [$slug] license file missing or unreadable: $license_file" >&2
        exit 1
    fi
    if [ ! -f "$cred_dst" ] && [ ! -r "$cred_src" ]; then
        echo "serve-multi-smb: [$slug] credential source missing or unreadable: $cred_src" >&2
        exit 1
    fi

    install -d -m 0755 "$mountpoint"
    install -d -m 0700 "$state_account_dir"

    # Copy host credentials if the container has none yet or the host copy is newer.
    # This avoids overwriting a token refreshed inside the container volume.
    if [ -r "$cred_src" ]; then
        if [ ! -f "$cred_dst" ] || [ "$cred_src" -nt "$cred_dst" ]; then
            install -m 0600 "$cred_src" "$cred_dst"
            echo "serve-multi-smb: [$slug] installed credentials from host for $account" >&2
        fi
    fi
    install -m 0600 /dev/null "$state_account_dir/.credentials.lock"

    # Write Account TOML atomically with mode 0600 (never log client_secret).
    config_tmp="$CONFIG_DIR/.${account}.toml.tmp.$$"
    {
        cat <<EOF
account = "${account}"
mountpoint = "${mountpoint}"
client_id = "${client_id}"
client_secret = "${client_secret}"
EOF
        if [ -n "$cache_max" ]; then
            printf 'cache_max_size = "%s"\n' "$cache_max"
        fi
    } > "$config_tmp"
    chmod 0600 "$config_tmp"
    mv -f "$config_tmp" "$CONFIG_DIR/$account.toml"

    echo "serve-multi-smb: [$slug] starting cloud-fuse for $account at $mountpoint (share: $share)" >&2
    /usr/local/bin/cloud-fuse \
        --config-dir "$CONFIG_DIR" \
        --state-dir "$STATE_DIR" \
        --runtime-dir "$RUNTIME_DIR" \
        serve --account "$account" &
    pid=$!
    DAEMON_PIDS+=("$pid")

    deadline=$(( $(date +%s) + 180 ))
    while ! mountpoint -q "$mountpoint"; do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "serve-multi-smb: [$slug] daemon exited before $mountpoint became a mountpoint" >&2
            exit 1
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "serve-multi-smb: [$slug] timed out after 180s waiting for $mountpoint" >&2
            exit 1
        fi
        sleep 1
    done

    SHARE_SECTIONS+="$(cat <<EOF

[$share]
    comment = Google Drive ($account) via cloud-fuse
    path = $mountpoint
    browseable = yes
    read only = no
    guest ok = $GUEST_OK
    force user = root
    force group = root
    create mask = 0644
    force create mode = 0644
    directory mask = 0755
    force directory mode = 0755

    vfs objects = catia fruit streams_xattr
    # Preserve Google Drive filenames that macOS/CIFS normally mangle to 8.3 aliases.
    fruit:encoding = native
    mangled names = no
    fruit:aapl = yes
    fruit:metadata = stream
    fruit:model = Mac
    fruit:posix_rename = yes
    fruit:veto_appledouble = yes
    fruit:wipe_intentionally_left_blank_rfork = yes
    fruit:delete_empty_adfiles = yes

    strict allocate = no
    strict sync = no
    oplocks = yes
    level2 oplocks = yes
    kernel oplocks = no
EOF
)"
    SHARE_SECTIONS+=$'\n'
}

# Configure optional SMB auth BEFORE building share sections so GUEST_OK is known.
GUEST_OK="yes"
if [ -n "$SMB_USER" ]; then
    if ! id "$SMB_USER" >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin "$SMB_USER"
    fi
    printf '%s\n%s\n' "$SMB_PASSWORD" "$SMB_PASSWORD" \
        | smbpasswd -s -a "$SMB_USER" >/dev/null
    smbpasswd -e "$SMB_USER" >/dev/null
    GUEST_OK="no"
    echo "serve-multi-smb: SMB user '$SMB_USER' is ready (guest access disabled)" >&2
fi

for env_file in "${ENV_FILES[@]}"; do
    start_account "$env_file"
done

cat > /etc/samba/smb.conf <<EOF
[global]
    server role = standalone server
    workgroup = WORKGROUP
    server string = cloud-fuse
    security = user
    map to guest = Bad User
    guest account = nobody
    server min protocol = SMB2
    smb ports = 445
    disable netbios = yes
    load printers = no
    printing = bsd
    printcap name = /dev/null
    log level = 1
    max log size = 1000
$SHARE_SECTIONS
EOF

if ! testparm -s >/dev/null 2>&1; then
    echo "serve-multi-smb: generated /etc/samba/smb.conf is invalid:" >&2
    testparm -s >&2 || true
    exit 1
fi

echo "serve-multi-smb: starting smbd on port 445 with ${#ENV_FILES[@]} share(s)" >&2
smbd --foreground --no-process-group --debug-stdout &
SMB_PID=$!

for _ in $(seq 1 50); do
    if ! kill -0 "$SMB_PID" 2>/dev/null; then
        echo "serve-multi-smb: smbd exited during startup" >&2
        exit 1
    fi
    if timeout 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/445" 2>/dev/null; then
        break
    fi
    sleep 0.2
done
echo "serve-multi-smb: smbd is listening on port 445" >&2

# Exit (and let Docker restart) if smbd or any account daemon exits.
wait -n "$SMB_PID" "${DAEMON_PIDS[@]}"
