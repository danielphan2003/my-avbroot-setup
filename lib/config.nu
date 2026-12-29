# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

use sys.nu [fetch-text]

export const RELEASES_BASE = "https://releases.grapheneos.org"

export const DEFAULT_SETTINGS = {
    keep_builds: 2
    min_uptime_sec: 300
    rayon_threads: 4
    nice: 19
    ionice_class: "idle"
    cpu_quota: "400%"
    tmpfs_dir: "/dev/shm"
    min_tmpfs_gib: 10
    min_stock_tmpfs_gib: 12
}

export def load-config [repo: string]: nothing -> record {
    let local_path = ($repo | path join "config.toml")
    let fallback_path = ($env.OTA_DEFAULT_CONFIG? | default "")
    let path = if ($local_path | path exists) {
        $local_path
    } else if ($fallback_path | is-not-empty) and ($fallback_path | path exists) {
        $fallback_path
    } else {
        ""
    }
    let raw = if ($path | is-not-empty) {
        open --raw $path | from toml
    } else {
        {}
    }
    let settings = ($DEFAULT_SETTINGS | merge ($raw.settings? | default {}))
    {
        settings: $settings
        modules: ($raw.modules? | default {})
        devices: ($raw.devices? | default {})
        profiles: ($raw.profiles? | default {})
    }
}

export def discover-pairs [repo: string]: nothing -> list<record> {
    let device_root = ($repo | path join "device")
    if not ($device_root | path exists) {
        return []
    }

    let users = (
        ls -s $device_root
        | where type == dir and not ($it.name | str starts-with ".")
        | get name
        | sort
    )

    mut pairs = []
    for user in $users {
        let user_dir = ($device_root | path join $user)
        let devs = (
            ls -s $user_dir
            | where type == dir and not ($it.name | str starts-with ".")
            | get name
            | sort
        )
        for device in $devs {
            let dev_dir = ($user_dir | path join $device)
            let ok = (
                ["avb.key" "ota.key" "ota.crt"]
                | all {|f| ($dev_dir | path join $f | path exists) }
            )
            if $ok {
                $pairs = ($pairs | append { user: $user, device: $device, dir: $dev_dir })
            }
        }
    }
    $pairs
}

export def version-tuple [version: string]: nothing -> list<int> {
    $version | parse -r '(?P<n>\d+)' | get n | each {|n| $n | into int }
}

export def version-gte [a: string, b: string]: nothing -> bool {
    let ta = (version-tuple $a)
    let tb = (version-tuple $b)
    let max_len = ([($ta | length) ($tb | length)] | math max)
    for i in 0..<$max_len {
        let va = ($ta | get -o $i | default 0)
        let vb = ($tb | get -o $i | default 0)
        if $va > $vb { return true }
        if $va < $vb { return false }
    }
    true
}

export def built-version [repo: string, user: string, device: string] {
    let out_dir = ($repo | path join "ota" $user $device)
    let info_path = ($out_dir | path join $"($device).json")
    if not ($info_path | path exists) {
        return null
    }
    let info = (try { open --raw $info_path | from json } catch { return null })
    let loc_ota = ($info.full?.location_ota? | default "")
    let loc_csig = ($info.full?.location_csig? | default "")
    if ($loc_ota | is-empty) or ($loc_csig | is-empty) {
        return null
    }
    if not ($out_dir | path join $loc_ota | path exists) or not ($out_dir | path join $loc_csig | path exists) {
        return null
    }
    let matches = ($loc_ota | path basename | parse -r '-ota_update-(?P<v>\d+(?:\.\d+)*)\.')
    if ($matches | is-empty) {
        return null
    }
    $matches | first | get v
}

export def fetch-latest-version [device: string]: nothing -> string {
    let url = $"($RELEASES_BASE)/($device)-stable"
    let body = (fetch-text $url --user-agent "my-avbroot-setup-ota-auto" --timeout 30)
    let lines = ($body | str trim | lines | where {|l| $l | is-not-empty })
    if ($lines | is-empty) {
        error make { msg: $"Empty response from ($url)" }
    }
    let version = ($lines | first | str trim | split row -r '\s+' | first)
    if not ($version =~ '^\d{8,}$') {
        error make { msg: $"Unexpected release line from ($url): ($lines | first)" }
    }
    $version
}

export def zip-list [zip_path: string]: nothing -> list<string> {
    ^unzip -Z1 $zip_path | lines | where {|l| $l | is-not-empty }
}

export def zip-read-text [zip_path: string, member: string]: nothing -> string {
    ^unzip -p $zip_path $member
}

export def parse-ota-metadata [ota_zip: string]: nothing -> record {
    zip-read-text $ota_zip "META-INF/com/android/metadata"
    | lines
    | each {|l| $l | str trim }
    | where {|l| $l | is-not-empty }
    | reduce --fold {} {|line, acc|
        let idx = ($line | str index-of "=")
        if $idx == -1 {
            error make { msg: $"Bad OTA metadata line: ($line)" }
        }
        let k = ($line | str substring ..<$idx)
        let v = ($line | str substring ($idx + 1)..)
        $acc | upsert $k $v
    }
}
