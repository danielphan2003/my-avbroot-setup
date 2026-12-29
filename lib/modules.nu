# SPDX-FileCopyrightText: 2024-2026 Andrew Gunnerson
# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

use config.nu [zip-list]
use fs.nu [add-init-rc ext-append-member ext-extract-member]
use sys.nu [download-file fetch-github-latest-tag log-info log-warn run-cmd]

# https://codeberg.org/chenxiaolong/chenxiaolong
# https://gitlab.com/chenxiaolong/chenxiaolong
# https://github.com/chenxiaolong/chenxiaolong
export const SSH_PUBLIC_KEYS_CHENXIAOLONG = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDOe6/tBnO7xZhAWXRj3ApUYgn+XZ0wnQiXM8B7tPgv4"
    "ecdsa-sha2-nistp521 AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1MjEAAACFBABt85I9r6oUSJuVzyr0QUPbPSz7L2jgZ7EGst/vdFBrGEfA8cUjuExL+UTV9JWtlM0RqRCqCVaExRa9t86OaBLyeAElO3RWOEGU7sxF3K9Is7e/sMdKcoBjrvfHJO8oqXPneowTMDScMREecrd/q1tnq6TLPlhOhrhs5D1PHa84pNsi/Q=="
]

export def module-needs-selinux [names: list<string>, module_defs: record]: nothing -> bool {
    $names | any {|n|
        let def = ($module_defs | get -o $n | default {})
        $def.selinux? | default false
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

def verify-sha256 [file_path: string, expected: string] {
    let norm = ($expected | str trim | str lowercase)
    if ($norm | is-empty) { return }
    let actual = (open --raw $file_path | hash sha256 | str lowercase)
    if $actual != $norm {
        error make { msg: $"SHA256 mismatch for ($file_path): expected ($norm), got ($actual)" }
    }
}

def version-cmp-key [ver: string]: nothing -> string {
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

def resolve-path [repo: string, raw: string]: nothing -> string {
    if ($raw | str starts-with "~") {
        $raw | path expand
    } else if ($raw | str starts-with "/") {
        $raw
    } else {
        $repo | path join $raw
    }
}

def cached-github-module [prefix: string, module_dir: string, verify_ssh: bool] {
    if not ($module_dir | path exists) { return null }
    let matches = (
        try {
            glob ($module_dir | path join $"($prefix)-*-release.zip")
            | where {|z| (not $verify_ssh) or ($"($z).sig" | path exists) }
            | each {|z|
                let base = ($z | path basename)
                let ver = ($base | str replace $"($prefix)-" "" | str replace "-release.zip" "")
                {
                    key: (version-cmp-key $ver)
                    zip: $z
                    sig: (if ($"($z).sig" | path exists) { $"($z).sig" } else { "" })
                }
            }
            | sort-by key --reverse
        } catch {
            []
        }
    )
    if ($matches | is-empty) { return null }
    let best = ($matches | first)
    { zip: $best.zip, sig: $best.sig }
}

# Resolve a module declared under [modules.<name>] in config.toml.
# Supports source forms: { github, prefix, [tag] }, { zip, [sig] }, { glob }, { url, [sig_url], [sha256] }.
export def resolve-module-source [
    name: string
    def: record
    repo: string
    module_dir: string
    override_zip: string = ""
]: nothing -> record {
    let verify_ssh = ($def.verify_ssh? | default false)
    let src = ($def.source? | default {})

    if ($override_zip | is-not-empty) {
        let z = (resolve-path $repo $override_zip)
        if not ($z | path exists) {
            error make { msg: $"Override zip not found for module '($name)': ($z)" }
        }
        let s = if ($"($z).sig" | path exists) { $"($z).sig" } else { "" }
        if $verify_ssh and ($s | is-empty) {
            error make { msg: $"Missing SSH signature ($z).sig for module '($name)'" }
        }
        return { name: $name, zip: $z, sig: $s, verify_ssh: $verify_ssh }
    }

    mkdir $module_dir

    if ("github" in ($src | columns)) {
        let gh_repo = $src.github
        let prefix = ($src.prefix? | default ($gh_repo | split row "/" | last))
        let pinned_tag = ($src.tag? | default "")
        try {
            let tag = if ($pinned_tag | is-not-empty) {
                $pinned_tag
            } else {
                log-info $"Checking latest release for ($gh_repo)"
                fetch-github-latest-tag $gh_repo
            }
            let ver = ($tag | str replace -r '^v' '')
            let filename = ($src.asset? | default $"($prefix)-($ver)-release.zip")
            let zip_path = ($module_dir | path join $filename)
            let sig_path = $"($zip_path).sig"
            let base_url = $"https://github.com/($gh_repo)/releases/download/($tag)/($filename)"

            log-info $"Resolved ($name) -> ($gh_repo) ($tag)"
            if not ($zip_path | path exists) {
                log-info $"Downloading ($filename)"
                download-file $base_url $zip_path --accept "application/octet-stream"
            }
            if $verify_ssh and not ($sig_path | path exists) {
                log-info $"Downloading ($filename).sig"
                download-file $"($base_url).sig" $sig_path --accept "application/octet-stream"
            }
            verify-sha256 $zip_path ($src.sha256? | default "")
            { name: $name, zip: $zip_path, sig: (if $verify_ssh { $sig_path } else { "" }), verify_ssh: $verify_ssh }
        } catch {|err|
            let cached = (cached-github-module $prefix $module_dir $verify_ssh)
            if $cached == null {
                error make { msg: $"Failed to fetch ($gh_repo) for module '($name)' and no cached copy found: ($err.msg)" }
            }
            log-warn $"Failed to fetch ($gh_repo); using cached ($cached.zip | path basename)"
            { name: $name, zip: $cached.zip, sig: $cached.sig, verify_ssh: $verify_ssh }
        }
    } else if ("zip" in ($src | columns)) {
        let z = (resolve-path $repo $src.zip)
        if not ($z | path exists) {
            error make { msg: $"Module '($name)' zip not found: ($z)" }
        }
        let s = if ($src.sig? | is-not-empty) {
            resolve-path $repo $src.sig
        } else if ($"($z).sig" | path exists) {
            $"($z).sig"
        } else {
            ""
        }
        if $verify_ssh and (not ($s | is-not-empty) or not ($s | path exists)) {
            error make { msg: $"Missing SSH signature for module '($name)': ($s)" }
        }
        verify-sha256 $z ($src.sha256? | default "")
        { name: $name, zip: $z, sig: $s, verify_ssh: $verify_ssh }
    } else if ("glob" in ($src | columns)) {
        let pattern = (resolve-path $repo $src.glob)
        let matches = (
            try {
                glob $pattern
                | where {|p| ($p | path type) == "file" }
                | each {|p| { path: $p, modified: (ls -D $p | first | get modified) } }
                | sort-by modified --reverse
            } catch {
                []
            }
        )
        if ($matches | is-empty) {
            error make { msg: $"No module zip matched glob for '($name)': ($pattern)" }
        }
        let z = ($matches | first | get path)
        let s = if ($"($z).sig" | path exists) { $"($z).sig" } else { "" }
        if $verify_ssh and ($s | is-empty) {
            error make { msg: $"Missing SSH signature ($z).sig for module '($name)'" }
        }
        log-info $"Resolved ($name) -> ($z | path basename)"
        { name: $name, zip: $z, sig: $s, verify_ssh: $verify_ssh }
    } else if ("url" in ($src | columns)) {
        let url = $src.url
        let filename = ($src.filename? | default ($url | split row "?" | first | path basename))
        let zip_path = ($module_dir | path join $filename)
        let sig_path = $"($zip_path).sig"
        if not ($zip_path | path exists) {
            log-info $"Downloading ($url)"
            download-file $url $zip_path
        }
        let sig_url = ($src.sig_url? | default "")
        if $verify_ssh and not ($sig_path | path exists) {
            if ($sig_url | is-empty) {
                error make { msg: $"Module '($name)' sets verify_ssh=true but has no sig_url" }
            }
            download-file $sig_url $sig_path
        }
        verify-sha256 $zip_path ($src.sha256? | default "")
        { name: $name, zip: $zip_path, sig: (if $verify_ssh { $sig_path } else { "" }), verify_ssh: $verify_ssh }
    } else {
        error make { msg: $"Module '($name)' has no valid source in config.toml \(use github, zip, glob, or url\)" }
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
    mod: record
    sys_fs: record
    sepolicies: list<string>
    tmp_dir: string
]: nothing -> record {
    let name = $mod.name
    let zip_path = $mod.zip
    let sig_path = ($mod.sig? | default "")
    if ($mod.verify_ssh? | default false) {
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
            # Generic rootless module injection for custom config.toml [modules.<name>] entries.
            log-info $"Injecting custom module ($name): ($zip_path)"
            for e in $entries {
                if ($e | str ends-with ".apk") or ($e | str ends-with ".xml") {
                    $fs = (ext-extract-member $fs $zip_path $e)
                }
            }
            if "plat_seapp_contexts" in $entries {
                $fs = (ext-append-member $fs $zip_path "plat_seapp_contexts" "system/etc/selinux/plat_seapp_contexts")
            }
        }
    }

    $fs
}
