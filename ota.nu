#!/usr/bin/env nu

# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

const SCRIPT_DIR = (path self | path dirname)

def default-repo-dir []: nothing -> string {
    let env_repo = ($env.OTA_REPO? | default "")
    if ($env_repo | is-not-empty) {
        $env_repo | path expand
    } else if ($SCRIPT_DIR | str starts-with "/nix/store/") {
        $env.PWD
    } else {
        $SCRIPT_DIR
    }
}

def resolve-repo-dir [repo: string]: nothing -> string {
    if ($repo | is-not-empty) { $repo | path expand } else { default-repo-dir }
}

use lib/config.nu [
    built-version
    discover-pairs
    fetch-latest-version
    load-config
    parse-ota-metadata
    version-gte
]
use lib/fs.nu [
    ext-flush
    load-contexts
    open-ext-fs
]
use lib/kernel.nu [prepare-kernel-images]
use lib/modules.nu [
    inject-module
    module-needs-selinux
    resolve-module-source
]
use lib/sys.nu [
    apply-env
    clean-debris
    download-file
    is-locked
    log-error
    log-info
    log-warn
    make-temp-dir
    notify-t3
    or-default
    pick-work-base
    read-state
    run-cmd
    state-paths
    update-state
    utcnow
    wait-for-uptime
]

# Unified GrapheneOS OTA builder and automation CLI.
# Running with no subcommand in a terminal launches an interactive menu.
def main [] {
    if (is-terminal --stdin) {
        let action = (
            ["build (interactive)" "new profile" "check" "status" "profiles" "modules" "clean"]
            | input list $"(ansi cyan)What would you like to do?(ansi reset)"
        )
        if $action == null { return }
        match $action {
            "build (interactive)" => { main build }
            "new profile" => { main profile new | ignore }
            "check" => { main check }
            "status" => { main status }
            "profiles" => { main profiles }
            "modules" => { main modules }
            "clean" => { main clean }
        }
        return
    }
    print "Usage: ota.nu <build|profile new|auto|check|tick|status|clean|profiles|modules> [options]"
    print "Run `ota.nu <subcommand> --help` for details."
}

def output-filename [input_ota: string, output_dir: string, suffixes: list<string>]: nothing -> string {
    let base = ($input_ota | path basename | str replace -r '\.zip$' '')
    let ts = (date now | format date "%Y-%m-%d_%H-%M-%S")
    let parts = ([$base $ts] | append $suffixes | str join ".")
    $output_dir | path join $"($parts).zip"
}

def parse-module-overrides [raw: list<string>]: nothing -> record {
    $raw | reduce --fold {} {|item, acc|
        let idx = ($item | str index-of "=")
        if $idx == -1 {
            error make { msg: $"Invalid --module-zip '($item)' (expected name=path)" }
        }
        let k = ($item | str substring ..<$idx | str trim | str lowercase)
        let v = ($item | str substring ($idx + 1).. | str trim)
        if ($k | is-empty) or ($v | is-empty) {
            error make { msg: $"Invalid --module-zip '($item)' (expected name=path)" }
        }
        $acc | upsert $k $v
    }
}

def default-module-names [module_defs: record]: nothing -> list<string> {
    $module_defs
    | transpose name def
    | where {|r| $r.def.default? | default false }
    | get name
    | sort
}

def resolve-module-list [raw_modules: any, module_defs: record]: nothing -> list<string> {
    if $raw_modules == null {
        return (default-module-names $module_defs)
    }
    let list = if ($raw_modules | describe | str starts-with "list") {
        $raw_modules | each {|m| $m | str trim | str lowercase } | where {|m| $m | is-not-empty }
    } else {
        $raw_modules | into string | split row "," | each {|m| $m | str trim | str lowercase } | where {|m| $m | is-not-empty }
    }
    let known = ($module_defs | columns)
    let invalid = ($list | where {|m| $m not-in $known })
    if ($invalid | is-not-empty) {
        error make { msg: $"Unknown module\(s\): ($invalid | str join ', ') \(configured in config.toml: ($known | sort | str join ', ')\)" }
    }
    $list
}

def find-local-otas [repo_dir: string]: nothing -> list<string> {
    let roots = [
        ($repo_dir | path join "original")
        ("~" | path expand | path join "Downloads")
    ] | where {|d| $d | path exists }

    $roots
    | each {|d|
        try {
            glob ($d | path join "*-ota_update-*.zip")
        } catch {
            []
        }
    }
    | flatten
    | uniq
    | sort
}

def prompt-passphrase [env_name: string, label: string]: nothing -> string {
    let existing = ($env | get -o $env_name | default "")
    if ($existing | is-not-empty) {
        return $existing
    }
    if not (is-terminal --stdin) {
        error make { msg: $"Please set ($env_name)" }
    }
    let entered = (input --suppress-output $"(ansi yellow)($label) \(($env_name)\): (ansi reset)")
    if ($entered | is-empty) {
        error make { msg: $"($env_name) cannot be empty" }
    }
    $entered
}

def verify-ota [
    input_ota: string
    avb_pkmd: string
    ota_cert: string
    settings: record
] {
    log-info $"Verifying stock OTA: ($input_ota)"
    mut argv = ["avbroot" "ota" "verify" "--input" $input_ota]
    if ($avb_pkmd | is-not-empty) {
        $argv = ($argv | append ["--public-key-avb" $avb_pkmd])
    }
    if ($ota_cert | is-not-empty) {
        $argv = ($argv | append ["--cert-ota" $ota_cert])
    }
    run-cmd $argv --low-prio --nice $settings.nice --ionice-class $settings.ionice_class --rayon-threads $settings.rayon_threads
}

def ensure-verification-material [
    input_ota: string
    work_root: string
    verify_dir: string
    settings: record
]: nothing -> record {
    if ($verify_dir | is-not-empty) {
        let avb_pkmd = ($verify_dir | path join "avb_pkmd.bin")
        let ota_cert = ($verify_dir | path join "ota.crt")
        for p in [$avb_pkmd $ota_cert] {
            if not ($p | path exists) {
                error make { msg: $"Missing pinned verification material: ($p)" }
            }
        }
        let digest = (open --raw $avb_pkmd | hash sha256)
        log-info $"SHA256 of pinned public AVB key: ($digest)"
        return { avb_pkmd: $avb_pkmd, ota_cert: $ota_cert }
    }

    let avb_pkmd = ($work_root | path join "verify_avb_pkmd.bin")
    let ota_cert = ($work_root | path join "verify_ota.crt")
    log-info "Extracting verification material from input OTA"
    run-cmd [
        "avbroot" "ota" "extract"
        "--input" $input_ota
        "--none"
        "--public-key-avb" $avb_pkmd
        "--cert-ota" $ota_cert
    ] --low-prio --nice $settings.nice --ionice-class $settings.ionice_class --rayon-threads $settings.rayon_threads
    let digest = (open --raw $avb_pkmd | hash sha256)
    log-info $"SHA256 of public AVB key from input OTA: ($digest)"
    { avb_pkmd: $avb_pkmd, ota_cert: $ota_cert }
}

# Single-pass in-process OTA patching pipeline.
# Deletes unpacked trees and raw images right after each partition repacks
# so peak tmpfs/disk usage drops by ~2x during `avbroot ota patch` and `gen-csig`.
def patch-single-ota [opts: record] {
    let settings = $opts.settings
    let pass_avb = ($env.PASS_AVB_ENV_VAR? | default "")
    let pass_ota = ($env.PASS_OTA_ENV_VAR? | default "")
    if ($pass_avb | is-empty) { error make { msg: "Please set PASS_AVB_ENV_VAR" } }
    if ($pass_ota | is-empty) { error make { msg: "Please set PASS_OTA_ENV_VAR" } }

    let input_ota = ($opts.input | path expand)
    if not ($input_ota | path exists) {
        error make { msg: $"Input OTA not found: ($input_ota)" }
    }

    let sign_key_avb = ($opts.device_dir | path join "avb.key")
    let sign_key_ota = ($opts.device_dir | path join "ota.key")
    let sign_cert_ota = ($opts.device_dir | path join "ota.crt")
    for p in [$sign_key_avb $sign_key_ota $sign_cert_ota] {
        if not ($p | path exists) {
            error make { msg: $"Missing signing material: ($p)" }
        }
    }

    let work_base = (pick-work-base $settings $opts.repo)
    let work_root = (make-temp-dir $work_base "my-avbroot-setup-work")
    let images_dir = ($work_root | path join "images")
    let tools_tmp = ($work_root | path join "tools")
    mkdir $images_dir $tools_tmp

    try {
        let prev_tmpdir = ($env.TMPDIR? | default "")
        $env.TMPDIR = $work_root

        if not ($opts.skip_verify? | default false) {
            let vm = (ensure-verification-material $input_ota $work_root $opts.verify_dir $settings)
            verify-ota $input_ota $vm.avb_pkmd $vm.ota_cert $settings
        }

        let module_dir = ($opts.repo | path join "module")
        let module_defs = $opts.module_defs
        let overrides = ($opts.module_overrides? | default {})
        let resolved_modules = (
            $opts.modules | each {|name|
                let def = ($module_defs | get $name)
                let ovr = ($overrides | get -o $name | default "")
                resolve-module-source $name $def $opts.repo $module_dir $ovr
            }
        )

        mut suffixes = []
        mut patch_extra = ($opts.patch_args? | default [])
        let magisk = ($opts.magisk? | default "")
        let magisk_preinit = ($opts.magisk_preinit_device? | default "")
        if ($magisk | is-not-empty) or ($magisk_preinit | is-not-empty) {
            if ($magisk | is-empty) or ($magisk_preinit | is-empty) {
                error make { msg: "--magisk and --magisk-preinit-device must be provided together" }
            }
            let magisk_path = ($magisk | path expand)
            if not ($magisk_path | path exists) {
                error make { msg: $"Magisk APK not found: ($magisk_path)" }
            }
            $suffixes = ($suffixes | append "magisk")
            $patch_extra = ($patch_extra | append ["--magisk" $magisk_path "--magisk-preinit-device" $magisk_preinit])
        } else if ($patch_extra | is-empty) {
            $patch_extra = ["--rootless"]
        }

        let kern = (prepare-kernel-images $input_ota $work_root $sign_key_avb "PASS_AVB_ENV_VAR" {
            kernel_zip: ($opts.kernel_zip? | default "")
            kernel_boot: ($opts.kernel_boot? | default "")
            kernel_dtbo: ($opts.kernel_dtbo? | default "")
            ksu_block: ($opts.ksu_block? | default "")
            ksu_mode: ($opts.ksu_mode? | default "")
            ksu_module: ($opts.ksu_module? | default ("~/Downloads/android14-6.1_kernelsu.ko" | path expand))
            ksu_kmi: ($opts.ksu_kmi? | default "android14-6.1")
            nice: $settings.nice
            ionice_class: $settings.ionice_class
            rayon_threads: $settings.rayon_threads
        })
        $suffixes = ($suffixes | append $kern.suffixes)

        mut replacements = $kern.replacements

        if ($resolved_modules | is-not-empty) {
            let need_selinux = (module-needs-selinux $opts.modules $module_defs)
            let ext_parts = if $need_selinux { ["system" "vendor"] } else { ["system"] }
            let boot_parts = if $need_selinux { ["vendor_boot"] } else { [] }
            let all_parts = ($ext_parts | append $boot_parts)

            let missing = ($all_parts | where {|p| not ($images_dir | path join $"($p).img" | path exists) })
            if ($missing | is-not-empty) {
                log-info $"Extracting partitions: ($missing | str join ', ')"
                mut ex_argv = ["avbroot" "ota" "extract" "--input" $input_ota "--directory" $images_dir]
                for p in $missing {
                    $ex_argv = ($ex_argv | append ["--partition" $p])
                }
                run-cmd $ex_argv --low-prio --nice $settings.nice --ionice-class $settings.ionice_class --rayon-threads $settings.rayon_threads
            }

            for p in $boot_parts {
                let pdir = ($work_root | path join $p)
                mkdir $pdir
                run-cmd ["avbroot" "avb" "unpack" "--quiet" "--input" ($images_dir | path join $"($p).img")] --cwd $pdir
                run-cmd ["avbroot" "boot" "unpack" "--quiet" "--input" ($pdir | path join "raw.img")] --cwd $pdir
                run-cmd ["avbroot" "cpio" "unpack" "--quiet" "--input" ($pdir | path join "ramdisk.img.0")] --cwd $pdir
            }

            for p in $ext_parts {
                let pdir = ($work_root | path join $p)
                mkdir $pdir
                log-info $"Unpacking filesystem: ($p).img"
                run-cmd ["avbroot" "avb" "unpack" "--quiet" "--input" ($images_dir | path join $"($p).img")] --cwd $pdir
                run-cmd ["afsr" "unpack" "--input" ($pdir | path join "raw.img")] --cwd $pdir
            }

            let sys_dir = ($work_root | path join "system")
            let ctx_path = ($sys_dir | path join "fs_tree" "system" "etc" "selinux" "plat_file_contexts")
            let contexts = (load-contexts $ctx_path)
            mut sys_fs = (open-ext-fs $sys_dir $contexts)

            let sepolicies = if $need_selinux {
                [
                    ($work_root | path join "vendor_boot" "cpio_tree" "sepolicy")
                    ($work_root | path join "vendor" "fs_tree" "etc" "selinux" "precompiled_sepolicy")
                ]
            } else {
                []
            }

            for m in $resolved_modules {
                $sys_fs = (inject-module $m $sys_fs $sepolicies $tools_tmp)
            }

            ext-flush $sys_fs

            if "vendor" in $ext_parts {
                let vdir = ($work_root | path join "vendor")
                let vimg = ($images_dir | path join "vendor.img")
                log-info "Repacking vendor.img"
                run-cmd ["afsr" "pack" "--output" ($vdir | path join "raw.img")] --cwd $vdir
                run-cmd ["avbroot" "avb" "pack" "--quiet" "--output" $vimg "--key" $sign_key_avb "--pass-env-var" "PASS_AVB_ENV_VAR" "--recompute-size"] --cwd $vdir
                rm -rf $vdir
                $replacements = ($replacements | upsert "vendor" $vimg)
            }

            for p in $boot_parts {
                let bdir = ($work_root | path join $p)
                let bimg = ($images_dir | path join $"($p).img")
                log-info $"Repacking ($p).img"
                run-cmd ["avbroot" "cpio" "pack" "--quiet" "--output" ($bdir | path join "ramdisk.img.0")] --cwd $bdir
                run-cmd ["avbroot" "boot" "pack" "--quiet" "--output" ($bdir | path join "raw.img")] --cwd $bdir
                run-cmd ["avbroot" "avb" "pack" "--quiet" "--output" $bimg "--key" $sign_key_avb "--pass-env-var" "PASS_AVB_ENV_VAR"] --cwd $bdir
                rm -rf $bdir
                $replacements = ($replacements | upsert $p $bimg)
            }

            let simg = ($images_dir | path join "system.img")
            log-info "Repacking system.img"
            run-cmd ["afsr" "pack" "--output" ($sys_dir | path join "raw.img")] --cwd $sys_dir
            run-cmd ["avbroot" "avb" "pack" "--quiet" "--output" $simg "--key" $sign_key_avb "--pass-env-var" "PASS_AVB_ENV_VAR" "--recompute-size"] --cwd $sys_dir
            rm -rf $sys_dir
            $replacements = ($replacements | upsert "system" $simg)
        }

        rm -rf $tools_tmp

        let output_ota = if ($opts.output? | is-not-empty) {
            $opts.output | path expand
        } else {
            output-filename $input_ota $opts.output_dir $suffixes
        }
        mkdir ($output_ota | path dirname)

        let rep_names = ($replacements | columns | sort | str join ", ")
        log-info $"Patching OTA \(replace: ($rep_names)\): ($output_ota)"
        mut patch_argv = [
            "avbroot" "ota" "patch"
            "--input" $input_ota
            "--output" $output_ota
            "--key-avb" $sign_key_avb
            "--key-ota" $sign_key_ota
            "--cert-ota" $sign_cert_ota
            "--pass-avb-env-var" "PASS_AVB_ENV_VAR"
            "--pass-ota-env-var" "PASS_OTA_ENV_VAR"
        ]
        $patch_argv = ($patch_argv | append $patch_extra)
        for kv in ($replacements | transpose part img) {
            $patch_argv = ($patch_argv | append ["--replace" $kv.part $kv.img])
        }
        run-cmd $patch_argv --low-prio --nice $settings.nice --ionice-class $settings.ionice_class --rayon-threads $settings.rayon_threads

        rm -rf $images_dir

        if not ($opts.skip_custota? | default false) {
            log-info $"Generating Custota csig: ($output_ota).csig"
            run-cmd [
                "custota-tool" "gen-csig"
                "--input" $output_ota
                "--key" $sign_key_ota
                "--cert" $sign_cert_ota
                "--passphrase-env-var" "PASS_OTA_ENV_VAR"
            ] --low-prio --nice $settings.nice --ionice-class $settings.ionice_class --rayon-threads $settings.rayon_threads

            let meta = (parse-ota-metadata $output_ota)
            let codename = $meta."pre-device"
            let update_info = ($output_ota | path dirname | path join $"($codename).json")
            log-info $"Updating Custota update info: ($update_info)"
            run-cmd [
                "custota-tool" "gen-update-info"
                "--file" $update_info
                "--location" ($output_ota | path basename)
            ]
        }

        if ($opts.debug_shell? | default false) {
            let sh = ($env.SHELL? | default "bash")
            log-info $"Opening debug shell in ($work_root)"
            run-cmd [$sh] --cwd $work_root
        }

        if ($prev_tmpdir | is-not-empty) {
            $env.TMPDIR = $prev_tmpdir
        }
        rm -rf $work_root
        log-info $"Built OTA: ($output_ota)"
        $output_ota
    } catch {|err|
        if ($opts.debug_shell? | default false) {
            let sh = ($env.SHELL? | default "bash")
            log-warn $"Build failed; opening debug shell in ($work_root)"
            try { run-cmd [$sh] --cwd $work_root }
        }
        rm -rf $work_root
        error make { msg: $err.msg }
    }
}

def prune-outputs [out_dir: string, device: string, keep: int] {
    if not ($out_dir | path exists) {
        return
    }
    let zips = (
        try {
            glob ($out_dir | path join $"($device)-ota_update-*.zip")
            | each {|p| { path: $p, modified: (ls -D $p | first | get modified) } }
            | sort-by modified --reverse
            | get path
        } catch {
            []
        }
    )
    for old_zip in ($zips | skip $keep) {
        for p in [$old_zip $"($old_zip).csig"] {
            if ($p | path exists) {
                log-info $"Removing old OTA artifact: ($p | path basename)"
                rm -f $p
            }
        }
    }
}

def render-profile-toml [name: string, spec: record]: nothing -> string {
    let block = ({ profiles: ({} | upsert $name $spec) } | to toml)
    $block | str trim
}

def save-profile-to-config [repo_dir: string, name: string, spec: record] {
    let cfg_path = ($repo_dir | path join "config.toml")
    if not ($cfg_path | path exists) {
        let tmpl = ($env.OTA_DEFAULT_CONFIG? | default "")
        if ($tmpl | is-not-empty) and ($tmpl | path exists) {
            open --raw $tmpl | save --force --raw $cfg_path
        } else {
            "" | save --force --raw $cfg_path
        }
    }
    let existing_cfg = (open --raw $cfg_path | from toml)
    if ($name in (($existing_cfg.profiles? | default {}) | columns)) {
        error make { msg: $"Profile '($name)' already exists in ($cfg_path)" }
    }
    let snippet = "\n\n" + (render-profile-toml $name $spec) + "\n"
    $snippet | save --append --raw $cfg_path
    log-info $"Saved profile '($name)' to ($cfg_path)"
}

# Create and save a named build profile in config.toml (interactive in a terminal).
def "main profile new" [
    --repo: string = ""            # Repository root
    --name: string = ""            # Profile name
    --device: string = ""          # Device codename
    --user: string = ""            # Optional user profile name
    --modules: string = ""         # Comma-separated module names
    --magisk-preinit-device: string = "" # Optional Magisk preinit block device
    --ksu-mode: string = ""        # Optional KernelSU mode: gki or lkm
    --ksu-block: string = ""       # Optional KernelSU LKM boot partition
    --kernel-boot: string = ""     # Optional custom kernel Image path
    --kernel-dtbo: string = ""     # Optional custom dtbo.img path
    --yes                          # Save without confirmation prompt
]: nothing -> string {
    let repo_dir = (resolve-repo-dir $repo)
    let cfg = (load-config $repo_dir)
    let interactive = (is-terminal --stdin) and (not $yes)

    let prof_name = (
        (if ($name | is-not-empty) { $name } else { null })
        | or-default {
            if not $interactive { error make { msg: "Specify --name <profile>" } }
            input $"(ansi cyan)Profile name \(e.g. caiman_gos\): (ansi reset)"
        }
        | str trim
    )
    if not ($prof_name =~ '^[A-Za-z0-9_-]+$') {
        error make { msg: $"Invalid profile name '($prof_name)' \(use letters, digits, '-' or '_'\)" }
    }
    if ($prof_name in ($cfg.profiles | columns)) {
        error make { msg: $"Profile '($prof_name)' already exists in config.toml" }
    }

    let eff_device = (
        (if ($device | is-not-empty) { $device } else { null })
        | or-default {
            if not $interactive { error make { msg: "Specify --device <codename>" } }
            let known_devs = (discover-pairs $repo_dir | get device | uniq | sort)
            if ($known_devs | is-not-empty) {
                let pick = ($known_devs | append "[enter manually]" | input list $"(ansi green)Device codename:(ansi reset)")
                if $pick == null { error make { msg: "Aborted" } }
                if $pick == "[enter manually]" {
                    input $"(ansi green)Device codename: (ansi reset)"
                } else {
                    $pick
                }
            } else {
                input $"(ansi green)Device codename \(e.g. caiman\): (ansi reset)"
            }
        }
        | str trim
    )
    if ($eff_device | is-empty) {
        error make { msg: "Device codename cannot be empty" }
    }

    let eff_user = if ($user | is-not-empty) {
        $user | str trim
    } else if $interactive {
        let known_users = (discover-pairs $repo_dir | where device == $eff_device | get user | uniq | sort)
        let choices = ($known_users | append ["[none]" "[enter manually]"])
        let pick = ($choices | input list $"(ansi green)User profile for ($eff_device):(ansi reset)")
        if $pick == null or $pick == "[none]" {
            ""
        } else if $pick == "[enter manually]" {
            input $"(ansi green)User profile name: (ansi reset)" | str trim
        } else {
            $pick
        }
    } else {
        ""
    }

    let eff_modules = if ($modules | is-not-empty) {
        resolve-module-list $modules $cfg.modules
    } else if $interactive {
        let all_names = ($cfg.modules | columns | sort)
        let picks = ($all_names | input list --multi $"(ansi cyan)Select modules \(Space to toggle, Enter to confirm\):(ansi reset)")
        $picks | default []
    } else {
        default-module-names $cfg.modules
    }

    let eff_magisk_preinit = if ($magisk_preinit_device | is-not-empty) {
        $magisk_preinit_device | str trim
    } else if $interactive {
        input $"(ansi yellow)Magisk preinit device \(optional, e.g. sda10, Enter to skip\): (ansi reset)" | str trim
    } else {
        ""
    }

    let eff_ksu_mode = if ($ksu_mode | is-not-empty) {
        $ksu_mode | str trim
    } else if $interactive {
        let pick = (["none" "gki" "lkm"] | input list $"(ansi yellow)KernelSU mode:(ansi reset)")
        if $pick == null or $pick == "none" { "" } else { $pick }
    } else {
        ""
    }

    let eff_ksu_block = if ($ksu_block | is-not-empty) {
        $ksu_block | str trim
    } else if $eff_ksu_mode == "lkm" and $interactive {
        input --default "init_boot" $"(ansi yellow)KernelSU LKM partition: (ansi reset)" | str trim
    } else {
        ""
    }

    let eff_kboot = if ($kernel_boot | is-not-empty) {
        $kernel_boot | str trim
    } else if $interactive {
        input $"(ansi yellow)Custom kernel Image path \(optional, Enter to skip\): (ansi reset)" | str trim
    } else {
        ""
    }

    let eff_kdtbo = if ($kernel_dtbo | is-not-empty) {
        $kernel_dtbo | str trim
    } else if $interactive and ($eff_kboot | is-not-empty) {
        input $"(ansi yellow)Custom dtbo.img path \(optional, Enter to skip\): (ansi reset)" | str trim
    } else {
        ""
    }

    mut spec = {}
    if ($eff_user | is-not-empty) { $spec = ($spec | upsert user $eff_user) }
    $spec = ($spec | upsert device $eff_device)
    if ($eff_modules | is-not-empty) { $spec = ($spec | upsert modules $eff_modules) }
    if ($eff_magisk_preinit | is-not-empty) { $spec = ($spec | upsert magisk_preinit_device $eff_magisk_preinit) }
    if ($eff_ksu_mode | is-not-empty) { $spec = ($spec | upsert ksu_mode $eff_ksu_mode) }
    if ($eff_ksu_block | is-not-empty) { $spec = ($spec | upsert ksu_block $eff_ksu_block) }
    if ($eff_kboot | is-not-empty) { $spec = ($spec | upsert kernel_boot $eff_kboot) }
    if ($eff_kdtbo | is-not-empty) { $spec = ($spec | upsert kernel_dtbo $eff_kdtbo) }

    let preview = (render-profile-toml $prof_name $spec)
    if not $yes {
        if not $interactive {
            error make { msg: "Pass --yes to save a profile non-interactively" }
        }
        print $"\n(ansi cyan)Profile preview:(ansi reset)\n($preview)\n"
        let confirm = (["Save" "Cancel"] | input list $"(ansi green)Save profile '($prof_name)' to config.toml?(ansi reset)")
        if $confirm != "Save" {
            print $"(ansi yellow)Cancelled.(ansi reset)"
            return ""
        }
    }

    save-profile-to-config $repo_dir $prof_name $spec
    $prof_name
}

# Build a single OTA using a profile from config.toml, explicit flags, or interactive prompts.
def "main build" [
    --repo: string = ""            # Repository root (defaults to script directory)
    --profile: string = ""         # Named profile from config.toml
    --device: string = ""          # Device codename (overrides profile)
    --user: string = ""            # User profile under device/<user>/<device>
    --input: string = ""           # Input stock OTA zip
    --output: string = ""          # Output patched OTA zip
    --verify-dir: string = ""      # Pinned official verification dir (avb_pkmd.bin, ota.crt)
    --modules: string = ""         # Comma-separated module list from config.toml
    --module-zip: list<string> = [] # Override a module zip (repeatable: name=path)
    --magisk: string = ""          # Magisk APK path
    --magisk-preinit-device: string = "" # Magisk preinit block device
    --kernel-zip: string = ""      # AnyKernel3 zip path
    --kernel-boot: string = ""     # Custom kernel Image path
    --kernel-dtbo: string = ""     # Custom dtbo.img path
    --ksu-block: string = ""       # Boot partition for KernelSU LKM
    --ksu-mode: string = ""        # KernelSU mode: gki or lkm
    --ksu-module: string = ""      # KernelSU LKM .ko path
    --ksu-kmi: string = "android14-6.1" # KernelSU KMI string
    --patch-arg: list<string> = [] # Extra args passed to `avbroot ota patch`
    --skip-verify                  # Skip stock OTA verification (use only if already verified)
    --skip-custota                 # Skip generating Custota csig and update JSON
    --debug-shell                  # Spawn a shell in the workdir before cleanup
] {
    let repo_dir = (resolve-repo-dir $repo)
    apply-env $repo_dir
    let cfg = (load-config $repo_dir)
    let interactive = (is-terminal --stdin)

    # Pick (or create) a profile interactively if neither --profile nor --device was supplied in a TTY.
    let chosen_profile = if ($profile | is-not-empty) {
        $profile
    } else if ($device | is-empty) and $interactive {
        let names = ($cfg.profiles | columns | sort)
        let choices = ($names | append ["[+ create new profile]" "[custom]"])
        let pick = ($choices | input list $"(ansi cyan)Select build profile:(ansi reset)")
        if $pick == null { return }
        if $pick == "[+ create new profile]" {
            let created = (main profile new --repo $repo_dir)
            if ($created | is-empty) { return }
            $created
        } else if $pick == "[custom]" {
            ""
        } else {
            $pick
        }
    } else {
        ""
    }

    # Reload config in case a new profile was just created interactively.
    let cfg = (load-config $repo_dir)

    let prof = if ($chosen_profile | is-not-empty) {
        if not ($chosen_profile in ($cfg.profiles | columns)) {
            error make { msg: $"Unknown profile '($chosen_profile)'. Available: ($cfg.profiles | columns | sort | str join ', ')" }
        }
        $cfg.profiles | get $chosen_profile
    } else {
        {}
    }

    let eff_device = (
        (if ($device | is-not-empty) { $device } else { $prof.device? | default null })
        | or-default {
            if not $interactive { error make { msg: "Specify --device or --profile" } }
            input $"(ansi green)Device codename \(e.g. caiman\): (ansi reset)"
        }
    )
    let eff_user = if ($user | is-not-empty) {
        $user
    } else if ($prof.user? | is-not-empty) {
        $prof.user
    } else if ($chosen_profile | is-empty) and $interactive {
        let known_users = (discover-pairs $repo_dir | where device == $eff_device | get user | uniq | sort)
        if ($known_users | is-not-empty) {
            let pick = ($known_users | append "[none]" | input list $"(ansi green)User profile for ($eff_device):(ansi reset)")
            if $pick == null or $pick == "[none]" { "" } else { $pick }
        } else {
            ""
        }
    } else {
        ""
    }

    let eff_input = (
        (if ($input | is-not-empty) { $input } else { null })
        | or-default {
            if not $interactive { error make { msg: "Specify --input <stock-ota.zip>" } }
            let local = (find-local-otas $repo_dir)
            if ($local | is-not-empty) {
                let pick = ($local | append "[enter path]" | input list $"(ansi cyan)Select stock OTA zip:(ansi reset)")
                if $pick == null { error make { msg: "Aborted" } }
                if $pick == "[enter path]" {
                    input $"(ansi cyan)Path to stock OTA zip: (ansi reset)"
                } else {
                    $pick
                }
            } else {
                input $"(ansi cyan)Path to stock OTA zip: (ansi reset)"
            }
        }
    )

    let raw_mods = if ($modules | is-not-empty) {
        $modules
    } else if ($prof.modules? != null) {
        $prof.modules
    } else if ($chosen_profile | is-empty) and $interactive {
        let all_names = ($cfg.modules | columns | sort)
        let picks = ($all_names | input list --multi $"(ansi cyan)Select modules \(Space to toggle, Enter to confirm\):(ansi reset)")
        $picks | default []
    } else {
        null
    }
    let eff_modules = (resolve-module-list $raw_mods $cfg.modules)
    let overrides = (parse-module-overrides $module_zip)

    let pass_avb = (prompt-passphrase "PASS_AVB_ENV_VAR" "AVB key passphrase")
    let pass_ota = (prompt-passphrase "PASS_OTA_ENV_VAR" "OTA key passphrase")

    let device_dir = if ($eff_user | is-not-empty) {
        $repo_dir | path join "device" $eff_user $eff_device
    } else {
        $repo_dir | path join "device" $eff_device
    }
    let output_dir = if ($eff_user | is-not-empty) {
        $repo_dir | path join "ota" $eff_user $eff_device
    } else {
        $repo_dir | path join "ota" $eff_device
    }
    let eff_verify = if ($verify_dir | is-not-empty) {
        $verify_dir | path expand
    } else {
        let candidate = ($repo_dir | path join "official" $eff_device)
        if ($candidate | path join "avb_pkmd.bin" | path exists) and ($candidate | path join "ota.crt" | path exists) {
            $candidate
        } else {
            ""
        }
    }

    with-env { PASS_AVB_ENV_VAR: $pass_avb, PASS_OTA_ENV_VAR: $pass_ota } {
        patch-single-ota {
            repo: $repo_dir
            settings: $cfg.settings
            module_defs: $cfg.modules
            module_overrides: $overrides
            input: $eff_input
            output: $output
            output_dir: $output_dir
            device_dir: $device_dir
            verify_dir: $eff_verify
            modules: $eff_modules
            magisk: $magisk
            magisk_preinit_device: (if ($magisk_preinit_device | is-not-empty) { $magisk_preinit_device } else { $prof.magisk_preinit_device? | default "" })
            kernel_zip: $kernel_zip
            kernel_boot: (if ($kernel_boot | is-not-empty) { $kernel_boot } else { $prof.kernel_boot? | default "" })
            kernel_dtbo: (if ($kernel_dtbo | is-not-empty) { $kernel_dtbo } else { $prof.kernel_dtbo? | default "" })
            ksu_block: (if ($ksu_block | is-not-empty) { $ksu_block } else { $prof.ksu_block? | default "" })
            ksu_mode: (if ($ksu_mode | is-not-empty) { $ksu_mode } else { $prof.ksu_mode? | default "" })
            ksu_module: (if ($ksu_module | is-not-empty) { $ksu_module } else { "~/Downloads/android14-6.1_kernelsu.ko" | path expand })
            ksu_kmi: $ksu_kmi
            patch_args: $patch_arg
            skip_verify: $skip_verify
            skip_custota: $skip_custota
            debug_shell: $debug_shell
        } | ignore
    }
}

# List named build profiles configured in config.toml.
def "main profiles" [--repo: string = ""] {
    let repo_dir = (resolve-repo-dir $repo)
    let cfg = (load-config $repo_dir)
    $cfg.profiles
    | transpose name spec
    | each {|r|
        {
            name: $r.name
            user: ($r.spec.user? | default "-")
            device: ($r.spec.device? | default "-")
            modules: (($r.spec.modules? | default ["(default)"]) | str join ",")
            ksu: ($r.spec.ksu_mode? | default "-")
            magisk_preinit: ($r.spec.magisk_preinit_device? | default "-")
        }
    }
}

# List declarative rootless module sources configured in config.toml.
def "main modules" [--repo: string = ""] {
    let repo_dir = (resolve-repo-dir $repo)
    let cfg = (load-config $repo_dir)
    $cfg.modules
    | transpose name spec
    | each {|r|
        let src = ($r.spec.source? | default {})
        let desc = if ("github" in ($src | columns)) {
            $"github:($src.github)"
        } else if ("zip" in ($src | columns)) {
            $"zip:($src.zip)"
        } else if ("glob" in ($src | columns)) {
            $"glob:($src.glob)"
        } else if ("url" in ($src | columns)) {
            $"url:($src.url)"
        } else {
            "(none)"
        }
        {
            name: $r.name
            default: ($r.spec.default? | default false)
            verify_ssh: ($r.spec.verify_ssh? | default false)
            selinux: ($r.spec.selinux? | default false)
            source: $desc
        }
    }
}

def compute-check [repo_dir: string, force: bool]: nothing -> record {
    let now = (utcnow)
    let paths = (state-paths $repo_dir)
    if (is-locked $paths.run_lock) {
        return {
            status: "running"
            checkedAt: $now
            targets: []
            detail: "build already running"
        }
    }

    let pairs = (discover-pairs $repo_dir)
    if ($pairs | is-empty) {
        return {
            status: "up_to_date"
            checkedAt: $now
            targets: []
            detail: "no signing key pairs found"
        }
    }

    let state = (read-state $repo_dir)
    let failed_targets = ($state.failed_targets? | default {})
    mut latest_by_dev = {}
    mut errors = []

    for dev in ($pairs | get device | uniq | sort) {
        let fetched = (try {
            { ok: true, version: (fetch-latest-version $dev), err: "" }
        } catch {|err|
            { ok: false, version: "", err: $"($dev): ($err.msg)" }
        })
        if $fetched.ok {
            $latest_by_dev = ($latest_by_dev | upsert $dev $fetched.version)
        } else {
            $errors = ($errors | append $fetched.err)
        }
    }

    mut targets = []
    for p in $pairs {
        let latest = ($latest_by_dev | get -o $p.device | default "")
        if ($latest | is-empty) { continue }
        let current = (built-version $repo_dir $p.user $p.device)
        if (not $force) and ($current != null) and (version-gte $current $latest) {
            continue
        }
        let key = $"($p.user)/($p.device)"
        let failed = ($failed_targets | get -o $key | default null)
        if (not $force) and ($failed != null) and (($failed.version? | default "") == $latest) {
            continue
        }
        $targets = ($targets | append {
            user: $p.user
            device: $p.device
            current: ($current | default "none")
            latest: $latest
        })
    }

    let detail = ($errors | str join "; " | str substring ..<300)
    if ($targets | is-not-empty) {
        { status: "needs_build", checkedAt: $now, targets: $targets, detail: $detail }
    } else if ($errors | is-not-empty) {
        { status: "check_error", checkedAt: $now, targets: [], detail: $detail }
    } else {
        { status: "up_to_date", checkedAt: $now, targets: [], detail: "all configured targets up to date" }
    }
}

# Check all discovered user/device pairs against GrapheneOS stable releases.
def "main check" [
    --repo: string = ""
    --force
    --json
] {
    let repo_dir = (resolve-repo-dir $repo)
    let res = (compute-check $repo_dir $force)
    if $json {
        print ($res | to json --raw)
    } else {
        let color = match $res.status {
            "up_to_date" => (ansi green)
            "needs_build" => (ansi yellow)
            "running" => (ansi blue)
            _ => (ansi red)
        }
        print $"status: ($color)($res.status)(ansi reset)"
        for t in $res.targets {
            print $"  ($t.user)/($t.device): ($t.current) -> ($t.latest)"
        }
        if ($res.detail | is-not-empty) {
            print $"detail: ($res.detail)"
        }
    }
}

# Remove stale temp workdirs and orphaned partial OTA artifacts.
def "main clean" [--repo: string = ""] {
    let repo_dir = (resolve-repo-dir $repo)
    let cfg = (load-config $repo_dir)
    let paths = (state-paths $repo_dir)
    if (is-locked $paths.run_lock) {
        error make { msg: "Build worker is currently running; refusing to clean" }
    }
    let res = (clean-debris $repo_dir $cfg.settings.tmpfs_dir)
    log-info $"Cleanup complete \(removed ($res.removed) item\(s\)\)"
}

# Show status of configured pairs, lock state, and last run state.
def "main status" [--repo: string = ""] {
    let repo_dir = (resolve-repo-dir $repo)
    let paths = (state-paths $repo_dir)
    let pairs = (discover-pairs $repo_dir)
    let out = {
        now: (utcnow)
        repo: $repo_dir
        running: (is-locked $paths.run_lock)
        pairs: ($pairs | each {|p|
            {
                user: $p.user
                device: $p.device
                built_version: (built-version $repo_dir $p.user $p.device)
            }
        })
        state: (read-state $repo_dir)
    }
    print ($out | to json --indent 2)
}

def start-worker [repo_dir: string, cfg: record, notify_thread: string] {
    let script = ($SCRIPT_DIR | path join "ota.nu")
    mut nu_cmd = ["nu" "--no-config-file" $script "auto" "--repo" $repo_dir]
    if ($notify_thread | is-not-empty) {
        $nu_cmd = ($nu_cmd | append ["--notify-thread" $notify_thread])
    }

    if (which systemd-run | is-empty) {
        error make { msg: "systemd-run is required to launch detached background builds" }
    }

    let settings = $cfg.settings
    let default_cfg = ($env.OTA_DEFAULT_CONFIG? | default "")
    let args = (
        [
            "--user"
            "--collect"
            "--quiet"
            "--unit=ota-autobuild"
            $"--property=WorkingDirectory=($repo_dir)"
            $"--property=Nice=($settings.nice)"
            $"--property=IOSchedulingClass=($settings.ionice_class)"
            $"--property=CPUQuota=($settings.cpu_quota)"
            $"--setenv=RAYON_NUM_THREADS=($settings.rayon_threads)"
            $"--setenv=PATH=($env.PATH | str join ':')"
        ]
        | append (if ($default_cfg | is-not-empty) { [$"--setenv=OTA_DEFAULT_CONFIG=($default_cfg)"] } else { [] })
    )
    let final_args = ($args | append $nu_cmd)
    let res = (do { ^systemd-run ...$final_args } | complete)
    if $res.exit_code != 0 {
        error make { msg: $"systemd-run failed \(($res.exit_code)\): ($res.stderr | str trim)" }
    }
}

# Lightweight scheduler entrypoint: recovers stale state, checks releases, starts worker if needed.
def "main tick" [
    --repo: string = ""
    --notify-thread: string = ""
] {
    let repo_dir = (resolve-repo-dir $repo)
    apply-env $repo_dir
    let cfg = (load-config $repo_dir)
    let paths = (state-paths $repo_dir)

    let state = (read-state $repo_dir)
    if ($state.running? != null) and (not (is-locked $paths.run_lock)) {
        let cur = $state.running
        let updated = (update-state $repo_dir {
            running: null
            last: {
                run_id: ($cur.run_id? | default $"stale-(random int 100000..999999)")
                status: "failed"
                started_at: ($cur.started_at? | default null)
                finished_at: (utcnow)
                error: "build worker exited without writing a result"
                log: ($cur.log? | default null)
                results: []
            }
        })
        if ($notify_thread | is-not-empty) {
            notify-t3 $repo_dir $updated $notify_thread | ignore
        }
    } else if ($notify_thread | is-not-empty) {
        notify-t3 $repo_dir $state $notify_thread | ignore
    }

    let check = (compute-check $repo_dir false)
    if $check.status == "running" {
        print "ota-auto: build already running"
        return
    }
    if $check.status == "up_to_date" {
        print "ota-auto: all configured user/device OTAs are up to date"
        return
    }
    if $check.status == "check_error" {
        log-error $"ota-auto: check failed: ($check.detail)"
        return
    }

    for t in $check.targets {
        print $"ota-auto: ($t.user)/($t.device) needs ($t.latest) \(current ($t.current)\)"
    }
    start-worker $repo_dir $cfg $notify_thread
    print "ota-auto: started background build worker"
}

# Build missing GrapheneOS stable OTAs for all discovered user/device pairs.
# Re-execs under flock so the kernel holds run.lock for the entire lifetime.
def "main auto" [
    --repo: string = ""
    --notify-thread: string = ""
    --retry-failed
    --min-uptime: int = -1 # Override settings.min_uptime_sec (0 disables boot deferral)
] {
    let repo_dir = (resolve-repo-dir $repo)
    let paths = (state-paths $repo_dir)

    if ($env.OTA_LOCK_HELD? | default "") != "1" {
        let base_child = [
            "nu" "--no-config-file" ($SCRIPT_DIR | path join "ota.nu") "auto"
            "--repo" $repo_dir
            "--min-uptime" ($min_uptime | into string)
        ]
        let child_args = (
            $base_child
            | append (if ($notify_thread | is-not-empty) { ["--notify-thread" $notify_thread] } else { [] })
            | append (if $retry_failed { ["--retry-failed"] } else { [] })
        )
        let res = (do { with-env { OTA_LOCK_HELD: "1" } { ^flock -n $paths.run_lock ...$child_args } } | complete)
        if ($res.stdout | is-not-empty) { print --no-newline $res.stdout }
        if ($res.stderr | is-not-empty) { print -e --no-newline $res.stderr }
        if $res.exit_code == 0 {
            return
        }
        if (is-locked $paths.run_lock) {
            print "ota-auto: another build worker is already running"
            return
        }
        exit $res.exit_code
    }

    apply-env $repo_dir
    let cfg = (load-config $repo_dir)
    let settings = $cfg.settings
    let effective_min_uptime = if $min_uptime >= 0 { $min_uptime } else { $settings.min_uptime_sec }

    let run_id = $"run-(date now | date to-timezone UTC | format date '%Y%m%dT%H%M%SZ')-(random int 100000..999999)"
    let log_path = ($paths.logs | path join $"($run_id).log")
    $env.OTA_LOG_FILE = $log_path
    let started_at = (utcnow)

    update-state $repo_dir {
        running: {
            run_id: $run_id
            pid: $nu.pid
            started_at: $started_at
            log: $log_path
        }
    } | ignore
    log-info $"OTA auto-build ($run_id) started"

    let run_outcome = (try {
        wait-for-uptime $effective_min_uptime
        clean-debris $repo_dir $settings.tmpfs_dir | ignore

        let pairs = (discover-pairs $repo_dir)
        if ($pairs | is-empty) {
            error make { msg: $"No signing key pairs found under ($repo_dir | path join 'device')" }
        }

        let state = (read-state $repo_dir)
        let failed_targets = if $retry_failed { {} } else { $state.failed_targets? | default {} }
        let devices = ($pairs | get device | uniq | sort)

        mut acc_results = []
        for device in $devices {
            let users = ($pairs | where device == $device | get user | sort)
            let fetched = (try {
                { ok: true, version: (fetch-latest-version $device), err: "" }
            } catch {|err|
                { ok: false, version: "", err: $"fetch latest stable release failed: ($err.msg)" }
            })
            if not $fetched.ok {
                log-error $"($device): ($fetched.err)"
                for u in $users {
                    $acc_results = ($acc_results | append { user: $u, device: $device, ok: false, error: $fetched.err })
                }
                continue
            }
            let latest = $fetched.version

            mut pending_list = []
            for user in $users {
                let current = (built-version $repo_dir $user $device)
                if ($current != null) and (version-gte $current $latest) {
                    log-info $"($user)/($device): up to date \(($current)\)"
                    $acc_results = ($acc_results | append { user: $user, device: $device, ok: true, skipped: true, version: $current })
                    continue
                }
                let key = $"($user)/($device)"
                let failed = ($failed_targets | get -o $key | default null)
                if ($failed != null) and (($failed.version? | default "") == $latest) {
                    let msg = $"($latest) previously failed; waiting for agent intervention"
                    log-warn $"($key): ($msg)"
                    $acc_results = ($acc_results | append { user: $user, device: $device, ok: false, skipped: true, version: $latest, error: $msg })
                    continue
                }
                $pending_list = ($pending_list | append $user)
            }
            let pending = $pending_list
            if ($pending | is-empty) { continue }

            let official_dir = ($repo_dir | path join "official" $device)
            let avb_pkmd = ($official_dir | path join "avb_pkmd.bin")
            let ota_cert = ($official_dir | path join "ota.crt")
            if not ($avb_pkmd | path exists) or not ($ota_cert | path exists) {
                let msg = $"missing pinned official keys under ($official_dir) \(need avb_pkmd.bin and ota.crt\)"
                log-error $"($device): ($msg)"
                for u in $pending {
                    $acc_results = ($acc_results | append { user: $u, device: $device, ok: false, version: $latest, error: $msg })
                }
                continue
            }

            let stock_base = (pick-work-base $settings $repo_dir --stock)
            let stock_ota = ($stock_base | path join $"stock-($device)-ota_update-($latest).zip")
            log-info $"($device): latest stable ($latest); building for ($pending | str join ', ')"

            let dev_res = (try {
                if not ($stock_ota | path exists) {
                    let url = $"https://releases.grapheneos.org/($device)-ota_update-($latest).zip"
                    log-info $"Downloading ($url) -> ($stock_ota)"
                    download-file $url $stock_ota --user-agent "my-avbroot-setup-ota-auto" --timeout 60
                    let sz_gib = (((ls -D $stock_ota | first | get size | into int) / (1024 * 1024 * 1024)) | math round --precision 2)
                    log-info $"Downloaded ($stock_ota | path basename) \(($sz_gib) GiB\)"
                }

                # Verify ONCE per device, shared across all users for this device.
                verify-ota $stock_ota $avb_pkmd $ota_cert $settings

                let dev_cfg = ($cfg.devices | get -o $device | default {})
                let eff_modules = (resolve-module-list ($dev_cfg.modules? | default null) $cfg.modules)

                mut user_results = []
                for user in $pending {
                    let u_res = (try {
                        let out_dir = ($repo_dir | path join "ota" $user $device)
                        patch-single-ota {
                            repo: $repo_dir
                            settings: $settings
                            module_defs: $cfg.modules
                            module_overrides: {}
                            input: $stock_ota
                            output: ""
                            output_dir: $out_dir
                            device_dir: ($repo_dir | path join "device" $user $device)
                            verify_dir: $official_dir
                            modules: $eff_modules
                            skip_verify: true
                            skip_custota: false
                            debug_shell: false
                        } | ignore

                        let current = (built-version $repo_dir $user $device)
                        if $current != $latest {
                            error make { msg: $"update info version '($current)' != expected '($latest)'" }
                        }
                        prune-outputs $out_dir $device $settings.keep_builds
                        { user: $user, device: $device, ok: true, version: $latest }
                    } catch {|err|
                        log-error $"($user)/($device): build failed: ($err.msg)"
                        { user: $user, device: $device, ok: false, version: $latest, error: $err.msg }
                    })
                    $user_results = ($user_results | append $u_res)
                }
                $user_results
            } catch {|err|
                log-error $"($device): stock OTA preparation failed: ($err.msg)"
                $pending | each {|u|
                    { user: $u, device: $device, ok: false, version: $latest, error: $"stock OTA preparation failed: ($err.msg)" }
                }
            })

            $acc_results = ($acc_results | append $dev_res)
            if ($stock_ota | path exists) {
                log-info $"Removing temporary stock OTA: ($stock_ota)"
                rm -f $stock_ota
            }
        }

        let failed = (
            $acc_results
            | where {|r| (not ($r.ok? | default false)) and (not ($r.skipped? | default false)) }
            | each {|r| $"($r.user)/($r.device): ($r.error? | default 'failed')" }
        )
        {
            results: $acc_results
            error: (if ($failed | is-not-empty) { $failed | str join "; " } else { null })
        }
    } catch {|err|
        log-error $"OTA auto-build crashed: ($err.msg)"
        {
            results: [{ user: null, device: null, ok: false, error: $err.msg }]
            error: $err.msg
        }
    })

    let results = $run_outcome.results
    let overall_error = $run_outcome.error
    let status = if $overall_error == null { "success" } else { "failed" }
    let finished_at = (utcnow)

    let prev_state = (read-state $repo_dir)
    mut failed_targets_next = ($prev_state.failed_targets? | default {})
    for r in $results {
        if ($r.user? == null) or ($r.device? == null) { continue }
        let key = $"($r.user)/($r.device)"
        if ($r.ok? | default false) {
            if ($key in ($failed_targets_next | columns)) {
                $failed_targets_next = ($failed_targets_next | reject $key)
            }
        } else if (not ($r.skipped? | default false)) and ($r.version? != null) {
            $failed_targets_next = ($failed_targets_next | upsert $key {
                version: $r.version
                run_id: $run_id
                failed_at: $finished_at
                error: ($r.error? | default "failed")
            })
        }
    }

    let final_state = (update-state $repo_dir {
        running: null
        last: {
            run_id: $run_id
            status: $status
            started_at: $started_at
            finished_at: $finished_at
            error: $overall_error
            results: $results
            log: $log_path
        }
        failed_targets: $failed_targets_next
    })

    log-info $"OTA auto-build ($run_id) finished: ($status)"
    if $status == "failed" and ($notify_thread | is-not-empty) {
        notify-t3 $repo_dir $final_state $notify_thread | ignore
    }

    if $status != "success" {
        exit 1
    }
}
