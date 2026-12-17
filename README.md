### NOTICE

I'm rewriting docs. Most of `patch.py` functions the same as https://github.com/chenxiaolong/my-avbroot-setup, but please read `patch.py` and `*.sh` before you run any commands here.

# My avbroot setup

This repo describes my personal setup for modifying the OS on my Android devices.

Unlike the norm in the Android modding community, I do not use runtime modifications and instead, prefer to modify the Android image directly. This eliminates the need for privileged code to live on writable storage and avoids giving potential malware a place to persist.

This repo includes the script I use for modifying Android OTAs. Folks should probably not use the script as-is and instead, adapt it to their needs.

## Requirements

* Host must run Linux **or** an Android device must be connected via `adb`
    * Needed for running statically-linked Android executables used for SELinux patching
* python3
* [avbroot](https://github.com/chenxiaolong/avbroot) (>= version 3.12.0)
* [afsr](https://github.com/chenxiaolong/afsr) (>= version 2.0.0)
* [Custota](https://github.com/chenxiaolong/Custota) (>= version 5.2)
* [MSD](https://github.com/chenxiaolong/MSD) (>= version 1.8)
* [BCR](https://github.com/chenxiaolong/BCR) (>= version 1.65)
* [OEMUnlockOnBoot](https://github.com/chenxiaolong/OEMUnlockOnBoot) (>= version 1.1)
* [AlterInstaller](https://github.com/chenxiaolong/AlterInstaller) (>= version 2.0)

The `avbroot`, `afsr`, `custota-tool`, and, when using KernelSU LKM mode, `ksud` commands must exist in `PATH`.
Set `GH_TOKEN` if you want authenticated GitHub API requests when `make_ota.py` downloads official modules.

## Usage

Install the required Python dependencies. This can also be done inside a venv or by installing the packages from your Linux distro's package manager.

```bash
pip install -r requirements.txt
```

The high-level CLI handles extracting verification material, downloading the official modules, preparing optional kernel/Magisk/KernelSU images, and then invoking `patch.py`:

```bash
PASS_AVB_ENV_VAR=... PASS_OTA_ENV_VAR=... \
python3 make_ota.py \
    --device caiman \
    --input ota.zip \
    --modules custota,msd,bcr,oemunlockonboot,alterinstaller,tce \
    --module-tce TCE-<version>-release.zip
```

If `--modules` is omitted, all official modules are included. Use a
comma-separated allowlist to select only the modules to inject.

By default, `make_ota.py` expects keys at:

```text
device/<device>/avb.key
device/<device>/ota.key
device/<device>/ota.crt
```

Pass `--user <user>` to use per-user signing keys and output directories:

```text
device/<user>/<device>/{avb.key,ota.key,ota.crt}
official/<device>/{avb_pkmd.bin,ota.crt}
```

`official/<device>/` pins the official GrapheneOS verification material used to
verify stock OTAs (pass `--verify-dir official/<device>` to `make_ota.py`).
Per-user keys let each family member's device trust only its own OTA signing
key. The output path defaults to:

```text
ota/<device>/<input-basename>.<timestamp>[.magisk][.custom_kernel|.ksu_gki][.ksu_lkm].zip
```

or, with `--user`, `ota/<user>/<device>/...`. Custota's OTA server URL points
at the directory containing `<device>.json`:
`https://ota.c-137.me/<user>/<device>`.

`ota-build.toml` selects extra modules per device (for example TCE on
`caiman`); devices without an entry get all official modules.

### Automatic stable builds

`scripts/ota_auto.py` discovers every `device/<user>/<device>/` signing key
pair, checks the latest GrapheneOS `stable` release for each device, downloads
and verifies the stock OTA against `official/<device>/`, and builds each
missing user/device OTA in the background. Builds keep the newest two OTA/csig
pairs per user/device and publish `ota/<user>/<device>/<device>.json` only on
success.

```bash
python3 scripts/ota_auto.py status
python3 scripts/ota_auto.py tick --notify-thread <t3-thread-id>
python3 scripts/ota_auto.py build --retry-failed
```

`tick` is safe to schedule from a model-free T3/OpenCode automation shell
action: it is quiet and cheap when everything is up to date. A failure sends a
T3 message to `<t3-thread-id>` and holds that release version from automatic
retries until a new release appears or `build --retry-failed` is run. State and
logs live under `state/ota/`.

### Fedora toolbox (supercomputer)

supercomputer runs Fedora Kinoite, so the tools live in a toolbox instead of
on the host. `avbroot`, `afsr`, `custota-tool` and `dufs` come from depot
(`https://pkgs.c-137.me/fedora/$releasever/$basearch`); add its repository
inside the toolbox the way factory's `docs/depot.md` describes, then:

```bash
toolbox create avbroot
toolbox run -c avbroot sudo dnf -y install avbroot afsr custota-tool dufs \
    python3-pydantic python3-tomlkit unzip
```

Keys go in `device/<device>/`, and `.env` holds `PASS_AVB_ENV_VAR`,
`PASS_OTA_ENV_VAR`, `GH_TOKEN` and `TCE_MODULE`. Both are gitignored and stay
on the machine (mode 600). Build with:

```bash
toolbox run -c avbroot bash -c 'set -a; . ./.env; set +a; ./caiman_gos.sh original/<ota>.zip'
```

Existing preset wrappers remain available:

```bash
./caiman_gos.sh ota.zip
./caiman_gos_magisk.sh ota.zip Magisk.apk
./panther_magisk.sh ota.zip Magisk.apk
./panther_sultan.sh ota.zip
./panther_sultan_ksu_lkm.sh ota.zip
./panther_ksu_lkm.sh ota.zip
./panther_ksu_gki.sh ota.zip AnyKernel3.zip
```

For lower-level use, call `patch.py` directly with explicit module paths:

```bash
python3 patch.py \
    --input ota.zip \
    --verify-public-key-avb verify_avb_pkmd.bin \
    --verify-cert-ota verify_ota.crt \
    --sign-key-avb sign_avb.key \
    --sign-key-ota sign_ota.key \
    --sign-cert-ota sign_cert.key \
    --module-custota Custota-<version>-release.zip \
    --module-msd MSD-<version>-release.zip \
    --module-bcr BCR-<version>-release.zip \
    --module-oemunlockonboot OEMUnlockOnBoot-<version>-release.zip \
    --module-alterinstaller AlterInstaller-<version>-release.zip \
    --module-tce TCE-<version>-release.zip
```

This will:

1. Verify the original OTA signatures against the specified verification keys. This includes the OTA signature, the `payload.bin` signature, and the signatures of every AVB-enabled partition image.
2. Extract the `system`, `vendor`, and `vendor_boot` partitions. This is all done in userspace. Root access is not needed as nothing is ever mounted by the kernel.
3. Verify the signatures of BCR and the other modules and copy the necessary files. Commands that would traditionally be run during boot via the module's `service.sh` and `post-fs-data.sh` scripts are added as proper init services.
4. Repack the `system`, `vendor`, and `vendor_boot` partitions, re-signing them with the specified AVB key if necessary.
5. Patch the OTA using avbroot's `--rootless` mode, replacing the 3 modified partitions. This will re-sign other partitions (eg. `vbmeta`) needed to reestablish AVB's chain of trust and also sign the patched OTA.
6. Generate the metadata needed to install the OTA using Custota.

## Why not root?

When folks refer to "rooting" in the Android community, they're usually not just referring to a process running as UID 0. The term generally also includes the functionality for making runtime code patches (eg. with Zygisk) and making runtime filesystem modifications (eg. Magisk modules).

### UID 0

This is probably where my usage differs from most. I use root access purely for reverse engineering and debugging. As long as I can run a process as UID 0 via adb, that's good enough for me. I don't allow any Android apps to gain root access. In the past, I used my own soft-fork of Magisk with the relevant code and SELinux rules that allows such access completely removed.

Out of the many root-enabled apps I've studied or reverse engineered, the vast majority fail to handle arbitrary inputs properly (especially filenames). For example, some root-supporting file managers turn a seemingly benign action like listing a directory into local privilege escalation. This is trivially exploitable, especially with browsers auto-downloading files with server-provided filenames to `/sdcard/Download/`.

To avoid repeated root access UI prompts, some apps spawn a long-running shell session, write commands to stdin, and rely on parsing stdout and searching for the shell prompt to determine when commands complete. This approach is prone to desync, which can lead to commands being skipped or other inputs being interpreted as commands.

All in all, I simply do not trust most root-enabled apps to not leave a gaping security hole, so I avoid them entirely. There are apps that do handle root access in what I would consider a more proper way, by spawning a daemon as root and then talking to the daemon over a well defined binary protocol. Unfortunately, this approach is the extreme minority.

For situations where I actually do need to run a process as UID 0, I use Android's official way of getting root access: `adb root` and `/system/xbin/su`. To accomplish that, I make a `userdebug` build of GrapheneOS and set the `ro.adb.secure=1` property to retain adb's host key verification:

```diff
--- a/build/core/main.mk
+++ b/build/core/main.mk
@@ -397,9 +397,9 @@ ifneq (,$(user_variant))
   # default is 2000 ms as of Android 14.
   ADDITIONAL_SYSTEM_PROPERTIES += ro.sys.time_detector_update_diff=50

-  ifeq ($(user_variant),user)
     ADDITIONAL_SYSTEM_PROPERTIES += ro.adb.secure=1
-  endif

   ifeq ($(user_variant),userdebug)
     # Pick up some extra useful tools
```

### Runtime code patching

In the past, I used Zygisk + LSPosed for one reason only: to disable Android 12+'s verified links "feature". With GrapheneOS, I no longer have a use for this because the functionality can effectively be disabled by [removing the network permission from the `Intent Filter Verification Service` system app](https://grapheneos.org/usage#app-link-verification). This also means I no longer need to flip between enabling and disabling Zygisk because it conflicts with some debugger functionality.

### Modules

This is, by far, the main reason I "rooted" my device in the past. I've written several apps that only require system app privileges, not root, but Magisk modules are the easiest and most convenient way to install them. Modules allow running scripts during boot and overriding arbitrary filesystem paths via bind mounts (or overlayfs). Unfortunately, while this is incredibly convenient, it also makes it easy for potential malware to persist.

I wanted to have a way to install system apps without breaking Android's security model. My initial thought was to modify Magisk so that it would only load modules from the AVB-protected boot image ramdisk. Since I no longer used Magisk's other functionality, I didn't end up pursuing this approach. Instead, I wrote afsr to make it easy to unpack, modify, and repack ext2/3/4 images (byte-for-byte reproducibly). This way, I can add system apps in a way that preserves the guarantees of Android Verified Boot.

I could accomplish the exact same result by adding the apps I care about to the AOSP build system when building GrapheneOS. I intentionally don't do that because the iteration time for building OTAs with AOSP's build system is so long even when nothing has changed.

### Root detection, SafetyNet, Play Integrity

Apps that do these things don't remain installed on my devices :)

## License

This repo is licensed under GPLv3. Please see [`LICENSE`](./LICENSE) for the full license text.
