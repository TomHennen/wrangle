#!/bin/bash
# Builds one binary for one target: `cargo fetch --locked` with the network
# on, then `cargo auditable build --release --offline --locked`. Stages
# <bin>-<version>-<target>.tar.gz (.zip on Windows) and the loose binary under
# <out_dir>. Writes archive, bin, version, and toolchain to $GITHUB_OUTPUT.
#
# Usage: build/actions/rust/bin/build_bin.sh <path> <package> <bin> <target> <out_dir>

set -euo pipefail
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/env.sh
source "$SCRIPT_DIR/../../../../lib/env.sh"
# shellcheck source=lib/cargo_package.sh
source "$SCRIPT_DIR/../../../../lib/cargo_package.sh"
# shellcheck source=build/actions/rust/bin/targets.sh
source "$SCRIPT_DIR/targets.sh"

# Prints the binary to build: <bin> when the package has it, or the package's
# only binary when <bin> is empty.
resolve_bin() {
    local path="$1" package="$2" bin="$3" bins
    bins="$(cd "$path" && cargo metadata --no-deps --format-version 1 \
        | jq -r --arg p "$package" '[.packages[] | select(.name == $p) | .targets[] | select(.kind | index("bin")) | .name] | join(" ")')" \
        || return 1
    if [[ -n "$bin" ]]; then
        if [[ " $bins " != *" $bin "* ]]; then
            printf 'Error: package %s has no binary named %s (found: %s)\n' "$package" "$bin" "${bins:-none}" >&2
            return 1
        fi
        printf '%s\n' "$bin"
        return 0
    fi
    if [[ -z "$bins" || "$bins" == *" "* ]]; then
        printf 'Error: expected exactly one binary in package %s, found: %s. Set the bin input.\n' "$package" "${bins:-none}" >&2
        return 1
    fi
    printf '%s\n' "$bins"
}

main() {
    if [[ $# -ne 5 ]]; then
        printf 'Usage: %s <path> <package> <bin> <target> <out_dir>\n' "$0" >&2
        exit 1
    fi
    local path="$1" package="$2" bin="$3" target="$4" out_dir="$5"

    target_runner "$target" >/dev/null
    if [[ ! "$bin" =~ ^([A-Za-z0-9_][A-Za-z0-9_-]*)?$ ]]; then
        printf 'Error: invalid bin name: %s\n' "$bin" >&2
        exit 1
    fi
    require_lockfile "$path"

    local name version target_dir
    IFS=$'\t' read -r name version target_dir < <(cargo_package_identity "$path" "$package")
    [[ -n "$name" && -n "$version" && -n "$target_dir" ]] || exit 1
    bin="$(resolve_bin "$path" "$name" "$bin")"

    local suffix archive
    suffix="$(target_exe_suffix "$target")"
    archive="$bin-$version-$target.$(target_archive_ext "$target")"
    # The archive name becomes the last segment of the VSA's release URL.
    if [[ ! "$archive" =~ ^[A-Za-z0-9._-]+$ ]]; then
        printf 'Error: archive name %s has characters a release URL cannot carry (a version with build metadata is not supported)\n' "$archive" >&2
        exit 1
    fi

    mkdir -p "$out_dir/bin"
    out_dir="$(cd "$out_dir" && pwd)"

    cd "$path"
    printf '== cargo fetch ==\n'
    cargo fetch --locked

    printf '\n== cargo auditable build ==\n'
    cargo auditable build --release --offline --locked --target "$target" --package "$name" --bin "$bin"

    local built="$target_dir/$target/release/$bin$suffix"
    if [[ ! -f "$built" ]]; then
        printf 'Error: cargo did not write %s\n' "$built" >&2
        exit 1
    fi
    cp "$built" "$out_dir/bin/$bin$suffix"
    if [[ "$archive" == *.zip ]]; then
        ( cd "$out_dir/bin" && 7z a -tzip -bso0 "$out_dir/$archive" "$bin$suffix" )
    else
        tar -czf "$out_dir/$archive" -C "$out_dir/bin" "$bin$suffix"
    fi
    printf '\nBuilt %s (sha256:%s)\n' "$archive" "$(sha256sum "$out_dir/$archive" | cut -d' ' -f1)"

    {
        printf 'archive=%s\n' "$archive"
        printf 'bin=%s\n' "$bin"
        printf 'version=%s\n' "$version"
        printf 'toolchain=%s\n' "$(cargo --version | cut -d' ' -f2)"
    } >> "$GITHUB_OUTPUT"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
