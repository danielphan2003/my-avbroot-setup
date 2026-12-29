# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

use config.nu [zip-list zip-read-text]
use sys.nu [log-info log-warn run-cmd]

def extract-kernel-zip [kernel_zip: string, out_dir: string]: nothing -> record {
    log-info $"Extracting kernel zip: ($kernel_zip)"
    mkdir $out_dir
    let names = (zip-list $kernel_zip)

    let ak = ($names | where {|n| ($n | path basename) == "anykernel.sh" })
    if ($ak | is-empty) {
        error make { msg: $"Missing anykernel.sh in ($kernel_zip)" }
    }
    let img = ($names | where {|n| ($n | path basename) | str starts-with "Image" })
    if ($img | is-empty) {
        error make { msg: $"Missing Image* kernel file in ($kernel_zip)" }
    }

    let ak_text = (zip-read-text $kernel_zip ($ak | first))
    let boot_member = ($img | first)
    let boot_out = ($out_dir | path join ($boot_member | path basename))
    ^unzip -p $kernel_zip $boot_member | save --force --raw $boot_out

    let dtbo_matches = ($names | where {|n| ($n | path basename) == "dtbo.img" })
    let dtbo_out = if ($dtbo_matches | is-not-empty) {
        let p = ($out_dir | path join "dtbo.img")
        ^unzip -p $kernel_zip ($dtbo_matches | first) | save --force --raw $p
        $p
    } else {
        ""
    }

    {
        boot: $boot_out
        dtbo: $dtbo_out
        patch_vendor_kernel_boot: ($ak_text | str contains "vendor_kernel_boot")
    }
}

def patch-and-sign-partition [
    input_ota: string
    work_root: string
    sign_key_avb: string
    pass_avb_env: string
    partition: string
    target: string
    replacement: string
    opts: record
]: nothing -> string {
    let images_dir = ($work_root | path join "images")
    let source = ($images_dir | path join $"($partition).img")
    if not ($source | path exists) {
        mkdir $images_dir
        run-cmd [
            "avbroot" "ota" "extract"
            "--input" $input_ota
            "--directory" $images_dir
            "--partition" $partition
        ] --low-prio --nice $opts.nice --ionice-class $opts.ionice_class --rayon-threads $opts.rayon_threads
    }

    let part_dir = ($work_root | path join $"kern-($partition)")
    rm -rf $part_dir
    mkdir $part_dir

    log-info $"Patching ($partition) image"
    run-cmd ["avbroot" "avb" "unpack" "--quiet" "--input" $source] --cwd $part_dir

    let raw_img = ($part_dir | path join "raw.img")
    if ($opts.ksu_block == $partition) and ($partition | str contains "boot") and ($opts.ksu_mode == "lkm") {
        if not ($opts.ksu_module | path exists) {
            error make { msg: $"KernelSU module not found: ($opts.ksu_module)" }
        }
        let ksu_out = ($part_dir | path join "ksu-out")
        mkdir $ksu_out
        log-info $"Patching KernelSU LKM into ($partition)"
        run-cmd [
            "ksud" "boot-patch"
            "--boot" $raw_img
            "--module" $opts.ksu_module
            "--kmi" $opts.ksu_kmi
            "--out" $ksu_out
        ]
        let patched = (glob ($ksu_out | path join "kernelsu_patched_*.img"))
        if ($patched | is-empty) {
            error make { msg: "KernelSU did not produce a patched image" }
        }
        cp --force ($patched | first) $raw_img
    }

    if ($partition | str contains "boot") {
        run-cmd ["avbroot" "boot" "unpack" "--quiet" "--input" $raw_img] --cwd $part_dir
    }
    if ($replacement | is-not-empty) and ($target | is-not-empty) {
        if not ($replacement | path exists) {
            error make { msg: $"Missing kernel replacement file: ($replacement)" }
        }
        log-info $"Replacing ($partition) ($target).img with ($replacement)"
        cp --force $replacement ($part_dir | path join $"($target).img")
    }
    if ($partition | str contains "boot") {
        run-cmd ["avbroot" "boot" "pack" "--quiet" "--output" $raw_img] --cwd $part_dir
    }

    let modified = ($work_root | path join $"($partition).modified.img")
    run-cmd [
        "avbroot" "avb" "pack" "--quiet"
        "--output" $modified
        "--key" $sign_key_avb
        "--pass-env-var" $pass_avb_env
    ] --cwd $part_dir

    rm -rf $part_dir
    $modified
}

export def prepare-kernel-images [
    input_ota: string
    work_root: string
    sign_key_avb: string
    pass_avb_env: string
    opts: record
]: nothing -> record {
    mut replacements = {}
    mut suffixes = []
    mut boot_path = ($opts.kernel_boot? | default "")
    mut dtbo_path = ($opts.kernel_dtbo? | default "")
    mut patch_vkb = false
    let kzip = ($opts.kernel_zip? | default "")
    let kzip_dir = ($work_root | path join "kernel-zip")

    if ($kzip | is-not-empty) {
        if not ($kzip | path exists) {
            error make { msg: $"Kernel zip not found: ($kzip)" }
        }
        let info = (extract-kernel-zip $kzip $kzip_dir)
        $boot_path = $info.boot
        if ($info.dtbo | is-not-empty) { $dtbo_path = $info.dtbo }
        $patch_vkb = $info.patch_vendor_kernel_boot
    } else if ($opts.ksu_mode? | default "") == "gki" {
        error make { msg: "Kernel zip (--kernel-zip) is required for KernelSU GKI mode" }
    }

    if ($boot_path | is-not-empty) and ($boot_path | path exists) {
        let label = if ($opts.ksu_mode? | default "") == "gki" { "ksu_gki" } else { "custom_kernel" }
        $replacements = ($replacements | upsert "boot" (
            patch-and-sign-partition $input_ota $work_root $sign_key_avb $pass_avb_env "boot" "kernel" $boot_path $opts
        ))
        if $patch_vkb and ($dtbo_path | is-not-empty) and ($dtbo_path | path exists) {
            $replacements = ($replacements | upsert "vendor_kernel_boot" (
                patch-and-sign-partition $input_ota $work_root $sign_key_avb $pass_avb_env "vendor_kernel_boot" "kernel" $boot_path $opts
            ))
            $replacements = ($replacements | upsert "dtbo" (
                patch-and-sign-partition $input_ota $work_root $sign_key_avb $pass_avb_env "dtbo" "raw" $dtbo_path $opts
            ))
        } else if $patch_vkb {
            log-warn "Patching vendor_kernel_boot implies patching dtbo"
        } else if ($dtbo_path | is-not-empty) and ($dtbo_path | path exists) {
            log-warn "Patching dtbo usually means patching vendor_kernel_boot"
            $replacements = ($replacements | upsert "dtbo" (
                patch-and-sign-partition $input_ota $work_root $sign_key_avb $pass_avb_env "dtbo" "raw" $dtbo_path $opts
            ))
        }
        $suffixes = ($suffixes | append $label)
    } else if ($dtbo_path | is-not-empty) and ($dtbo_path | path exists) {
        $replacements = ($replacements | upsert "dtbo" (
            patch-and-sign-partition $input_ota $work_root $sign_key_avb $pass_avb_env "dtbo" "raw" $dtbo_path $opts
        ))
        $suffixes = ($suffixes | append "custom_kernel")
    }

    rm -rf $kzip_dir

    let ksu_block = ($opts.ksu_block? | default "")
    let ksu_mode = ($opts.ksu_mode? | default "")
    if ($ksu_block | is-not-empty) and $ksu_mode == "lkm" {
        let has_custom = ("custom_kernel" in $suffixes)
        if ($has_custom and $ksu_block != "boot") or (not $has_custom and ($ksu_block | str contains "boot")) {
            log-info $"Using KernelSU LKM block: ($ksu_block)"
            $replacements = ($replacements | upsert $ksu_block (
                patch-and-sign-partition $input_ota $work_root $sign_key_avb $pass_avb_env $ksu_block "" "" $opts
            ))
            $suffixes = ($suffixes | append "ksu_lkm")
        }
    } else if ($ksu_block | is-not-empty) and $ksu_mode == "gki" {
        log-warn $"KernelSU GKI mode takes precedence over patching ($ksu_block) with KernelSU LKM"
    }

    { replacements: $replacements, suffixes: $suffixes }
}
