# Multi-account Cloud Fuse manager

`manage.sh` manages multiple Cloud Fuse accounts on three host platforms:

| Platform | Default mode | How accounts are configured | How shares are mounted |
|----------|--------------|-----------------------------|------------------------|
| macOS | `smb` | `.env` + `accounts/*.env` | One Docker Samba container; shares mounted with `macos-mount.sh` (`mount_smbfs`) |
| Windows (Git Bash / MSYS2 / Cygwin) | `smb` | `.env` + `accounts/*.env` | Same Docker Samba container; shares mapped with `net use` to drive letters |
| Linux | `direct` | `/etc/cloud-fuse/<account>.toml` | Native FUSE daemons via `cloud-fuse@<account>.service` |

`--mode auto|smb|direct` defaults to `auto`: macOS and Windows select `smb`;
Linux selects `direct` when there are no `accounts/*.env` files or when the
native `cloud-fuse`/systemd layout is present (`cloud-fuse` binary, systemd
template unit, or `*.toml` configs), otherwise `smb`. Use `--mode` to override.

## Layout (shared SMB stack)

| Path | Purpose |
|------|---------|
| `docker-compose.yml` | Single-container multi-share stack (`name: cloud-fuse-desktop`) |
| `.env.example` | Shared SMB/OAuth server settings — copy to `.env` (`chmod 600`) |
| `accounts/example.env.template` | Per-account template — copy to `accounts/<slug>.env` |
| `serve-multi-smb.sh` | Container entrypoint: starts one daemon per account, writes `smb.conf`, starts one `smbd` |
| `manage.sh` | Multi-platform lifecycle helper (`list`, `check`, `status`, `up`/`start`, `down`/`stop`, `restart`, `logs`, `auth`, `mount`, `unmount`) |
| `macos-mount.sh` | macOS: mounts/unmounts shares in `accounts/*.env`, or one account |
| `macos-install-automount.sh` | macOS: installs the `local.cloud-fuse.mount` LaunchAgent (login + every 60 s) |

`.env` and `accounts/*.env` contain OAuth client secrets and are gitignored.
Host credentials and licenses stay outside the repo:

- `~/.config/cloud-fuse/licenses/<account>.jwt`
- `~/.config/cloud-fuse/<account>/credentials.json`

## macOS SMB stack (one container, one Samba, many shares)

This mode runs several Google Drive accounts from **one** privileged Docker
container and **one** Samba (`smbd`) on port 445. Each file in `accounts/*.env`
starts its own `cloud-fuse serve` daemon at `/mnt/<slug>` and is exported as a
separate SMB share, so macOS can mount every account at once (e.g.
`~/GoogleDrive` and `~/GoogleDrive-work`) without editing the compose file when
adding an account.

It uses the published `utarn/cloud-fuse:smb` image. The image also contains
`/usr/local/bin/serve-multi-smb.sh`; the compose file bind-mounts this
directory's copy so local script changes apply without rebuilding.

Requires Docker Desktop or OrbStack on macOS with `/dev/fuse` available and
macOS *File Sharing* disabled (it also binds port 445).

```bash
cd docker/multi-account
cp .env.example .env              # choose an SMB password, then chmod 600 .env
cp accounts/example.env.template accounts/personal.env
chmod 600 accounts/personal.env   # fill account, share, mountpoint, OAuth client
./manage.sh check                 # validate config, licenses and credentials
./manage.sh up
./macos-install-automount.sh      # optional: mount at login / every 60 s
```

`./manage.sh` reads `.env` and `accounts/*.env` from its own directory. If you
prefer to keep secrets outside a checkout, copy these files to a deployment
directory such as `~/cloud-fuse-deployment` and run them there; the scripts
resolve their paths relative to their directory.

## Windows SMB stack (Git Bash / MSYS2 / Cygwin)

The same Docker Samba container and `.env` / `accounts/*.env` files work on
Windows. Requirements:

- Docker Desktop for Windows with Linux containers.
- Git Bash, MSYS2, or Cygwin (the script invokes `cmd.exe` for `net use`).
- `CLOUD_FUSE_SMB_PORT` must be `445`: `net use` cannot target a custom port.
- Each account's `CLOUD_FUSE_SMB_MOUNTPOINT` must be an unused Windows drive
  letter such as `Z:` (a trailing slash is accepted and normalized). UNC paths
  and POSIX paths are rejected with a clear error.

`./manage.sh mount [slug|all]` maps each share with:

```
cmd.exe /c net use Z: \\127.0.0.1\<share> /user:<user> <password> /persistent:no
```

`unmount` runs `net use Z: /delete /y`. Mount status is checked with
`cmd.exe /c net use Z:`. Readiness checks use `nc` when available, otherwise
PowerShell `Test-NetConnection`, then `cmd.exe netstat`, with the same 300 s
timeout.

```bash
cd /c/path/to/docker/multi-account
cp .env.example .env
cp accounts/example.env.template accounts/personal.env
# set CLOUD_FUSE_SMB_MOUNTPOINT=Z: (and Y: for a second account)
chmod 600 .env accounts/personal.env
./manage.sh --mode smb check
./manage.sh --mode smb up
```

## Linux direct mode (native FUSE + systemd)

On Linux, the script manages the existing native layout instead of Docker:

- Account configs: `/etc/cloud-fuse/<account>.toml` (root-owned, mode `0600`).
  The account name is the file stem; each config contains a line
  `mountpoint = "/..."`.
- One systemd instance per account: `cloud-fuse@<account>.service`.
- Defaults: state `/var/lib/cloud-fuse`, runtime `/run/cloud-fuse`, binary
  `cloud-fuse` resolved via `PATH` or `/usr/bin/cloud-fuse` (override with
  `CLOUD_FUSE_BIN` if needed).
- Override directories with `--config-dir`, `--state-dir`, `--runtime-dir`.

Configure each account once with `--no-enable`, then let `manage.sh` start the
units together:

```bash
sudo install -d -o root -g root -m 0755 /mnt/personal /mnt/work

# One config per account (replace the placeholder OAuth values via sudoedit)
sudo cloud-fuse setup personal \
  --mountpoint /mnt/personal \
  --client-id 'REPLACE_ME' --client-secret 'REPLACE_ME' --no-enable
sudo cloud-fuse setup work \
  --mountpoint /mnt/work \
  --client-id 'REPLACE_ME' --client-secret 'REPLACE_ME' --no-enable

sudoedit /etc/cloud-fuse/personal.toml
sudoedit /etc/cloud-fuse/work.toml

cd docker/multi-account
./manage.sh list                  # account, mountpoint, systemd active/enabled
./manage.sh check                 # binary, systemctl, TOML mountpoints
./manage.sh auth personal         # cloud-fuse ... auth personal --no-browser
./manage.sh up                    # systemctl enable --now for every account
./manage.sh status                # systemd state + `cloud-fuse status`
```

`manage.sh` uses `sudo` transparently when `EUID != 0` for privileged commands
(`systemctl` start/stop/restart/enable, `cloud-fuse status`/`auth`, journal
logs). If `sudo` fails, it prints a clear error. Run `list`/`check` as root (or
with `sudo`) if the config directory itself is not readable. No network access
is required for `check`.

Direct-mode commands:

```bash
./manage.sh list [name|all]
./manage.sh check
./manage.sh status [name|all]     # active units also run `cloud-fuse status <name>`
./manage.sh up [name|all]         # alias: start (systemctl enable --now)
./manage.sh down [name|all]       # alias: stop
./manage.sh restart [name|all]    # restarts active selected units; default all
./manage.sh logs [name|all]       # journalctl -u cloud-fuse@<name>.service -f
./manage.sh auth <name>           # cloud-fuse --config-dir ... auth <name> --no-browser
./manage.sh mount [name|all]      # no-op: FUSE mount follows the systemd unit
./manage.sh unmount [name|all]    # no-op: use down to stop the unit
```

`mount`/`unmount` are deliberate no-ops in direct mode because the FUSE mount
exists exactly while `cloud-fuse@<account>.service` is running.

Explicit SMB mode on Linux is rejected for host mount operations with an error
recommending `--mode direct`.

## Commands (SMB mode)

Run from this directory (or your copy of it):

```bash
./manage.sh list              # accounts, share names and mountpoints
./manage.sh check             # pre-flight validation before any restart
./manage.sh status            # container, per-account daemon state, host mounts
./manage.sh up                # validate, start/recreate, wait for SMB, mount all
./manage.sh restart           # validate, unmount, restart, wait, mount all
./manage.sh down              # unmount all and stop the container (keeps volume)
./manage.sh logs              # follow container logs
./manage.sh auth <slug>       # interactive OAuth re-auth on 127.0.0.1:8765
./manage.sh mount [slug|all]
./manage.sh unmount [slug|all]
```

`up`/`down` accept optional `start`/`stop` aliases; `up`, `down`, and
`restart` act on all accounts in SMB mode.

## Adding another SMB account

1. Put `~/.config/cloud-fuse/licenses/<account>.jwt` and
   `~/.config/cloud-fuse/<account>/credentials.json` in place (`0600`).
2. Copy `accounts/example.env.template` to `accounts/<slug>.env`
   (`chmod 600`) and set a unique `CLOUD_FUSE_SMB_SHARE`, a unique absolute
   `CLOUD_FUSE_SMB_MOUNTPOINT` (a drive letter such as `Z:` on Windows), and the
   account's OAuth credentials. `CLOUD_FUSE_ACCOUNT` must also be unique across
   `accounts/*.env`.
3. Run `./manage.sh check && ./manage.sh restart`. The restart briefly
   reconnects every account's share; no compose or entrypoint edit is needed.

The scripts are designed for up to ~10 accounts in one container; `check`
warns above that. Startup is sequential (each daemon must mount before the
next starts) and `up`/`restart` wait up to 300 s for Samba readiness.

## Samba settings for macOS

Every generated share uses:

- `vfs objects = catia fruit streams_xattr`
- `fruit:encoding = native` and `mangled names = no` so Google Drive names
  with Thai text, `:` or a trailing `.` are not shown as 8.3 aliases
- `fruit:aapl = yes`, `fruit:metadata = stream`, `fruit:posix_rename = yes`
- `create mask = 0644`, `directory mask = 0755`, and the configured SMB user
  (guest access is disabled when `CLOUD_FUSE_SMB_USER` is set)

The mount helper uses `mount_smbfs` because Finder's *Connect to Server* uses
the kernel SMB client and cannot mount a share served by the same Mac through
Docker Desktop. `macos-install-automount.sh` installs a LaunchAgent that runs
`macos-mount.sh` at login and every 60 seconds; each share is skipped while
Samba is not listening yet.

## Credentials and safety notes

- `serve-multi-smb.sh` copies `~/.config/cloud-fuse/<account>/credentials.json`
  into the container state only when the volume has no copy or the host copy is
  newer (`-nt`), so refreshed tokens inside the volume are preserved across
  restarts.
- Never commit or print `.env`, `accounts/*.env`, `credentials.json` or JWT
  files. `manage.sh` never echoes passwords; `net use` errors omit credentials.
- `manage.sh down` keeps the `cloud-fuse-desktop_cloud-fuse-state` volume.
  Do not run `docker compose down -v` unless you intend to wipe all cached
  state, metadata databases and refreshed credentials.
- To remove an SMB account, unmount its share while its `accounts/<slug>.env`
  still exists, move that file aside, then `./manage.sh restart`. Cloud files
  are never deleted by removing a local account. On Linux direct mode, remove
  the systemd unit and TOML config after stopping it.

## Troubleshooting

| Symptom | Check |
|---------|-------|
| Port 445 already in use | `lsof -nP -iTCP:445 -sTCP:LISTEN`; disable macOS File Sharing |
| Container exits on start | `./manage.sh check` and `./manage.sh logs` (missing JWT/credentials, duplicate share/account, bad `.env`) |
| 8.3 names like `C4NDJO~U` | `docker exec cloud-fuse-desktop-cloud-fuse-1 testparm -s` must show `fruit:encoding = native` and `mangled names = no` |
| `daemon=[needs-reauth]` | `./manage.sh auth <slug>` and open `http://127.0.0.1:8765/` |
| Mount missing | `./manage.sh mount all`; log at `~/Library/Logs/cloud-fuse-mount.log` |
| Stale mount after a restart | `./manage.sh unmount all` (or `diskutil unmount force <mp>`) then `./manage.sh restart` |
| Windows mountpoint rejected | Set `CLOUD_FUSE_SMB_MOUNTPOINT` to a free drive letter like `Z:` and `CLOUD_FUSE_SMB_PORT=445` |
| Linux `check` says no accounts | Run with `sudo` or pass `--config-dir`; configs live at `/etc/cloud-fuse/<account>.toml` |
| Direct status empty | `sudo ./manage.sh status <name>`; active units call `cloud-fuse status` with the configured dirs |
