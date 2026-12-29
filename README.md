# my-avbroot-setup

Personal Nushell tooling for building and automatically publishing verified, module-injected GrapheneOS OTAs with [avbroot](https://github.com/chenxiaolong/avbroot), [afsr](https://github.com/chenxiaolong/afsr), and [Custota](https://github.com/chenxiaolong/Custota).

## Requirements

* Linux host (tested on Fedora Kinoite and Arch Linux)
* [Nushell](https://www.nushell.sh/) (`>= 0.117`)
* `avbroot`, `afsr`, `custota-tool` in `PATH`
* `curl`, `unzip`, `flock`, `ssh-keygen`, `df`, `mktemp`, `systemd-run`, `nice`, `ionice`
* `ksud` in `PATH` only when using KernelSU LKM mode

Optional environment variables (stored in gitignored `.env`, mode `600`):

* `PASS_AVB_ENV_VAR` (required for builds)
* `PASS_OTA_ENV_VAR` (required for builds)
* `GH_TOKEN` (optional, authenticates GitHub API tag lookups and downloads)
* `TCE_MODULE` (path to local TCE release zip when building with `tce`)

## Layout

* `ota.nu`: single CLI entrypoint (`build`, `auto`, `check`, `tick`, `status`, `clean`, `profiles`)
* `ota-build.toml`: global resource/temp settings, per-device module lists, and named build profiles
* `lib/config.nu`: TOML config loading, `device/<user>/<device>/` discovery, release checks, zip helpers
* `lib/fs.nu`: `afsr` metadata parsing, SELinux `file_contexts` matching, lossless append-only `[[entries]]` updates, init `.rc` writer
* `lib/modules.nu`: official module download/cache, multi-key SSH signature verification (ed25519 + ecdsa-sha2-nistp521), injection for `alterinstaller`, `bcr`, `custota`, `msd`, `oemunlockonboot`, and `tce`
* `lib/kernel.nu`: optional AnyKernel3 zip, custom kernel/dtbo, and KernelSU (`gki` / `lkm`) preparation
* `lib/sys.nu`: logging, `/dev/shm` tmpfs selection with disk fallback, post-boot uptime backoff, `flock` state locking, crash-leftover cleanup, T3 failure notifications

Keys and outputs:

```text
device/<user>/<device>/{avb.key,ota.key,ota.crt}
official/<device>/{avb_pkmd.bin,ota.crt}
ota/<user>/<device>/<device>-ota_update-<version>.<timestamp>[...].zip{,.csig}
ota/<user>/<device>/<device>.json
state/ota/{state.json,run.lock,state.lock,logs/,tmp/}
```

## Usage

List configured profiles (replaces legacy per-device wrapper scripts):

```nu
./ota.nu profiles
```

Build a single OTA using a profile or explicit flags:

```nu
./ota.nu build --profile caiman_gos --input path/to/caiman-ota_update-<ver>.zip
./ota.nu build --profile caiman_gos_magisk --input ota.zip --magisk Magisk.apk
./ota.nu build --device panther --user daniel --input ota.zip --modules custota,bcr
```

Automation and inspection:

```nu
./ota.nu check --json          # cheap check; emits {status, checkedAt, targets, detail}
./ota.nu tick --notify-thread <thread-id>
./ota.nu auto --retry-failed   # runs under kernel flock with boot deferral + debris cleanup
./ota.nu status                # JSON snapshot of pairs, built versions, lock, and state
./ota.nu clean                 # removes stale temp workdirs and orphaned partial zip artifacts
```

## Performance and Reliability Design

* **Single stock verification**: `auto` runs `avbroot ota verify` once per device and shares the verified stock OTA across all users for that device (`patch-single-ota` receives `skip_verify: true`).
* **tmpfs-first working directories**: workdirs default to `/dev/shm` when free space meets `settings.min_tmpfs_gib` (`10` GiB) and fall back to `state/ota/tmp/`. The stock zip is only placed on tmpfs when free space meets `settings.min_stock_tmpfs_gib` (`12` GiB).
* **Incremental cleanup**: `vendor/`, `vendor_boot/`, and `system/` unpacked trees and `raw.img` files are deleted immediately after each partition packs into `images/*.img`, and `images/` is deleted immediately after `avbroot ota patch` before `custota-tool gen-csig` runs.
* **Bounded CPU, I/O, and boot deferral**: heavy commands run under `nice -n 19`, `ionice -c idle`, and `RAYON_NUM_THREADS=4` (and `CPUQuota=400%` when launched via `systemd-run --user`). `auto` sleeps until `/proc/uptime` reaches `settings.min_uptime_sec` (`300`s) so post-reboot load settles first.
* **Crash debris cleanup**: holding `run.lock` at the start of `auto` (or via `./ota.nu clean`) removes stale `ota-work-*`/`tmp*`/`stock-*` paths in `state/ota/tmp/`, `my-avbroot-setup-*` paths in `/dev/shm`, and orphaned partial files matching `*.zip[A-Za-z0-9]{6}`, `*.part`, or `*.tmp` under `ota/` without touching completed `*.zip` or `*.zip.csig` artifacts.
* **Lossless metadata updates**: `lib/fs.nu` parses `fs_metadata.toml` to inherit timestamps/ownership and only appends newly added `[[entries]]` tables, leaving existing `afsr` entries byte-for-byte intact.

## Configuration

All defaults live in `[settings]` inside `ota-build.toml`:

| Key | Default | Purpose |
| --- | --- | --- |
| `keep_builds` | `2` | Newest OTA/csig pairs retained per user/device |
| `min_uptime_sec` | `300` | Post-boot deferral before `auto` starts heavy work |
| `rayon_threads` | `4` | `RAYON_NUM_THREADS` cap for `avbroot` |
| `nice` | `19` | Process nice level for heavy commands |
| `ionice_class` | `"idle"` | I/O scheduler class (`idle`, `best-effort`, `realtime`) |
| `cpu_quota` | `"400%"` | systemd `CPUQuota` for detached `tick` workers |
| `tmpfs_dir` | `"/dev/shm"` | Preferred RAM-backed temp root |
| `min_tmpfs_gib` | `10` | Minimum free tmpfs for unpacked partition workdir |
| `min_stock_tmpfs_gib` | `12` | Minimum free tmpfs for downloaded stock OTA zip |

## License

Licensed under GPLv3. See [`LICENSE`](./LICENSE).
