# my-avbroot-setup

Personal Nushell tooling for building and automatically publishing verified, module-injected GrapheneOS OTAs with [avbroot](https://github.com/chenxiaolong/avbroot), [afsr](https://github.com/chenxiaolong/afsr), and [Custota](https://github.com/chenxiaolong/Custota).

## Requirements

* Linux host (tested on Fedora Kinoite and Arch Linux)
* [Nushell](https://www.nushell.sh/) (`>= 0.117`)
* `avbroot`, `afsr`, `custota-tool` in `PATH`
* `curl`, `unzip`, `flock`, `ssh-keygen`, `df`, `mktemp`, `systemd-run`, `nice`, `ionice`
* `ksud` in `PATH` only when using KernelSU LKM mode

Optional environment variables (stored in gitignored `.env`, mode `600`, or prompted interactively when running `./ota.nu build` in a terminal):

* `PASS_AVB_ENV_VAR` (AVB signing key passphrase)
* `PASS_OTA_ENV_VAR` (OTA signing key passphrase)

No GitHub token (`GH_TOKEN`) is required: GitHub release modules resolve their latest tag via the `/releases/latest` redirect without hitting the REST API rate limit.

## Nix

A self-contained flake packages `ota` (wrapping `ota.nu`, `lib/`, `config.toml`, `nushell`, `avbroot`, `afsr`, `custota-tool`, and runtime CLI tools on `PATH`):

```bash
nix run . -- --help
nix build .#default          # ./result/bin/ota
nix develop                  # shell with all runtime tools
```

When invoked from `/nix/store`, `ota` defaults `--repo` to `$OTA_REPO` or the current working directory (never writing into `/nix/store`) and falls back to the packaged `config.toml` if the repo does not have one yet. `overlays.default` exports `afsr`, `custota-tool`, and `my-avbroot-setup`.

## Layout

* `ota.nu`: single CLI entrypoint (`build`, `profile new`, `auto`, `check`, `tick`, `status`, `clean`, `profiles`, `modules`)
* `flake.nix` / `package.nix`: Nix flake, overlay, devShell, and wrapped `ota` binary
* `config.toml`: global resource/temp settings, declarative `[modules.*]` sources, per-device module lists, and named build profiles
* `lib/config.nu`: TOML config loading, `device/<user>/<device>/` discovery, release checks, zip helpers
* `lib/fs.nu`: `afsr` metadata parsing, SELinux `file_contexts` matching, lossless append-only `[[entries]]` updates, init `.rc` writer
* `lib/modules.nu`: declarative rootless module resolution (`github`, `zip`, `glob`, `url`), multi-key SSH signature verification (ed25519 + ecdsa-sha2-nistp521), and injection
* `lib/kernel.nu`: optional AnyKernel3 zip, custom kernel/dtbo, and KernelSU (`gki` / `lkm`) preparation
* `lib/sys.nu`: `or-default` interactive helper, logging, `/dev/shm` tmpfs selection with disk fallback, post-boot uptime backoff, `flock` state locking, crash-leftover cleanup, T3 failure notifications

Keys and outputs:

```text
device/<user>/<device>/{avb.key,ota.key,ota.crt}
official/<device>/{avb_pkmd.bin,ota.crt}
ota/<user>/<device>/<device>-ota_update-<version>.<timestamp>[...].zip{,.csig}
ota/<user>/<device>/<device>.json
state/ota/{state.json,run.lock,state.lock,logs/,tmp/}
```

## Usage

Run `./ota.nu` with no arguments in a terminal for an interactive picker, or call subcommands directly:

```nu
./ota.nu profile new           # interactively create and save a profile in config.toml
./ota.nu profiles              # list configured build profiles
./ota.nu modules               # list configured rootless module sources
./ota.nu build                 # interactive build (pick/create profile, OTA, modules, passphrases)
./ota.nu build --profile caiman_gos --input path/to/caiman-ota_update-<ver>.zip
./ota.nu build --profile caiman_gos_magisk --input ota.zip --magisk Magisk.apk
./ota.nu build --device panther --user daniel --input ota.zip --modules custota,bcr
./ota.nu build --profile caiman_gos --input ota.zip --module-zip tce=/path/to/TCE.zip
```

Automation and inspection (never prompts interactively):

```nu
./ota.nu check --json          # cheap check; emits {status, checkedAt, targets, detail}
./ota.nu tick --notify-thread <thread-id>
./ota.nu auto --retry-failed   # runs under kernel flock with boot deferral + debris cleanup
./ota.nu status                # JSON snapshot of pairs, built versions, lock, and state
./ota.nu clean                 # removes stale temp workdirs and orphaned partial zip artifacts
```

## Declarative Module Sources (`config.toml`)

Every rootless module lives under `[modules.<name>]` in `config.toml`:

```toml
[modules.custota]
default = true
verify_ssh = true
selinux = true
source = { github = "chenxiaolong/Custota", prefix = "Custota" } # optional: tag = "v6.13"

[modules.tce]
default = false
selinux = true
source = { glob = "module/TCE-*-release.zip" } # picks newest matching local zip
```

Supported `source` forms:

* `{ github = "owner/repo", prefix = "AssetPrefix" }` (optional `tag`, `asset`, `sha256`)
* `{ zip = "path/to/module.zip" }` (optional `sig`, `sha256`)
* `{ glob = "module/Name-*-release.zip" }` (picks newest match by modified time)
* `{ url = "https://.../module.zip" }` (optional `filename`, `sig_url`, `sha256`)

Pass `--module-zip <name>=<path>` to override any module's zip path for a single build.

## Performance and Reliability Design

* **Single stock verification**: `auto` runs `avbroot ota verify` once per device and shares the verified stock OTA across all users for that device (`skip_verify: true`).
* **tmpfs-first working directories**: workdirs default to `/dev/shm` when free space meets `settings.min_tmpfs_gib` (`10` GiB) and fall back to `state/ota/tmp/`. The stock zip is only placed on tmpfs when free space meets `settings.min_stock_tmpfs_gib` (`12` GiB).
* **Incremental cleanup**: `vendor/`, `vendor_boot/`, and `system/` unpacked trees and `raw.img` files are deleted immediately after each partition packs into `images/*.img`, and `images/` is deleted immediately after `avbroot ota patch` before `custota-tool gen-csig` runs.
* **Bounded CPU, I/O, and boot deferral**: heavy commands run under `nice -n 19`, `ionice -c idle`, and `RAYON_NUM_THREADS=4` (and `CPUQuota=400%` when launched via `systemd-run --user`). `auto` sleeps until `/proc/uptime` reaches `settings.min_uptime_sec` (`300`s) so post-reboot load settles first.
* **Crash debris cleanup**: holding `run.lock` at the start of `auto` (or via `./ota.nu clean`) removes stale `ota-work-*`/`tmp*`/`stock-*` paths in `state/ota/tmp/`, `my-avbroot-setup-*` paths in `/dev/shm`, and orphaned partial files matching `*.zip[A-Za-z0-9]{6}`, `*.part`, or `*.tmp` under `ota/` without touching completed `*.zip` or `*.zip.csig` artifacts.
* **Lossless metadata updates**: `lib/fs.nu` parses `fs_metadata.toml` to inherit timestamps/ownership and only appends newly added `[[entries]]` tables, leaving existing `afsr` entries byte-for-byte intact.

## License

Licensed under GPLv3. See [`LICENSE`](./LICENSE).
