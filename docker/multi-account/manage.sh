#!/usr/bin/env bash
# Manage Cloud Fuse multi-account deployments.
#
# Modes (--mode auto|smb|direct, default: auto):
#   smb     Docker SMB stack (macOS/Windows; one container, one Samba, many shares)
#   direct  Native FUSE + systemd on Linux (one cloud-fuse@<account>.service each)
#   auto    macOS/Windows -> smb; Linux -> direct when no accounts/*.env exist or
#           when the cloud-fuse/systemd layout is present, otherwise smb
#
# Options:
#   --config-dir DIR     direct mode config directory (default: /etc/cloud-fuse)
#   --state-dir DIR      direct mode state directory (default: /var/lib/cloud-fuse)
#   --runtime-dir DIR    direct mode runtime directory (default: /run/cloud-fuse)
#
# Commands:
#   list [name|all]      list configured accounts
#   check                pre-flight validate configuration
#   status [name|all]    show systemd/container and daemon state
#   up|start [name|all]  start the deployment (or selected direct-mode accounts)
#   down|stop [name|all] stop the deployment (or selected direct-mode accounts)
#   restart [name|all]   restart all/selected accounts
#   logs [name|all]      follow container or journal logs
#   auth <name>          run loopback OAuth re-auth for one account
#   mount [name|all]     mount host shares (SMB) / no-op in direct mode
#   unmount [name|all]   unmount host shares (SMB) / no-op in direct mode
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SHARED_ENV="$SCRIPT_DIR/.env"
ACCOUNTS_DIR="$SCRIPT_DIR/accounts"
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
MOUNT_SCRIPT="$SCRIPT_DIR/macos-mount.sh"
CONTAINER="cloud-fuse-desktop-cloud-fuse-1"

MODE="auto"
CONFIG_DIR="/etc/cloud-fuse"
STATE_DIR="/var/lib/cloud-fuse"
RUNTIME_DIR="/run/cloud-fuse"
CLOUD_FUSE_BIN="${CLOUD_FUSE_BIN:-}"
RESOLVED_MODE=""
PLATFORM=""

usage() {
    cat <<'EOF'
Usage: ./manage.sh [options] <command> [name|all]

Options:
  --mode auto|smb|direct   Deployment mode (default: auto)
  --config-dir DIR         Direct mode config directory (default: /etc/cloud-fuse)
  --state-dir DIR          Direct mode state directory (default: /var/lib/cloud-fuse)
  --runtime-dir DIR        Direct mode runtime directory (default: /run/cloud-fuse)
  -h, --help               Show this help

Commands:
  list [name|all]          List configured accounts
  check                    Pre-flight validate configuration
  status [name|all]        Show systemd/container and daemon status
  up|start [name|all]      Start deployment or selected direct-mode accounts
  down|stop [name|all]     Stop deployment or selected direct-mode accounts
  restart [name|all]       Restart selected active/all accounts
  logs [name|all]          Follow container or journal logs
  auth <name>              Run loopback OAuth re-auth for one account
  mount [name|all]         Mount host shares (SMB) / no-op in direct mode
  unmount [name|all]       Unmount host shares (SMB) / no-op in direct mode
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)
            if [ "$#" -lt 2 ]; then
                echo "manage: --mode requires a value (auto|smb|direct)" >&2
                exit 2
            fi
            MODE="$2"
            shift 2
            ;;
        --mode=*)
            MODE="${1#*=}"
            shift
            ;;
        --config-dir)
            if [ "$#" -lt 2 ]; then
                echo "manage: --config-dir requires a directory" >&2
                exit 2
            fi
            CONFIG_DIR="$2"
            shift 2
            ;;
        --config-dir=*)
            CONFIG_DIR="${1#*=}"
            shift
            ;;
        --state-dir)
            if [ "$#" -lt 2 ]; then
                echo "manage: --state-dir requires a directory" >&2
                exit 2
            fi
            STATE_DIR="$2"
            shift 2
            ;;
        --state-dir=*)
            STATE_DIR="${1#*=}"
            shift
            ;;
        --runtime-dir)
            if [ "$#" -lt 2 ]; then
                echo "manage: --runtime-dir requires a directory" >&2
                exit 2
            fi
            RUNTIME_DIR="$2"
            shift 2
            ;;
        --runtime-dir=*)
            RUNTIME_DIR="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "manage: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            break
            ;;
    esac
done

case "$MODE" in
    auto|smb|direct) ;;
    *)
        echo "manage: invalid --mode '$MODE' (expected auto, smb, or direct)" >&2
        exit 2
        ;;
esac

CMD="${1:-status}"
ARG="${2:-all}"

case "$(uname -s)" in
    Darwin) PLATFORM="darwin" ;;
    MINGW*|MSYS*|CYGWIN*) PLATFORM="windows" ;;
    Linux) PLATFORM="linux" ;;
    *) PLATFORM="unknown" ;;
esac

is_root() {
    [ "${EUID:-$(id -u)}" -eq 0 ]
}

# Run a command with root privileges, using sudo transparently when needed.
# Only "$1" (the program name) is ever printed in errors, never argument values.
priv() {
    if is_root; then
        "$@"
        return $?
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        echo "manage: root privileges required; sudo not found" >&2
        return 1
    fi
    local rc=0
    if sudo "$@"; then
        return 0
    else
        rc=$?
        echo "manage: privileged command failed (sudo may have been denied): $1" >&2
        return "$rc"
    fi
}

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

read_toml_mountpoint() {
    local file="$1" raw val
    if [ -r "$file" ]; then
        raw="$(grep -E '^[[:space:]]*mountpoint[[:space:]]*=' "$file" 2>/dev/null | tail -n 1 || true)"
    else
        raw="$(priv grep -E '^[[:space:]]*mountpoint[[:space:]]*=' "$file" | tail -n 1 || true)"
    fi
    [ -z "$raw" ] && return 0
    raw="${raw%$'\r'}"
    val="$(printf '%s\n' "$raw" | sed -n 's/^[[:space:]]*mountpoint[[:space:]]*=[[:space:]]*"\([^"]*\)".*$/\1/p')"
    if [ -z "$val" ]; then
        val="$(printf '%s\n' "$raw" | sed -n "s/^[[:space:]]*mountpoint[[:space:]]*=[[:space:]]*'\\([^']*\\)'.*$/\\1/p")"
    fi
    if [ -z "$val" ]; then
        val="$(printf '%s\n' "$raw" | sed -n 's/^[[:space:]]*mountpoint[[:space:]]*=[[:space:]]*\([^#[:space:]]*\).*$/\1/p')"
    fi
    printf '%s' "$val"
}

find_cloud_fuse() {
    local found candidate
    if [ -n "$CLOUD_FUSE_BIN" ]; then
        if [ -x "$CLOUD_FUSE_BIN" ]; then
            printf '%s' "$CLOUD_FUSE_BIN"
            return 0
        fi
        return 1
    fi
    found="$(command -v cloud-fuse 2>/dev/null || true)"
    if [ -n "$found" ] && [ -x "$found" ]; then
        printf '%s' "$found"
        return 0
    fi
    for candidate in /usr/bin/cloud-fuse /usr/local/bin/cloud-fuse; do
        if [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

dc() {
    docker compose -f "$COMPOSE_FILE" --env-file "$SHARED_ENV" "$@"
}

tcp_port_open() {
    local port="$1" ps output
    if command -v nc >/dev/null 2>&1; then
        nc -z 127.0.0.1 "$port" >/dev/null 2>&1
        return $?
    fi
    for ps in powershell.exe powershell pwsh; do
        if command -v "$ps" >/dev/null 2>&1; then
            output="$("$ps" -NoProfile -NonInteractive -Command "(Test-NetConnection -ComputerName 127.0.0.1 -Port ${port}).TcpTestSucceeded" 2>/dev/null || true)"
            if printf '%s' "$output" | grep -qi 'true'; then
                return 0
            fi
            return 1
        fi
    done
    if command -v cmd.exe >/dev/null 2>&1; then
        MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' cmd.exe /c netstat -an 2>/dev/null \
            | grep -E "[.:]${port}[[:space:]]+.*LISTENING" >/dev/null 2>&1
        return $?
    fi
    return 1
}

wait_for_smb() {
    local since_ts="${1:-}"
    local port deadline
    port="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_PORT)"
    port="${port:-445}"
    deadline=$(( $(date +%s) + 300 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if tcp_port_open "$port"; then
            if [ -n "$since_ts" ]; then
                if docker logs --since "$since_ts" "$CONTAINER" 2>&1 | grep -q "smbd is listening on port 445"; then
                    return 0
                fi
            else
                if docker logs --since 300s "$CONTAINER" 2>&1 | grep -q "smbd is listening on port 445"; then
                    return 0
                fi
            fi
        fi
        sleep 1
    done
    echo "manage: timed out waiting for SMB on port $port" >&2
    return 1
}

# --- SMB mode (macOS/Windows) ---

windows_drive_of() {
    local mp="${1%$'\r'}"
    case "$mp" in
        [A-Za-z]:)
            printf '%s' "$mp"
            return 0
            ;;
    esac
    if [ "${#mp}" -eq 3 ]; then
        local tail3
        tail3="${mp#??}"
        if [ "$tail3" = "/" ] || [ "$tail3" = "\\" ]; then
            printf '%s' "${mp:0:2}"
            return 0
        fi
    fi
    return 1
}

windows_cmd() {
    if ! command -v cmd.exe >/dev/null 2>&1; then
        echo "manage: cmd.exe not found (Windows SMB mode requires Git Bash/MSYS/Cygwin)" >&2
        return 1
    fi
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' cmd.exe "$@"
}

is_mounted_windows() {
    local drive="$1"
    if command -v cmd.exe >/dev/null 2>&1; then
        MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' cmd.exe /c net use "$drive" >/dev/null 2>&1
    else
        [ -d "${drive}/" ]
    fi
}

select_env_files() {
    local target="${1:-all}" f
    ENV_FILES=()
    if [ "$target" = "all" ]; then
        if [ "${#ALL_ENVS[@]}" -gt 0 ]; then
            for f in "${ALL_ENVS[@]}"; do
                ENV_FILES+=("$f")
            done
        fi
    else
        if [ ! -f "$ACCOUNTS_DIR/$target.env" ]; then
            echo "manage: account env file not found: $ACCOUNTS_DIR/$target.env" >&2
            return 1
        fi
        ENV_FILES=("$ACCOUNTS_DIR/$target.env")
    fi
    if [ "${#ENV_FILES[@]}" -eq 0 ]; then
        echo "manage: no *.env files found in $ACCOUNTS_DIR" >&2
        return 1
    fi
    return 0
}

windows_process_mount() {
    local f="$1"
    local name share mp drive user pass unc
    name="$(basename "$f" .env)"
    share="$(read_env_var "$f" CLOUD_FUSE_SMB_SHARE)"
    mp="$(read_env_var "$f" CLOUD_FUSE_SMB_MOUNTPOINT)"
    share="${share:-$name}"
    if [ -z "$mp" ]; then
        echo "ERROR: [$name] CLOUD_FUSE_SMB_MOUNTPOINT is empty; set a Windows drive letter such as Z: in $f" >&2
        return 1
    fi
    if ! drive="$(windows_drive_of "$mp")"; then
        echo "ERROR: [$name] unsupported Windows mountpoint '$mp'; set CLOUD_FUSE_SMB_MOUNTPOINT to a drive letter such as Z: (UNC paths are not supported)" >&2
        return 1
    fi
    user="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_USER)"
    pass="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_PASSWORD)"
    if is_mounted_windows "$drive"; then
        echo "[$name] already mapped at $drive"
        return 0
    fi
    unc="\\\\127.0.0.1\\$share"
    NET_USE_ARGS=(net use "$drive" "$unc")
    if [ -n "$user" ]; then
        NET_USE_ARGS+=("/user:$user")
        if [ -n "$pass" ]; then
            NET_USE_ARGS+=("$pass")
        fi
    fi
    NET_USE_ARGS+=(/persistent:no)
    if ! windows_cmd /c "${NET_USE_ARGS[@]}"; then
        echo "ERROR: [$name] net use failed for $drive (//127.0.0.1/$share)" >&2
        return 1
    fi
    echo "[$name] mapped $drive -> //127.0.0.1:445/$share"
}

windows_process_unmount() {
    local f="$1"
    local name mp drive
    name="$(basename "$f" .env)"
    mp="$(read_env_var "$f" CLOUD_FUSE_SMB_MOUNTPOINT)"
    if [ -z "$mp" ]; then
        echo "ERROR: [$name] CLOUD_FUSE_SMB_MOUNTPOINT is empty" >&2
        return 1
    fi
    if ! drive="$(windows_drive_of "$mp")"; then
        echo "ERROR: [$name] unsupported Windows mountpoint '$mp'; expected a drive letter such as Z:" >&2
        return 1
    fi
    if is_mounted_windows "$drive"; then
        if ! windows_cmd /c net use "$drive" /delete /y; then
            echo "ERROR: [$name] net use /delete failed for $drive" >&2
            return 1
        fi
        echo "[$name] unmapped $drive"
    else
        echo "[$name] not mapped at $drive"
    fi
}

windows_mount() {
    local target="${1:-all}" port f rc=0
    port="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_PORT)"
    port="${port:-445}"
    if [ "$port" != "445" ]; then
        echo "manage: Windows SMB mounting only supports port 445; CLOUD_FUSE_SMB_PORT=$port cannot be used with net use" >&2
        return 1
    fi
    select_env_files "$target" || return 1
    for f in "${ENV_FILES[@]}"; do
        windows_process_mount "$f" || rc=1
    done
    return "$rc"
}

windows_unmount() {
    local target="${1:-all}" f rc=0
    select_env_files "$target" || return 1
    for f in "${ENV_FILES[@]}"; do
        windows_process_unmount "$f" || rc=1
    done
    return "$rc"
}

smb_mount() {
    local target="${1:-all}"
    case "$PLATFORM" in
        windows) windows_mount "$target" ;;
        darwin) "$MOUNT_SCRIPT" "$target" ;;
        *)
            echo "manage: SMB host mounting is not supported on this platform; use --mode direct on Linux" >&2
            return 1
            ;;
    esac
}

smb_unmount() {
    local target="${1:-all}"
    case "$PLATFORM" in
        windows) windows_unmount "$target" ;;
        darwin) "$MOUNT_SCRIPT" "$target" --unmount ;;
        *)
            echo "manage: SMB host mounting is not supported on this platform; use --mode direct on Linux" >&2
            return 1
            ;;
    esac
}

require_smb_host_platform() {
    if [ "$PLATFORM" = "linux" ]; then
        echo "manage: SMB host mounting is not supported on Linux; use --mode direct (native FUSE + systemd) instead" >&2
        exit 1
    fi
}

check_config() {
    local errors=0
    local count="${#ALL_ENVS[@]}"
    local seen_shares="" seen_accounts="" seen_mps=""
    local host_cfg="$HOME/.config/cloud-fuse"
    local smb_port

    if [ ! -f "$SHARED_ENV" ]; then
        echo "ERROR: missing shared env file: $SHARED_ENV" >&2
        errors=$((errors + 1))
    fi
    if [ "$count" -eq 0 ]; then
        echo "ERROR: no *.env files found in $ACCOUNTS_DIR" >&2
        return 1
    fi
    if [ "$count" -gt 10 ]; then
        echo "WARN: $count accounts configured (designed for up to 10 accounts per container; check memory/startup time)" >&2
    fi
    if [ "$PLATFORM" = "linux" ]; then
        echo "WARN: SMB host mounting is macOS/Windows only; on Linux use --mode direct" >&2
    fi

    smb_port="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_PORT)"
    smb_port="${smb_port:-445}"
    if [ "$PLATFORM" = "windows" ] && [ "$smb_port" != "445" ]; then
        echo "ERROR: Windows SMB mounting (net use) only supports port 445; CLOUD_FUSE_SMB_PORT=$smb_port" >&2
        errors=$((errors + 1))
    fi

    for f in "${ALL_ENVS[@]}"; do
        local name acct cid csec share mp share_lc acct_lc
        name="$(basename "$f" .env)"
        acct="$(read_env_var "$f" CLOUD_FUSE_ACCOUNT)"
        cid="$(read_env_var "$f" CLOUD_FUSE_CLIENT_ID)"
        csec="$(read_env_var "$f" CLOUD_FUSE_CLIENT_SECRET)"
        share="$(read_env_var "$f" CLOUD_FUSE_SMB_SHARE)"
        mp="$(read_env_var "$f" CLOUD_FUSE_SMB_MOUNTPOINT)"
        share="${share:-$name}"
        mp="${mp:-$HOME/GoogleDrive-$name}"
        share_lc="$(printf '%s' "$share" | tr '[:upper:]' '[:lower:]')"
        acct_lc="$(printf '%s' "$acct" | tr '[:upper:]' '[:lower:]')"

        if [ -z "$acct" ] || [ -z "$cid" ] || [ -z "$csec" ]; then
            echo "ERROR: [$name] missing CLOUD_FUSE_ACCOUNT, CLOUD_FUSE_CLIENT_ID, or CLOUD_FUSE_CLIENT_SECRET" >&2
            errors=$((errors + 1))
        fi
        case "$share_lc" in
            ""|global|homes|printers|'ipc$')
                echo "ERROR: [$name] invalid SMB share name '$share'" >&2
                errors=$((errors + 1))
                ;;
        esac
        if printf '%s\n' "$seen_shares" | grep -Fxq "$share_lc"; then
            echo "ERROR: [$name] duplicate SMB share '$share'" >&2
            errors=$((errors + 1))
        fi
        if [ -n "$acct_lc" ] && printf '%s\n' "$seen_accounts" | grep -Fxq "$acct_lc"; then
            echo "ERROR: [$name] duplicate account '$acct'" >&2
            errors=$((errors + 1))
        fi
        if printf '%s\n' "$seen_mps" | grep -Fxq "$mp"; then
            echo "ERROR: [$name] duplicate mountpoint '$mp'" >&2
            errors=$((errors + 1))
        fi
        if [ "$PLATFORM" = "windows" ] && ! windows_drive_of "$mp" >/dev/null; then
            echo "ERROR: [$name] Windows mountpoint '$mp' must be a drive letter such as Z:" >&2
            errors=$((errors + 1))
        fi
        seen_shares+=$'\n'"$share_lc"
        seen_accounts+=$'\n'"$acct_lc"
        seen_mps+=$'\n'"$mp"

        if [ -n "$acct" ]; then
            if [ ! -r "$host_cfg/licenses/$acct.jwt" ]; then
                echo "ERROR: [$name] missing license JWT: $host_cfg/licenses/$acct.jwt" >&2
                errors=$((errors + 1))
            fi
            if [ ! -r "$host_cfg/$acct/credentials.json" ]; then
                echo "ERROR: [$name] missing credentials.json: $host_cfg/$acct/credentials.json" >&2
                errors=$((errors + 1))
            fi
        fi

        local perms
        if [ "$(uname -s)" = "Darwin" ]; then
            perms="$(/usr/bin/stat -f '%Lp' "$f" 2>/dev/null || true)"
        else
            perms="$(stat -c '%a' "$f" 2>/dev/null || true)"
        fi
        if [ -n "$perms" ] && [ "$perms" != "600" ]; then
            echo "WARN: [$name] $f has mode $perms (recommend: chmod 600)" >&2
        fi
    done

    if [ "$errors" -eq 0 ]; then
        echo "check OK: $count account(s) validated (up to 10 supported without script changes)"
        return 0
    fi
    echo "check FAILED: $errors error(s) found" >&2
    return 1
}

# --- Direct Linux mode (native FUSE + systemd) ---

unit_active_state() {
    local unit="$1" state
    if ! command -v systemctl >/dev/null 2>&1; then
        printf 'n/a'
        return 0
    fi
    state="$(systemctl is-active "$unit" 2>/dev/null || true)"
    state="${state%$'\r'}"
    [ -z "$state" ] && state="unknown"
    printf '%s' "$state"
}

unit_enabled_state() {
    local unit="$1" state
    if ! command -v systemctl >/dev/null 2>&1; then
        printf 'n/a'
        return 0
    fi
    state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
    state="${state%$'\r'}"
    [ -z "$state" ] && state="unknown"
    printf '%s' "$state"
}

select_toml_accounts() {
    local target="${1:-all}" f
    SELECTED_ACCOUNTS=()
    if [ "$target" = "all" ]; then
        if [ "${#ALL_TOMLS[@]}" -gt 0 ]; then
            for f in "${ALL_TOMLS[@]}"; do
                SELECTED_ACCOUNTS+=("$(basename "$f" .toml)")
            done
        fi
    else
        if [ ! -f "$CONFIG_DIR/$target.toml" ]; then
            echo "manage: account config not found: $CONFIG_DIR/$target.toml" >&2
            return 1
        fi
        SELECTED_ACCOUNTS=("$target")
    fi
    if [ "${#SELECTED_ACCOUNTS[@]}" -eq 0 ]; then
        echo "manage: no *.toml accounts found in $CONFIG_DIR (run with sudo or as root if the directory is root-only)" >&2
        return 1
    fi
    return 0
}

direct_require_systemctl() {
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "manage: systemctl not found; direct mode requires systemd" >&2
        return 1
    fi
    return 0
}

direct_require_binary() {
    if [ -z "$CLOUD_FUSE_BIN" ]; then
        CLOUD_FUSE_BIN="$(find_cloud_fuse || true)"
    fi
    if [ -z "$CLOUD_FUSE_BIN" ]; then
        echo "manage: cloud-fuse binary not found on PATH or at /usr/bin/cloud-fuse" >&2
        return 1
    fi
    return 0
}

direct_list() {
    local f name mp active enabled unit
    if [ "${#ALL_TOMLS[@]}" -eq 0 ]; then
        echo "manage: no *.toml accounts found in $CONFIG_DIR (run with sudo or as root if the directory is root-only)" >&2
        return 0
    fi
    for f in "${ALL_TOMLS[@]}"; do
        name="$(basename "$f" .toml)"
        unit="cloud-fuse@$name.service"
        mp="$(read_toml_mountpoint "$f")"
        [ -z "$mp" ] && mp="(unknown)"
        active="$(unit_active_state "$unit")"
        enabled="$(unit_enabled_state "$unit")"
        printf "%-16s unit=%-32s mountpoint=%-28s active=%-10s enabled=%s\n" \
            "$name" "$unit" "$mp" "$active" "$enabled"
    done
}

check_direct_config() {
    local errors=0
    local count="${#ALL_TOMLS[@]}"
    local seen_mps="" f name mp

    if [ -z "$CLOUD_FUSE_BIN" ]; then
        CLOUD_FUSE_BIN="$(find_cloud_fuse || true)"
    fi
    if [ -z "$CLOUD_FUSE_BIN" ]; then
        echo "ERROR: cloud-fuse binary not found (looked on PATH and /usr/bin/cloud-fuse)" >&2
        errors=$((errors + 1))
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "ERROR: systemctl not found; direct mode requires systemd" >&2
        errors=$((errors + 1))
    fi
    if [ ! -d "$CONFIG_DIR" ]; then
        echo "ERROR: config directory not found: $CONFIG_DIR" >&2
        errors=$((errors + 1))
    elif [ ! -r "$CONFIG_DIR" ] || [ ! -x "$CONFIG_DIR" ]; then
        echo "WARN: config directory is not readable by the current user: $CONFIG_DIR (run with sudo or as root to manage accounts)" >&2
    fi
    if [ "$count" -eq 0 ]; then
        echo "ERROR: no *.toml files found in $CONFIG_DIR" >&2
        return 1
    fi

    for f in "${ALL_TOMLS[@]}"; do
        name="$(basename "$f" .toml)"
        if [ ! -r "$f" ] && ! is_root && ! command -v sudo >/dev/null 2>&1; then
            echo "ERROR: [$name] config file not readable: $f (run with sudo or as root)" >&2
            errors=$((errors + 1))
            continue
        fi
        mp="$(read_toml_mountpoint "$f")"
        if [ -z "$mp" ]; then
            if [ ! -r "$f" ] && ! is_root; then
                echo "ERROR: [$name] cannot read config file: $f (sudo failed or was denied)" >&2
            elif [ ! -f "$f" ]; then
                echo "ERROR: [$name] config file is not a regular file: $f" >&2
            else
                echo "ERROR: [$name] missing mountpoint = \"...\" in $f" >&2
            fi
            errors=$((errors + 1))
            continue
        fi
        case "$mp" in
            /*) ;;
            *)
                echo "ERROR: [$name] mountpoint must be an absolute path: $mp" >&2
                errors=$((errors + 1))
                ;;
        esac
        if printf '%s\n' "$seen_mps" | grep -Fxq "$mp"; then
            echo "ERROR: [$name] duplicate mountpoint '$mp'" >&2
            errors=$((errors + 1))
        fi
        seen_mps+=$'\n'"$mp"
    done

    if [ "$errors" -eq 0 ]; then
        echo "check OK: $count direct account(s) validated in $CONFIG_DIR"
        return 0
    fi
    echo "check FAILED: $errors error(s) found" >&2
    return 1
}

direct_status() {
    local target="${1:-all}" name unit active mp out
    direct_require_systemctl || return 1
    select_toml_accounts "$target" || return 1
    for name in "${SELECTED_ACCOUNTS[@]}"; do
        unit="cloud-fuse@$name.service"
        mp="$(read_toml_mountpoint "$CONFIG_DIR/$name.toml")"
        [ -z "$mp" ] && mp="(unknown)"
        active="$(unit_active_state "$unit")"
        printf "  %-14s unit=%s active=[%s] mountpoint=%s\n" "$name" "$unit" "$active" "$mp"
        if [ "$active" = "active" ]; then
            if [ -z "$CLOUD_FUSE_BIN" ]; then
                CLOUD_FUSE_BIN="$(find_cloud_fuse || true)"
            fi
            if [ -z "$CLOUD_FUSE_BIN" ]; then
                echo "    cloud-fuse binary not found; cannot query daemon status" >&2
            else
                out="$(priv "$CLOUD_FUSE_BIN" --config-dir "$CONFIG_DIR" --state-dir "$STATE_DIR" \
                    --runtime-dir "$RUNTIME_DIR" status "$name" 2>&1 || true)"
                if [ -n "$out" ]; then
                    printf '%s\n' "$out" | sed 's/^/    /'
                else
                    echo "    (no status output)"
                fi
            fi
        fi
    done
}

direct_up() {
    local target="${1:-all}" name unit rc=0
    direct_require_systemctl || return 1
    select_toml_accounts "$target" || return 1
    for name in "${SELECTED_ACCOUNTS[@]}"; do
        unit="cloud-fuse@$name.service"
        echo "Starting $unit"
        if ! priv systemctl enable --now "$unit"; then
            echo "ERROR: failed to start $unit" >&2
            rc=1
        fi
    done
    return "$rc"
}

direct_down() {
    local target="${1:-all}" name unit rc=0
    direct_require_systemctl || return 1
    select_toml_accounts "$target" || return 1
    for name in "${SELECTED_ACCOUNTS[@]}"; do
        unit="cloud-fuse@$name.service"
        echo "Stopping $unit"
        if ! priv systemctl stop "$unit"; then
            echo "ERROR: failed to stop $unit" >&2
            rc=1
        fi
    done
    return "$rc"
}

direct_restart() {
    local target="${1:-all}" name unit state rc=0
    direct_require_systemctl || return 1
    select_toml_accounts "$target" || return 1
    for name in "${SELECTED_ACCOUNTS[@]}"; do
        unit="cloud-fuse@$name.service"
        state="$(unit_active_state "$unit")"
        if [ "$state" = "active" ]; then
            echo "Restarting $unit"
            if ! priv systemctl restart "$unit"; then
                echo "ERROR: failed to restart $unit" >&2
                rc=1
            fi
        else
            echo "[$name] $unit is not active (state: $state); skipping (use up to start)"
        fi
    done
    return "$rc"
}

direct_mount_noop() {
    local target="${1:-all}"
    echo "direct mode: FUSE mounts follow the systemd service; no separate host mount is needed."
    if [ "$target" = "all" ]; then
        echo "Use './manage.sh up' to start and './manage.sh down' to stop the account services."
    else
        echo "Use './manage.sh up $target' to start and './manage.sh down $target' to stop cloud-fuse@$target.service."
    fi
    return 0
}

direct_auth() {
    local target="${1:-all}"
    if [ "$target" = "all" ] || [ ! -f "$CONFIG_DIR/$target.toml" ]; then
        echo "Usage: ./manage.sh auth <name>   (matches $CONFIG_DIR/<name>.toml)" >&2
        return 1
    fi
    direct_require_binary || return 1
    echo "Starting OAuth flow for $target (callback loopback; --no-browser prints the URL)"
    priv "$CLOUD_FUSE_BIN" --config-dir "$CONFIG_DIR" --state-dir "$STATE_DIR" \
        --runtime-dir "$RUNTIME_DIR" auth "$target" --no-browser
}

direct_logs() {
    local target="${1:-all}" name
    if ! command -v journalctl >/dev/null 2>&1; then
        echo "manage: journalctl not found; direct mode logs require systemd" >&2
        return 1
    fi
    select_toml_accounts "$target" || return 1
    JOURNAL_ARGS=()
    for name in "${SELECTED_ACCOUNTS[@]}"; do
        JOURNAL_ARGS+=(-u "cloud-fuse@$name.service")
    done
    priv journalctl "${JOURNAL_ARGS[@]}" -f
}

# --- Mode resolution and dispatch ---

shopt -s nullglob
ALL_ENVS=("$ACCOUNTS_DIR"/*.env)
ALL_TOMLS=("$CONFIG_DIR"/*.toml)

resolve_mode() {
    if [ "$MODE" = "smb" ] || [ "$MODE" = "direct" ]; then
        RESOLVED_MODE="$MODE"
        return 0
    fi
    case "$PLATFORM" in
        darwin|windows)
            RESOLVED_MODE="smb"
            ;;
        linux)
            local has_direct_layout=0
            if find_cloud_fuse >/dev/null 2>&1; then
                has_direct_layout=1
            fi
            if [ "${#ALL_TOMLS[@]}" -gt 0 ]; then
                has_direct_layout=1
            fi
            if [ -f /usr/lib/systemd/system/cloud-fuse@.service ] \
                || [ -f /lib/systemd/system/cloud-fuse@.service ] \
                || [ -f /etc/systemd/system/cloud-fuse@.service ]; then
                has_direct_layout=1
            fi
            if [ "${#ALL_ENVS[@]}" -eq 0 ] || [ "$has_direct_layout" -eq 1 ]; then
                RESOLVED_MODE="direct"
            else
                RESOLVED_MODE="smb"
            fi
            ;;
        *)
            if [ "${#ALL_ENVS[@]}" -eq 0 ]; then
                RESOLVED_MODE="direct"
            else
                RESOLVED_MODE="smb"
            fi
            ;;
    esac
}

resolve_mode

if [ "$RESOLVED_MODE" = "direct" ]; then
    if [ "$PLATFORM" != "linux" ]; then
        echo "manage: direct mode requires Linux (native FUSE + systemd); use --mode smb on $PLATFORM" >&2
        exit 2
    fi
    CLOUD_FUSE_BIN="$(find_cloud_fuse || true)"
    case "$CMD" in
        list)
            direct_list
            ;;
        check)
            check_direct_config
            ;;
        status)
            direct_status "$ARG"
            ;;
        up|start)
            direct_up "$ARG"
            ;;
        down|stop)
            direct_down "$ARG"
            ;;
        restart)
            direct_restart "$ARG"
            ;;
        mount|unmount)
            direct_mount_noop "$ARG"
            ;;
        logs)
            direct_logs "$ARG"
            ;;
        auth)
            direct_auth "$ARG"
            ;;
        *)
            usage >&2
            exit 1
            ;;
    esac
else
    case "$CMD" in
        list)
            port="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_SMB_PORT)"
            port="${port:-445}"
            if [ "${#ALL_ENVS[@]}" -gt 0 ]; then
                for f in "${ALL_ENVS[@]}"; do
                    name="$(basename "$f" .env)"
                    acct="$(read_env_var "$f" CLOUD_FUSE_ACCOUNT)"
                    share="$(read_env_var "$f" CLOUD_FUSE_SMB_SHARE)"
                    mp="$(read_env_var "$f" CLOUD_FUSE_SMB_MOUNTPOINT)"
                    printf "%-12s account=%-28s share=//127.0.0.1:%s/%-14s mp=%s\n" \
                        "$name" "$acct" "$port" "${share:-$name}" "${mp:-$HOME/GoogleDrive-$name}"
                done
            fi
            ;;
        status)
            cstatus="$(dc ps --format '{{.Status}}' 2>/dev/null | head -n 1 || true)"
            [ -z "$cstatus" ] && cstatus="not running"
            echo "container: $CONTAINER [$cstatus]"
            if [ "${#ALL_ENVS[@]}" -gt 0 ]; then
                for f in "${ALL_ENVS[@]}"; do
                    name="$(basename "$f" .env)"
                    acct="$(read_env_var "$f" CLOUD_FUSE_ACCOUNT)"
                    share="$(read_env_var "$f" CLOUD_FUSE_SMB_SHARE)"
                    mp="$(read_env_var "$f" CLOUD_FUSE_SMB_MOUNTPOINT)"
                    share="${share:-$name}"
                    mp="${mp:-$HOME/GoogleDrive-$name}"
                    mstatus="unmounted"
                    if [ "$PLATFORM" = "windows" ]; then
                        drive=""
                        if drive="$(windows_drive_of "$mp")"; then
                            if is_mounted_windows "$drive"; then
                                mstatus="mapped"
                            else
                                mstatus="unmapped"
                            fi
                        else
                            mstatus="invalid-mountpoint"
                        fi
                    elif mount | grep -Fq " on $mp (smbfs"; then
                        mstatus="mounted"
                    fi
                    dstate="unknown"
                    if [ "$cstatus" != "not running" ]; then
                        dstate="$(docker exec "$CONTAINER" /usr/local/bin/cloud-fuse \
                            --config-dir /config --state-dir /var/lib/cloud-fuse \
                            --runtime-dir /run/cloud-fuse status "$acct" 2>/dev/null \
                            | awk -F': ' '/^state:/{print $2; exit}' || true)"
                        [ -z "$dstate" ] && dstate="unknown"
                    fi
                    printf "  %-10s share=%-14s daemon=[%s] mount=[%s] (%s)\n" \
                        "$name" "$share" "$dstate" "$mstatus" "$mp"
                done
            fi
            ;;
        check)
            check_config
            ;;
        up|start)
            require_smb_host_platform
            check_config
            started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            dc up -d
            wait_for_smb "$started_at"
            smb_mount all
            ;;
        down|stop)
            require_smb_host_platform
            smb_unmount all || true
            dc down
            ;;
        restart)
            require_smb_host_platform
            check_config
            started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            smb_unmount all || true
            dc restart
            wait_for_smb "$started_at"
            smb_mount all
            ;;
        logs)
            dc logs -f
            ;;
        auth)
            if [ "$ARG" = "all" ] || [ ! -f "$ACCOUNTS_DIR/$ARG.env" ]; then
                echo "Usage: ./manage.sh auth <name>   (matching accounts/<name>.env)" >&2
                exit 1
            fi
            acct="$(read_env_var "$ACCOUNTS_DIR/$ARG.env" CLOUD_FUSE_ACCOUNT)"
            oauth_port="$(read_env_var "$SHARED_ENV" CLOUD_FUSE_OAUTH_PORT)"
            oauth_port="${oauth_port:-8765}"
            echo "Starting OAuth flow for $acct (callback http://127.0.0.1:${oauth_port}/)"
            docker exec -it "$CONTAINER" /usr/local/bin/cloud-fuse \
                --config-dir /config --state-dir /var/lib/cloud-fuse \
                --runtime-dir /run/cloud-fuse auth "$acct" \
                --listen "0.0.0.0:${oauth_port}" --no-browser
            ;;
        mount)
            require_smb_host_platform
            smb_mount "$ARG"
            ;;
        unmount)
            require_smb_host_platform
            smb_unmount "$ARG"
            ;;
        *)
            usage >&2
            exit 1
            ;;
    esac
fi
