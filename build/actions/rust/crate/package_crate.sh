#!/bin/bash
# Packages one crate with `cargo package --no-verify --locked` (no dependency
# code runs) and stages it in <dist_dir>. Writes name, version, crate-file,
# digest, toolchain, shortname, and metadata-dir to $GITHUB_OUTPUT.
#
# Usage: build/actions/rust/crate/package_crate.sh <path> <package> <dist_dir>

set -euo pipefail
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/cargo_package.sh
source "$SCRIPT_DIR/../../../../lib/cargo_package.sh"
# shellcheck source=lib/shortname.sh
source "$SCRIPT_DIR/../../../../lib/shortname.sh"

main() {
    if [[ $# -ne 3 ]]; then
        printf 'Usage: %s <path> <package> <dist_dir>\n' "$0" >&2
        exit 1
    fi
    local path="$1" package="$2" dist_dir="$3"

    local toolchain
    toolchain="$(cd "$path" && cargo --version | cut -d' ' -f2)"
    require_release_toolchain "$toolchain"

    local name version target_dir crate
    IFS=$'\t' read -r name version target_dir < <(cargo_package_identity "$path" "$package")
    crate="$(cargo_package_crate "$path" "$package")"

    mkdir -p "$dist_dir"
    cp "$crate" "$dist_dir/"
    local digest
    digest="$(sha256sum "$crate" | cut -d' ' -f1)"
    printf 'Packaged %s (sha256:%s) with Cargo %s\n' "${crate##*/}" "$digest" "$toolchain"

    local shortname
    shortname="$(derive_shortname "$path")"
    {
        printf 'name=%s\n' "$name"
        printf 'version=%s\n' "$version"
        printf 'crate-file=%s\n' "${crate##*/}"
        printf 'digest=%s\n' "$digest"
        printf 'toolchain=%s\n' "$toolchain"
        printf 'shortname=%s\n' "$shortname"
        printf 'metadata-dir=%s\n' "$(metadata_dir crate "$shortname")"
    } >> "$GITHUB_OUTPUT"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
