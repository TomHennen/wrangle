#!/bin/bash
# Package one crate without compiling it, and place a lockfile Cargo will not
# treat as a dirty tree. Runs no dependency code.
#
# Usage: cargo_package.sh package <path> [<package>]       prints the .crate path
#        cargo_package.sh identity <path> [<package>]      prints <name>\t<version>\t<target_dir>
#        cargo_package.sh place-lockfile <path> <lockfile>

set -euo pipefail
set -f

# Test seam: nothing outside the bats suites sets it.
WRANGLE_MIN_PUBLISH_AGE="${WRANGLE_MIN_PUBLISH_AGE:-7 days}"

# Runs cargo with the publish-age cooldown as --config flags, which outrank a
# checked-in .cargo/config.toml that would relax it.
cargo_with_cooldown() {
    if [[ ! "$WRANGLE_MIN_PUBLISH_AGE" =~ ^[0-9]+\ days$ ]]; then
        printf 'wrangle: invalid WRANGLE_MIN_PUBLISH_AGE: %s\n' "$WRANGLE_MIN_PUBLISH_AGE" >&2
        return 1
    fi
    cargo "$@" \
        --config "registry.global-min-publish-age=\"$WRANGLE_MIN_PUBLISH_AGE\"" \
        --config "registries.crates-io.min-publish-age=\"$WRANGLE_MIN_PUBLISH_AGE\"" \
        --config 'resolver.incompatible-publish-age="deny"'
}

# Only a released Cargo can be reinstalled to reproduce the .crate bytes at publish.
require_release_toolchain() {
    if [[ ! "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'wrangle: toolchain must be a released Cargo version (X.Y.Z), got: %s\n' "${1:-<empty>}" >&2
        return 1
    fi
}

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
    local path="$1" lockfile="$2"
    if [[ ! -f "$lockfile" ]]; then
        printf 'wrangle: no lockfile at %s\n' "$lockfile" >&2
        return 1
    fi
    if [[ -e "$path/Cargo.lock" ]]; then
        printf 'wrangle: refusing to overwrite %s/Cargo.lock\n' "$path" >&2
        return 1
    fi
    cp "$lockfile" "$path/Cargo.lock"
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
            [[ $# -eq 3 ]] || { printf 'Usage: %s place-lockfile <path> <lockfile>\n' "$0" >&2; exit 1; }
            place_lockfile "$2" "$3"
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
