# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

export def or-default [default: closure] {
    if ($in == null) or (($in | describe) == "string" and ($in | is-empty)) {
        do $default
    } else {
        $in
    }
}

export def utcnow []: nothing -> string {
    date now | date to-timezone UTC | format date "%Y-%m-%dT%H:%M:%SZ"
}

export def log [level: string, msg: string] {
    let ts = (utcnow)
    let line = $"($ts) [($level)] ($msg)"
    print -e $line
    let log_file = ($env.OTA_LOG_FILE? | default "")
    if ($log_file | is-not-empty) {
        $"($line)\n" | save --append --raw $log_file
    }
}

export def log-info [msg: string] { log "INFO" $msg }
export def log-warn [msg: string] { log "WARN" $msg }
export def log-error [msg: string] { log "ERROR" $msg }

export def load-env-file [repo: string]: nothing -> record {
    let env_file = ($repo | path join ".env")
    if not ($env_file | path exists) {
        return {}
    }

    open --raw $env_file
    | lines
    | each {|raw| $raw | str trim }
    | where {|l| ($l | is-not-empty) and not ($l | str starts-with "#") and ($l | str contains "=") }
    | reduce --fold {} {|raw, acc|
        let line = if ($raw | str starts-with "export ") {
            $raw | str substring 7.. | str trim
        } else {
            $raw
        }
        let idx = ($line | str index-of "=")
        let key = ($line | str substring ..<$idx | str trim)
        let val_raw = ($line | str substring ($idx + 1).. | str trim)
        let val = if (($val_raw | str length) >= 2) and (
            (($val_raw | str starts-with '"') and ($val_raw | str ends-with '"')) or
            (($val_raw | str starts-with "'") and ($val_raw | str ends-with "'"))
        ) {
            $val_raw | str substring 1..<-1
        } else {
            $val_raw
        }
        if ($key | is-not-empty) {
            $acc | upsert $key $val
        } else {
            $acc
        }
    }
}

export def build-path-env [current_path: string]: nothing -> string {
    let extras = [
        ("~/.local/state/nix/profiles/home-manager/home-path/bin" | path expand)
        ("~/.local/bin" | path expand)
        "/usr/local/bin"
        "/usr/bin"
        "/bin"
    ] | where {|p| $p | path exists }

    let existing = ($current_path | split row ":" | where {|p| $p | is-not-empty })
    $extras | append $existing | uniq | str join ":"
}

export def apply-env [repo: string] {
    let loaded = (load-env-file $repo)
    load-env $loaded
    let merged_path = (build-path-env ($env.PATH | str join ":"))
    $env.PATH = ($merged_path | split row ":")
}

export def avail-bytes [dir: string]: nothing -> int {
    if not ($dir | path exists) {
        return 0
    }
    let res = (do { ^df -B1 --output=avail $dir } | complete)
    if $res.exit_code != 0 {
        return 0
    }
    let lines = ($res.stdout | lines | skip 1 | where {|l| ($l | str trim | is-not-empty) })
    if ($lines | is-empty) {
        return 0
    }
    $lines | first | str trim | into int
}

export def pick-work-base [settings: record, repo: string, --stock]: nothing -> string {
    let tmpfs_dir = ($settings.tmpfs_dir? | default "/dev/shm")
    let threshold_gib = if $stock {
        $settings.min_stock_tmpfs_gib? | default 12
    } else {
        $settings.min_tmpfs_gib? | default 10
    }
    let threshold_bytes = ($threshold_gib * 1024 * 1024 * 1024)
    let free = (avail-bytes $tmpfs_dir)

    if ($tmpfs_dir | path exists) and $free >= $threshold_bytes {
        let free_gib = (($free / (1024 * 1024 * 1024)) | math round --precision 1)
        log-info $"Using tmpfs ($tmpfs_dir) \(($free_gib) GiB free >= ($threshold_gib) GiB threshold\)"
        return $tmpfs_dir
    }

    let fallback = ($repo | path join "state" "ota" "tmp")
    mkdir $fallback
    let free_gib = (($free / (1024 * 1024 * 1024)) | math round --precision 1)
    log-warn $"Using disk temp dir ($fallback) \(($tmpfs_dir) has ($free_gib) GiB free < ($threshold_gib) GiB\)"
    $fallback
}

export def make-temp-dir [base: string, prefix: string]: nothing -> string {
    mkdir $base
    ^mktemp -d -p $base $"($prefix)-XXXXXX" | str trim
}

export def run-cmd [
    argv: list<string>
    --cwd: string = ""
    --low-prio
    --nice: int = 19
    --ionice-class: string = "idle"
    --rayon-threads: int = 0
] {
    if ($argv | is-empty) {
        error make { msg: "run-cmd called with empty command" }
    }

    let full_cmd = if $low_prio {
        let ionice_flag = match $ionice_class {
            "idle" => "3"
            "best-effort" => "2"
            "realtime" => "1"
            _ => "3"
        }
        let has_nice = (which nice | is-not-empty)
        let has_ionice = (which ionice | is-not-empty)
        let prefix = (
            (if $has_ionice { ["ionice" "-c" $ionice_flag] } else { [] })
            | append (if $has_nice { ["nice" "-n" ($nice | into string)] } else { [] })
        )
        $prefix | append $argv
    } else {
        $argv
    }

    let bin = ($full_cmd | first)
    let args = ($full_cmd | skip 1)
    let log_file = ($env.OTA_LOG_FILE? | default "")
    let prev_rayon = ($env.RAYON_NUM_THREADS? | default "")

    let exec_block = {||
        if $rayon_threads > 0 {
            $env.RAYON_NUM_THREADS = ($rayon_threads | into string)
        }
        if ($log_file | is-not-empty) {
            ^$bin ...$args o+e>| tee { save --append --raw $log_file }
        } else {
            ^$bin ...$args
        }
    }

    if ($cwd | is-not-empty) {
        let prev_cwd = $env.PWD
        cd $cwd
        try {
            do $exec_block
            cd $prev_cwd
        } catch {|err|
            cd $prev_cwd
            if ($prev_rayon | is-not-empty) { $env.RAYON_NUM_THREADS = $prev_rayon }
            error make { msg: $"Command failed: ($argv | str join ' '): ($err.msg)" }
        }
    } else {
        try {
            do $exec_block
        } catch {|err|
            if ($prev_rayon | is-not-empty) { $env.RAYON_NUM_THREADS = $prev_rayon }
            error make { msg: $"Command failed: ($argv | str join ' '): ($err.msg)" }
        }
    }

    if ($prev_rayon | is-not-empty) {
        $env.RAYON_NUM_THREADS = $prev_rayon
    }
}

export def wait-for-uptime [min_uptime_sec: int] {
    if $min_uptime_sec <= 0 or not ("/proc/uptime" | path exists) {
        return
    }
    let uptime_sec = (open --raw /proc/uptime | str trim | split row " " | first | into float | math floor | into int)
    if $uptime_sec < $min_uptime_sec {
        let wait_sec = ($min_uptime_sec - $uptime_sec)
        log-info $"System uptime is ($uptime_sec)s (< ($min_uptime_sec)s); deferring build for ($wait_sec)s"
        sleep ($wait_sec * 1sec)
    }
}

export def state-paths [repo: string]: nothing -> record {
    let state_dir = ($repo | path join "state" "ota")
    let logs_dir = ($state_dir | path join "logs")
    mkdir $state_dir $logs_dir
    {
        dir: $state_dir
        json: ($state_dir | path join "state.json")
        state_lock: ($state_dir | path join "state.lock")
        run_lock: ($state_dir | path join "run.lock")
        logs: $logs_dir
        tmp: ($state_dir | path join "tmp")
    }
}

export def is-locked [lock_path: string]: nothing -> bool {
    if not ($lock_path | path exists) {
        return false
    }
    let res = (do { ^flock -n $lock_path true } | complete)
    $res.exit_code != 0
}

export def read-state [repo: string]: nothing -> record {
    let paths = (state-paths $repo)
    if not ($paths.json | path exists) {
        return {}
    }
    try {
        open --raw $paths.json | from json
    } catch {
        {}
    }
}

export def write-state [repo: string, state: record] {
    let paths = (state-paths $repo)
    let tmp = ($paths.dir | path join $"state.json.($nu.pid).tmp")
    ($state | to json --indent 2) + "\n" | save --force --raw $tmp
    mv --force $tmp $paths.json
}

export def update-state [repo: string, patch: record]: nothing -> record {
    let paths = (state-paths $repo)
    let patch_file = ($paths.dir | path join $"patch.($nu.pid).(random int).json")
    $patch | to json --raw | save --force --raw $patch_file

    # Hold state.lock across the entire read-modify-write via flock.
    let helper = '
        let state_path = $env.OTA_STATE_JSON
        let patch_path = $env.OTA_STATE_PATCH
        let cur = if ($state_path | path exists) {
            try { open --raw $state_path | from json } catch { {} }
        } else {
            {}
        }
        let patch = (open --raw $patch_path | from json)
        let next = ($cur | merge $patch)
        let tmp = $"($state_path).($nu.pid).tmp"
        ($next | to json --indent 2) + "\n" | save --force --raw $tmp
        mv --force $tmp $state_path
    '
    try {
        with-env { OTA_STATE_JSON: $paths.json, OTA_STATE_PATCH: $patch_file } {
            ^flock -w 30 $paths.state_lock nu --no-config-file -c $helper
        }
    } catch {|err|
        rm -f $patch_file
        error make { msg: $"Failed to update state.json: ($err.msg)" }
    }
    rm -f $patch_file
    read-state $repo
}

export def clean-debris [repo: string, tmpfs_dir: string]: nothing -> record {
    mut removed = 0

    let state_tmp = ($repo | path join "state" "ota" "tmp")
    if ($state_tmp | path exists) {
        for entry in (ls -a $state_tmp | where name !~ '/\.\.?$') {
            let base = ($entry.name | path basename)
            if ($base | str starts-with "ota-work-") or ($base | str starts-with "tmp") or ($base | str starts-with "stock-") {
                log-info $"Removing stale temp path: ($entry.name)"
                rm -rf $entry.name
                $removed = ($removed + 1)
            }
        }
    }

    if ($tmpfs_dir | path exists) {
        for entry in (ls -a $tmpfs_dir | where name !~ '/\.\.?$') {
            let base = ($entry.name | path basename)
            if ($base | str starts-with "my-avbroot-setup-") {
                log-info $"Removing stale tmpfs path: ($entry.name)"
                rm -rf $entry.name
                $removed = ($removed + 1)
            }
        }
    }

    let ota_dir = ($repo | path join "ota")
    if ($ota_dir | path exists) {
        let orphans = (
            try {
                glob ($ota_dir | path join "**" "*")
                | where {|p|
                    if ($p | path type) != "file" {
                        return false
                    }
                    let name = ($p | path basename)
                    if ($name | str ends-with ".zip") or ($name | str ends-with ".zip.csig") {
                        return false
                    }
                    ($name =~ '\.zip[A-Za-z0-9]{6}$') or ($name | str ends-with ".part") or ($name | str ends-with ".tmp")
                }
            } catch {
                []
            }
        )
        for path in $orphans {
            log-info $"Removing orphaned partial artifact: ($path)"
            rm -f $path
            $removed = ($removed + 1)
        }
    }

    { removed: $removed }
}

export def download-file [
    url: string
    dest: string
    --user-agent: string = "my-avbroot-setup"
    --accept: string = ""
    --timeout: int = 30
] {
    mkdir ($dest | path dirname)
    let tmp = $"($dest).part"
    rm -f $tmp

    mut args = [
        "-fSL" "--retry" "3" "--retry-delay" "5"
        "--connect-timeout" ($timeout | into string)
        "-A" $user_agent
    ]
    if ($accept | is-not-empty) {
        $args = ($args | append ["-H" $"Accept: ($accept)"])
    }
    $args = ($args | append ["-o" $tmp $url])

    try {
        ^curl ...$args
        mv --force $tmp $dest
    } catch {|err|
        rm -f $tmp
        error make { msg: $"Download failed for ($url): ($err.msg)" }
    }
}

export def fetch-text [
    url: string
    --user-agent: string = "my-avbroot-setup"
    --accept: string = ""
    --timeout: int = 30
]: nothing -> string {
    mut args = [
        "-fsSL"
        "--connect-timeout" ($timeout | into string)
        "--max-time" ($timeout | into string)
        "-A" $user_agent
    ]
    if ($accept | is-not-empty) {
        $args = ($args | append ["-H" $"Accept: ($accept)"])
    }
    $args = ($args | append $url)
    ^curl ...$args
}

# Resolve the latest release tag via GitHub's web redirect without API tokens or rate limits.
export def fetch-github-latest-tag [repo: string, --timeout: int = 30]: nothing -> string {
    let url = $"https://github.com/($repo)/releases/latest"
    let eff = (
        ^curl -fsSL
            --connect-timeout ($timeout | into string)
            --max-time ($timeout | into string)
            -A "my-avbroot-setup"
            -o /dev/null
            -w "%{url_effective}"
            $url
        | str trim
    )
    let tag = ($eff | str trim --right --char "/" | path basename)
    if ($tag | is-empty) or $tag == "latest" {
        error make { msg: $"Could not resolve latest release tag for ($repo) from ($eff)" }
    }
    $tag
}

export def notify-t3 [repo: string, state: record, thread_id: string]: nothing -> bool {
    let last = ($state.last? | default {})
    let run_id = ($last.run_id? | default "")
    if ($thread_id | is-empty) or ($last.status? | default "") != "failed" or ($run_id | is-empty) or ($state.notified_run? | default "") == $run_id {
        return false
    }

    let t3_bins = (which t3)
    let t3 = if ($t3_bins | is-not-empty) {
        $t3_bins | first | get path
    } else {
        "~/.local/bin/t3" | path expand
    }
    if not ($t3 | path exists) {
        log-error $"Cannot notify: t3 CLI not found at ($t3)"
        return false
    }

    mut lines = [
        $"OTA auto-build failed \(run ($run_id)\)."
        $"Project: ($repo)"
    ]
    if ($last.log? | is-not-empty) {
        $lines = ($lines | append $"Log: ($last.log)")
    }
    if ($last.error? | is-not-empty) {
        $lines = ($lines | append $"Error: ($last.error)")
    }
    for r in ($last.results? | default []) {
        if not ($r.ok? | default false) and not ($r.skipped? | default false) {
            $lines = ($lines | append $"- ($r.user)/($r.device): ($r.error? | default 'failed')")
        }
    }
    $lines = ($lines | append [
        ""
        "Investigate the failure, fix it, then rebuild with:"
        $"  nu ($repo | path join 'ota.nu') auto --repo ($repo) --retry-failed"
        "The failed release is held from automatic retries until a new release appears or the manual build runs. Keep secrets out of output."
    ])
    let prompt = ($lines | str join "\n")

    let res = (do { $prompt | ^$t3 thread send $thread_id - } | complete)
    if $res.exit_code != 0 {
        log-error $"t3 thread send failed \(($res.exit_code)\): ($res.stderr | str trim)"
        return false
    }

    update-state $repo { notified_run: $run_id } | ignore
    log-info $"Notified T3 thread ($thread_id) about failed run ($run_id)"
    true
}
