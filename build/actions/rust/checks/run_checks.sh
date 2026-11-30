#!/bin/bash
# Fetches dependencies with the network on, then runs `cargo fmt --check` and
# the tests with Cargo offline.
#
# Usage: build/actions/rust/checks/run_checks.sh <path> <package> <run_fmt>

set -euo pipefail
set -f

main() {
    if [[ $# -ne 3 ]]; then
        printf 'Usage: %s <path> <package> <run_fmt>\n' "$0" >&2
        exit 1
    fi
    local path="$1" package="$2" run_fmt="$3"
    local pkg_args=()
    if [[ -n "$package" ]]; then
        pkg_args=(--package "$package")
    fi

    cd "$path"

    printf '== cargo fetch ==\n'
    cargo fetch --locked

    if [[ "$run_fmt" == "true" ]]; then
        printf '\n== cargo fmt --check ==\n'
        cargo fmt --check "${pkg_args[@]}"
    fi

    printf '\n== cargo test ==\n'
    cargo test --offline --locked "${pkg_args[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
