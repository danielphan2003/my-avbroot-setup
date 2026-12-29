# SPDX-FileCopyrightText: 2024-2026 Andrew Gunnerson
# SPDX-FileCopyrightText: 2026 Daniel Phan
# SPDX-License-Identifier: GPL-3.0-only

use sys.nu [log-info]

export def load-contexts [path: string]: nothing -> list<record> {
    open --raw $path
    | lines
    | each {|l| $l | str trim }
    | where {|l| ($l | is-not-empty) and not ($l | str starts-with "#") }
    | each {|l|
        let p = ($l | split row -r '\s+')
        if ($p | length) == 2 {
            { re: ("^(?:" + $p.0 + ")$"), label: $p.1 }
        } else if ($p | length) == 3 and $p.1 == "--" {
            { re: ("^(?:" + $p.0 + ")$"), label: $p.2 }
        } else {
            error make { msg: $"Invalid file_contexts line: ($l)" }
        }
    }
}

export def match-context [contexts: list<record>, abs_path: string] {
    for c in $contexts {
        if ($abs_path =~ $c.re) {
            return $c.label
        }
    }
    error make { msg: $"No SELinux file_context match for ($abs_path)" }
}

export def open-ext-fs [unpacked_dir: string, contexts: list<record>]: nothing -> record {
    let meta_path = ($unpacked_dir | path join "fs_metadata.toml")
    let parsed = (open --raw $meta_path | from toml)
    let by_path = (
        $parsed.entries?
        | default []
        | reduce --fold {} {|e, acc| $acc | upsert $e.path $e }
    )
    {
        meta_path: $meta_path
        tree: ($unpacked_dir | path join "fs_tree")
        contexts: $contexts
        by_path: $by_path
        added: []
    }
}

def normalize-abs [rel_path: string]: nothing -> string {
    let cleaned = ($rel_path | str trim --char "/")
    if ($cleaned | is-empty) { "/" } else { $"/($cleaned)" }
}

def parent-abs [abs_path: string]: nothing -> string {
    if $abs_path == "/" { return "/" }
    let trimmed = ($abs_path | str trim --right --char "/")
    let dir = ($trimmed | path dirname)
    if ($dir | is-empty) or $dir == "." { "/" } else { $dir }
}

def add-entry [fs: record, abs_path: string, file_type: string, mode: string]: nothing -> record {
    if ($abs_path in ($fs.by_path | columns)) {
        return $fs
    }
    let parent = (parent-abs $abs_path)
    if not ($parent in ($fs.by_path | columns)) {
        error make { msg: $"Parent entry missing in fs_metadata.toml: ($parent) for ($abs_path)" }
    }
    let parent_entry = ($fs.by_path | get $parent)
    let label = (match-context $fs.contexts $abs_path)
    log-info $"Adding ($file_type) filesystem entry: ($abs_path)"

    mut entry = {
        path: $abs_path
        file_type: $file_type
        file_mode: $mode
    }
    for field in ["uid" "gid" "atime" "ctime" "mtime" "crtime"] {
        if ($field in ($parent_entry | columns)) {
            let v = ($parent_entry | get $field)
            if $v != null {
                $entry = ($entry | upsert $field $v)
            }
        }
    }
    $entry = ($entry | upsert xattrs { "security.selinux": ($label + '\0') })

    {
        meta_path: $fs.meta_path
        tree: $fs.tree
        contexts: $fs.contexts
        by_path: ($fs.by_path | upsert $abs_path $entry)
        added: ($fs.added | append $entry)
    }
}

export def ext-mkdir [fs: record, rel_path: string, mode: string = "755"]: nothing -> record {
    let abs = (normalize-abs $rel_path)
    if ($abs in ($fs.by_path | columns)) {
        return $fs
    }
    let parts = ($abs | str trim --char "/" | split row "/")
    mut cur_fs = $fs
    mut cur_path = ""
    for part in $parts {
        $cur_path = $"($cur_path)/($part)"
        if not ($cur_path in ($cur_fs.by_path | columns)) {
            $cur_fs = (add-entry $cur_fs $cur_path "Directory" $mode)
        }
    }
    $cur_fs
}

export def ext-add-file [fs: record, rel_path: string, mode: string = "644", parent_mode: string = "755"]: nothing -> record {
    let abs = (normalize-abs $rel_path)
    let parent = (parent-abs $abs)
    mut cur_fs = (ext-mkdir $fs $parent $parent_mode)
    $cur_fs = (add-entry $cur_fs $abs "RegularFile" $mode)

    let tree_path = ($cur_fs.tree | path join ($abs | str trim --left --char "/"))
    mkdir ($tree_path | path dirname)
    $cur_fs
}

export def ext-tree-path [fs: record, rel_path: string]: nothing -> string {
    $fs.tree | path join ($rel_path | str trim --left --char "/")
}

export def ext-extract-member [
    fs: record
    zip_path: string
    member: string
    --dest: string = ""
    --mode: string = "644"
    --parent-mode: string = "755"
]: nothing -> record {
    let target = if ($dest | is-not-empty) { $dest } else { $member }
    let next_fs = (ext-add-file $fs $target $mode $parent_mode)
    let out_file = (ext-tree-path $next_fs $target)
    ^unzip -p $zip_path $member | save --force --raw $out_file
    if $mode == "755" {
        ^chmod 755 $out_file
    }
    $next_fs
}

export def ext-append-member [
    fs: record
    zip_path: string
    member: string
    dest: string
]: nothing -> record {
    let next_fs = (ext-add-file $fs $dest)
    let out_file = (ext-tree-path $next_fs $dest)
    ^unzip -p $zip_path $member | save --append --raw $out_file
    "\n" | save --append --raw $out_file
    $next_fs
}

# Append ONLY newly added [[entries]] so untouched afsr entries stay byte-for-byte intact.
export def ext-flush [fs: record] {
    if ($fs.added | is-empty) {
        return
    }
    let chunk = "\n" + ({ entries: $fs.added } | to toml)
    $chunk | save --append --raw $fs.meta_path
    log-info $"Appended ($fs.added | length) metadata entries to ($fs.meta_path)"
}

def rc-escape [token: string]: nothing -> string {
    $token
    | str replace --all '\' '\\'
    | str replace --all "\n" '\n'
    | str replace --all "\r" '\r'
    | str replace --all "\t" '\t'
    | str replace --all " " '\ '
}

export def add-init-rc [fs: record, spec: record]: nothing -> record {
    let name = $spec.name
    if ($name | str contains "/") {
        error make { msg: $"Invalid init service name: ($name)" }
    }
    let name_esc = (rc-escape $name)
    let cmd_esc = ($spec.command | each {|a| rc-escape $a } | str join " ")

    mut lines = [$"service ($name_esc) ($cmd_esc)"]
    if ($spec.oneshot? | default true) {
        $lines = ($lines | append "    oneshot")
    }
    if ($spec.class? | is-not-empty) {
        $lines = ($lines | append $"    class (rc-escape $spec.class)")
    }
    $lines = ($lines | append $"    user (rc-escape $spec.user)")
    if ($spec.group? | is-not-empty) {
        $lines = ($lines | append $"    group (rc-escape $spec.group)")
    }
    if ($spec.seclabel? | is-not-empty) {
        $lines = ($lines | append $"    seclabel (rc-escape $spec.seclabel)")
    }
    let caps = ($spec.capabilities? | default [])
    if ($caps | is-not-empty) {
        let caps_esc = ($caps | each {|c| rc-escape $c } | str join " ")
        $lines = ($lines | append $"    capabilities ($caps_esc)")
    }
    for kv in ($spec.env? | default {} | transpose key val) {
        $lines = ($lines | append $"    setenv (rc-escape $kv.key) (rc-escape $kv.val)")
    }
    if ($spec.condition? | is-not-empty) {
        $lines = ($lines | append "    disabled")
        $lines = ($lines | append "")
        $lines = ($lines | append $"on ($spec.condition)")
        if ($spec.blocking? | default false) {
            $lines = ($lines | append $"    exec_start ($name_esc)")
        } else {
            $lines = ($lines | append $"    start ($name_esc)")
        }
    }
    let content = ($lines | str join "\n") + "\n"
    let rel_path = $"system/etc/init/($name).rc"
    let next_fs = (ext-add-file $fs $rel_path)
    $content | save --force --raw (ext-tree-path $next_fs $rel_path)
    $next_fs
}
