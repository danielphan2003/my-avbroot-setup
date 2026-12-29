# SPDX-FileCopyrightText: 2024-2026 Andrew Gunnerson
# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

use config.nu [version-tuple zip-list]
use fs.nu [add-init-rc ext-append-member ext-extract-member]
use sys.nu [download-file fetch-text log-info log-warn run-cmd]

# https://codeberg.org/chenxiaolong/chenxiaolong
# https://gitlab.com/chenxiaolong/chenxiaolong
# https://github.com/chenxiaolong/chenxiaolong
export const SSH_PUBLIC_KEYS_CHENXIAOLONG = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDOe6/tBnO7xZhAWXRj3ApUYgn+XZ0wnQiXM8B7tPgv4"
    "ecdsa-sha2-nistp521 AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1MjEAAACFBABt85I9r6oUSJuVzyr0QUPbPSz7L2jgZ7EGst/vdFBrGEfA8cUjuExL+UTV9JWtlM0RqRCqCVaExRa9t86OaBLyeAElO3RWOEGU7sxF3K9Is7e/sMdKcoBjrvfHJO8oqXPneowTMDScMREecrd/q1tnq6TLPlhOhrhs5D1PHa84pNsi/Q=="
]

export const OFFICIAL_MODULES = {
    alterinstaller: { repo: "AlterInstaller", prefix: "AlterInstaller", selinux: false }
    bcr: { repo: "BCR", prefix: "BCR", selinux: false }
    custota: { repo: "Custota", prefix: "Custota", selinux: true }
    msd: { repo: "MSD", prefix: "MSD", selinux: true }
    oemunlockonboot: { repo: "OEMUnlockOnBoot", prefix: "OEMUnlockOnBoot", selinux: false }
}

export const ALL_MODULE_NAMES = [
    "alterinstaller"
    "bcr"
    "custota"
    "msd"
    "oemunlockonboot"
    "tce"
]

export def module-needs-selinux [names: list<string>]: nothing -> bool {
    $names | any {|n|
        if $n == "tce" {
            true
        } else if ($n in ($OFFICIAL_MODULES | columns)) {
            $OFFICIAL_MODULES | get $n | get selinux
        } else {
            false
        }
    }
}

export def android-abi []: nothing -> string {
    let arch = (^uname -m | str trim)
    match $arch {
        "x86_64" => "x86_64"
        "i386" | "i486" | "i586" | "i686" => "x86"
        "aarch64" => "arm64-v8a"
        _ if ($arch | str starts-with "armv7") => "armeabi-v7a"
        _ => { error make { msg: $"Unknown architecture: ($arch)" } }
    }
}

export def verify-ssh-sig [zip_path: string, sig_path: string, tmp_dir: string] {
    log-info $"Verifying SSH signature: ($zip_path)"
    let signers = ($tmp_dir | path join "allowed_signers")
    $SSH_PUBLIC_KEYS_CHENXIAOLONG
    | each {|k| $"trusted ($k)" }
    | str join "\n"
    | $in + "\n"
    | save --force --raw $signers

    let res = (do { open --raw $zip_path | ^ssh-keygen -Y verify -f $signers -I trusted -n file -s $sig_path } | complete)
    rm -f $signers
    if $res.exit_code != 0 {
        error make { msg: $"SSH signature verification failed for ($zip_path): ($res.stderr | str trim)" }
    }
}

def version-cmp-key [ver: string]: nothing -> string {
    # Pad numeric chunks for lexicographic ordering matching natural version sort.
    $ver
    | split row -r '([0-9]+)'
    | enumerate
    | each {|item|
        if ($item.item =~ '^\d+$') {
            $item.item | fill --alignment right --character "0" --width 12
        } else {
            $item.item
        }
    }
    | str join ""
}

def cached-official-module [name: string, module_dir: string] {
    let info = ($OFFICIAL_MODULES | get $name)
    if not ($module_dir | path exists) {
        return null
    }
    let pattern = $"($info.prefix)-*-release.zip"
    let matches = (
        try {
            glob ($module_dir | path join $pattern)
            | where {|z| ($"($z).sig" | path exists) }
            | each {|z|
                let base = ($z | path basename)
                let ver = ($base | str replace $"($info.prefix)-" "" | str replace "-release.zip" "")
                { key: (version-cmp-key $ver), zip: $z, sig: $"($z).sig" }
            }
            | sort-by key --reverse
        } catch {
            []
        }
    )
    if ($matches | is-empty) {
        return null
    }
    let best = ($matches | first)
    { zip: $best.zip, sig: $best.sig }
}

export def ensure-official-module [
    name: string
    module_dir: string
    token: string = ""
]: nothing -> record {
    let info = ($OFFICIAL_MODULES | get $name)
    let api_url = $"https://api.github.com/repos/chenxiaolong/($info.repo)/tags"
    mkdir $module_dir

    try {
        log-info $"Fetching latest release tag: ($info.repo)"
        let tags = (fetch-text $api_url --token $token --accept "application/vnd.github+json" --timeout 30 | from json)
        if ($tags | is-empty) {
            error make { msg: $"No tags found for chenxiaolong/($info.repo)" }
        }
        let tag = ($tags | first | get name)
        let ver = ($tag | str replace -r '^v' '')
        let filename = $"($info.prefix)-($ver)-release.zip"
        let zip_path = ($module_dir | path join $filename)
        let sig_path = $"($zip_path).sig"
        let base_url = $"https://github.com/chenxiaolong/($info.repo)/releases/download/($tag)/($filename)"

        log-info $"Latest release for ($info.repo) is ($tag)"
        if not ($zip_path | path exists) {
            log-info $"Downloading ($filename)"
            download-file $base_url $zip_path --token $token --accept "application/octet-stream"
        }
        if not ($sig_path | path exists) {
            log-info $"Downloading ($filename).sig"
            download-file $"($base_url).sig" $sig_path --token $token --accept "application/octet-stream"
        }
        { zip: $zip_path, sig: $sig_path }
    } catch {|err|
        let cached = (cached-official-module $name $module_dir)
        if $cached == null {
            error make { msg: $"Failed to fetch ($info.repo) and no cached copy found: ($err.msg)" }
        }
        log-warn $"Failed to fetch latest ($info.repo) release; using cached ($cached.zip | path basename)"
        $cached
    }
}

def patch-sepolicies [
    zip_path: string
    exe_member: string
    sepolicies: list<string>
    tmp_dir: string
    --subcmd: string = ""
] {
    let exe_path = ($tmp_dir | path join ($exe_member | path basename))
    ^unzip -p $zip_path $exe_member | save --force --raw $exe_path
    ^chmod 700 $exe_path

    for pol in $sepolicies {
        log-info $"Patching SELinux policy with ($exe_member): ($pol)"
        let argv = if ($subcmd | is-not-empty) {
            [$exe_path $subcmd "--source" $pol "--target" $pol]
        } else {
            [$exe_path "--source" $pol "--target" $pol]
        }
        run-cmd $argv
    }

    rm -f $exe_path
}

export def inject-module [
    name: string
    zip_path: string
    sig_path: string
    sys_fs: record
    sepolicies: list<string>
    tmp_dir: string
]: nothing -> record {
    if ($name in ($OFFICIAL_MODULES | columns)) {
        verify-ssh-sig $zip_path $sig_path $tmp_dir
    }

    let entries = (zip-list $zip_path)
    let abi = (android-abi)
    mut fs = $sys_fs

    match $name {
        "alterinstaller" => {
            log-info $"Injecting AlterInstaller: ($zip_path)"
            let apk = ($entries | where {|e| $e | str ends-with ".apk" } | first)
            let dest = "system/bin/alterinstaller.apk"
            $fs = (ext-extract-member $fs $zip_path $apk --dest $dest)
            $fs = (add-init-rc $fs {
                name: "alterinstaller_backup"
                command: ["/system/bin/cp" "/data/system/packages.xml" "/data/local/tmp/AlterInstaller.backup.xml"]
                class: "main"
                user: "system"
                group: "shell"
                seclabel: "u:r:su:s0"
                condition: "post-fs-data"
                blocking: true
            })
            $fs = (add-init-rc $fs {
                name: "alterinstaller_exec"
                command: [
                    "/system/bin/app_process" "/"
                    "com.chiller3.alterinstaller.Main" "apply"
                    "/data/local/tmp/AlterInstaller.json"
                    "/data/system/packages.xml"
                    "/data/system/packages.xml"
                ]
                class: "main"
                user: "system"
                group: "system"
                seclabel: "u:r:su:s0"
                env: { CLASSPATH: $"/($dest)" }
                condition: "post-fs-data"
                blocking: true
            })
        }
        "bcr" => {
            log-info $"Injecting BCR: ($zip_path)"
            mut apk = ""
            for e in $entries {
                if ($e | str ends-with ".apk") or ($e | str ends-with ".xml") {
                    if ($e | str ends-with ".apk") { $apk = $e }
                    $fs = (ext-extract-member $fs $zip_path $e)
                }
            }
            if ($apk | is-empty) { error make { msg: $"No APK found in BCR zip: ($zip_path)" } }
            $fs = (add-init-rc $fs {
                name: "bcr_remove_hard_restrictions"
                command: ["/system/bin/app_process" "/" "com.chiller3.bcr.standalone.RemoveHardRestrictionsKt"]
                class: "main"
                user: "system"
                group: "system"
                seclabel: "u:r:su:s0"
                env: { CLASSPATH: $"/($apk)" }
            })
        }
        "custota" => {
            log-info $"Injecting Custota: ($zip_path)"
            for e in $entries {
                if ($e | str ends-with ".apk") or ($e | str ends-with ".xml") {
                    $fs = (ext-extract-member $fs $zip_path $e)
                }
            }
            patch-sepolicies $zip_path $"custota-selinux.($abi)" $sepolicies $tmp_dir
            log-info "Adding Custota seapp context: system/etc/selinux/plat_seapp_contexts"
            $fs = (ext-append-member $fs $zip_path "plat_seapp_contexts" "system/etc/selinux/plat_seapp_contexts")
        }
        "msd" => {
            log-info $"Injecting MSD: ($zip_path)"
            for e in $entries {
                if $e == "msd-tool.arm64-v8a" {
                    $fs = (ext-extract-member $fs $zip_path $e --dest "system/bin/msd-tool" --mode "755")
                } else if ($e | str ends-with ".apk") {
                    $fs = (ext-extract-member $fs $zip_path $e)
                }
            }
            patch-sepolicies $zip_path $"msd-tool.($abi)" $sepolicies $tmp_dir --subcmd "sepatch"
            log-info "Adding MSD seapp context: system/etc/selinux/plat_seapp_contexts"
            $fs = (ext-append-member $fs $zip_path "plat_seapp_contexts" "system/etc/selinux/plat_seapp_contexts")
            $fs = (add-init-rc $fs {
                name: "msd_daemon"
                command: ["/system/bin/msd-tool" "daemon" "--log-target" "logcat" "--log-level" "debug"]
                class: "main"
                user: "system"
                group: "system"
                seclabel: "u:r:msd_daemon:s0"
                capabilities: ["CHOWN"]
            })
        }
        "oemunlockonboot" => {
            log-info $"Injecting OEMUnlockOnBoot: ($zip_path)"
            let apk = ($entries | where {|e| $e | str ends-with ".apk" } | first)
            let dest = "system/bin/oemunlockonboot.apk"
            $fs = (ext-extract-member $fs $zip_path $apk --dest $dest)
            $fs = (add-init-rc $fs {
                name: "oemunlockonboot"
                command: ["/system/bin/app_process" "/" "com.chiller3.oemunlockonboot.Main"]
                class: "main"
                user: "system"
                group: "system"
                seclabel: "u:r:su:s0"
                env: { CLASSPATH: $"/($dest)" }
            })
        }
        "tce" => {
            log-info $"Injecting TCE: ($zip_path)"
            for e in $entries {
                if $e == "tce-tool.arm64-v8a" {
                    $fs = (ext-extract-member $fs $zip_path $e --dest "system/bin/tce-tool" --mode "755")
                } else if ($e | str ends-with ".apk") {
                    $fs = (ext-extract-member $fs $zip_path $e)
                }
            }
            patch-sepolicies $zip_path $"tce-tool.($abi)" $sepolicies $tmp_dir --subcmd "sepatch"
            log-info "Adding TCE seapp context: system/etc/selinux/plat_seapp_contexts"
            $fs = (ext-append-member $fs $zip_path "plat_seapp_contexts" "system/etc/selinux/plat_seapp_contexts")
            $fs = (add-init-rc $fs {
                name: "tce_init"
                command: ["/system/bin/tce-tool" "nfc-init" "--log-target" "logcat" "--log-level" "debug"]
                class: "main"
                user: "root"
                seclabel: "u:r:tce_init:s0"
                capabilities: ["CHOWN" "DAC_OVERRIDE" "FOWNER" "SYS_ADMIN"]
                condition: "post-fs-data"
                blocking: true
            })
            $fs = (add-init-rc $fs {
                name: "tce_daemon"
                command: ["/system/bin/tce-tool" "daemon" "--log-target" "logcat" "--log-level" "debug"]
                class: "main"
                user: "system"
                group: "system"
                seclabel: "u:r:tce_daemon:s0"
                capabilities: ["DAC_OVERRIDE" "FOWNER" "KILL" "SYS_PTRACE"]
            })
        }
        _ => {
            error make { msg: $"Unknown module: ($name)" }
        }
    }

    $fs
}
