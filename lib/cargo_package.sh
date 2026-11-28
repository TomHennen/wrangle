#!/bin/bash
# Package one crate without compiling it, and place a lockfile Cargo will not
# treat as a dirty tree. Runs no dependency code.
#
# Usage: cargo_package.sh package <path> [<package>]       prints the .crate path
#        cargo_package.sh identity <path> [<package>]      prints <name>\t<version>\t<target_dir>
#        cargo_package.sh place-lockfile <path> <lockfile> [<git-exclude: true|false>]

set -euo pipefail
set -f

# Cargo resolves a fresh lockfile under --locked when none exists.
require_lockfile() {
    local path="$1"
    if [[ ! -f "$path/Cargo.lock" ]]; then
        printf 'wrangle: no Cargo.lock in %s (path must be the directory holding the workspace Cargo.lock)\n' "$path" >&2
        return 1
    fi
}

cargo_package_identity() {
    local path="$1" package="${2:-}"
    local metadata
    metadata="$(cd "$path" && cargo metadata --no-deps --format-version 1)"
    local selected
    if [[ -n "$package" ]]; then
        selected="$(jq -c --arg p "$package" '[.packages[] | select(.name == $p)]' <<<"$metadata")"
    else
        selected="$(jq -c '.workspace_default_members as $m | [.packages[] | select(.id as $id | $m | index($id))]' <<<"$metadata")"
    fi
    if [[ "$(jq 'length' <<<"$selected")" != "1" ]]; then
        printf 'wrangle: expected exactly one package in %s, found: %s. Set the package input.\n' \
            "$path" "$(jq -r 'map(.name) | join(" ")' <<<"$selected")" >&2
        return 1
    fi
    jq -r --argjson s "$selected" '[$s[0].name, $s[0].version, .target_directory] | @tsv' <<<"$metadata"
}

cargo_package_crate() {
    local path="$1" package="${2:-}"
    require_lockfile "$path"
    local name version target_dir
    IFS=$'\t' read -r name version target_dir < <(cargo_package_identity "$path" "$package")
    [[ -n "$name" && -n "$version" && -n "$target_dir" ]] || return 1
    local crate="$target_dir/package/$name-$version.crate"
    rm -f "$crate"
    ( cd "$path" && cargo package --no-verify --locked --package "$name" ) >&2
    if [[ ! -f "$crate" ]]; then
        printf 'wrangle: cargo package did not write %s\n' "$crate" >&2
        return 1
    fi
    printf '%s\n' "$crate"
}

place_lockfile() {
    local path="$1" lockfile="$2" git_exclude="${3:-true}"
    if [[ ! -f "$lockfile" ]]; then
        printf 'wrangle: no lockfile at %s\n' "$lockfile" >&2
        return 1
    fi
    if [[ -e "$path/Cargo.lock" ]]; then
        printf 'wrangle: refusing to overwrite %s/Cargo.lock\n' "$path" >&2
        return 1
    fi
    cp "$lockfile" "$path/Cargo.lock"
    [[ "$git_exclude" == "true" ]] || return 0
    local git_dir prefix
    git_dir="$(git -C "$path" rev-parse --absolute-git-dir)"
    prefix="$(git -C "$path" rev-parse --show-prefix)"
    mkdir -p "$git_dir/info"
    printf '/%sCargo.lock\n' "$prefix" >> "$git_dir/info/exclude"
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        package)
            [[ $# -ge 2 && $# -le 3 ]] || { printf 'Usage: %s package <path> [<package>]\n' "$0" >&2; exit 1; }
            cargo_package_crate "$2" "${3:-}"
            ;;
        identity)
            [[ $# -ge 2 && $# -le 3 ]] || { printf 'Usage: %s identity <path> [<package>]\n' "$0" >&2; exit 1; }
            cargo_package_identity "$2" "${3:-}"
            ;;
        place-lockfile)
            [[ $# -ge 3 && $# -le 4 ]] || { printf 'Usage: %s place-lockfile <path> <lockfile> [true|false]\n' "$0" >&2; exit 1; }
            place_lockfile "$2" "$3" "${4:-true}"
            ;;
        *)
            printf 'Usage: %s <package|identity|place-lockfile> ...\n' "$0" >&2
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
