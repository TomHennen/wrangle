#!/bin/bash
# Uses the committed Cargo.lock, or resolves one that skips versions inside the
# publish-age cooldown and stages it in <out_dir> for the other jobs.
# Writes `generated=true|false` to $GITHUB_OUTPUT.
#
# Usage: build/actions/rust/lockfile/generate_lockfile.sh <path> <out_dir>

set -euo pipefail
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/cargo_package.sh
source "$SCRIPT_DIR/../../../../lib/cargo_package.sh"

# Older Cargo ignores the min-publish-age setting without an error.
MIN_CARGO_MINOR=100

cargo_supports_min_publish_age() {
    local version="$1"
    [[ "$version" =~ ^([0-9]+)\.([0-9]+)\. ]] || return 1
    (( BASH_REMATCH[1] > 1 || BASH_REMATCH[2] >= MIN_CARGO_MINOR ))
}

main() {
    if [[ $# -ne 2 ]]; then
        printf 'Usage: %s <path> <out_dir>\n' "$0" >&2
        exit 1
    fi
    local path="$1" out_dir="$2"

    if [[ -f "$path/Cargo.lock" ]]; then
        printf 'Using the committed Cargo.lock.\n'
        printf 'generated=false\n' >> "$GITHUB_OUTPUT"
        return 0
    fi

    local version
    version="$(cd "$path" && cargo --version | cut -d' ' -f2)"
    if ! cargo_supports_min_publish_age "$version"; then
        printf 'Error: Cargo %s cannot apply min-publish-age (needs 1.%s+). Commit a Cargo.lock or use a newer toolchain.\n' \
            "$version" "$MIN_CARGO_MINOR" >&2
        exit 1
    fi

    printf 'No committed Cargo.lock; resolving one with min-publish-age "%s".\n' "$WRANGLE_MIN_PUBLISH_AGE"
    ( cd "$path" && cargo_with_cooldown generate-lockfile )
    if [[ ! -f "$path/Cargo.lock" ]]; then
        printf 'Error: Cargo wrote no Cargo.lock in %s; path must be the workspace root.\n' "$path" >&2
        exit 1
    fi
    mkdir -p "$out_dir"
    mv "$path/Cargo.lock" "$out_dir/Cargo.lock"
    printf 'generated=true\n' >> "$GITHUB_OUTPUT"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
