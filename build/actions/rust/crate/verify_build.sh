#!/bin/bash
# Proves a packaged crate compiles from exactly the files it ships: extract it,
# `cargo fetch --locked` with the network on, then `cargo build --offline
# --locked`. The build runs dependency code (build scripts, proc macros).
#
# Usage: build/actions/rust/crate/verify_build.sh <crate_file> <source_path> <work_dir>

set -euo pipefail
set -f

main() {
    if [[ $# -ne 3 ]]; then
        printf 'Usage: %s <crate_file> <source_path> <work_dir>\n' "$0" >&2
        exit 1
    fi
    local crate="$1" source_path="$2" work_dir="$3"
    local base="${crate##*/}"
    local src="$work_dir/${base%.crate}"

    mkdir -p "$work_dir"
    tar -xzf "$crate" -C "$work_dir"
    if [[ ! -f "$src/Cargo.lock" ]]; then
        printf 'Error: %s carries no Cargo.lock\n' "$base" >&2
        exit 1
    fi

    # The extracted crate sits outside the repo, so pin the toolchain that packaged it.
    RUSTUP_TOOLCHAIN="$(cd "$source_path" && rustup show active-toolchain | cut -d' ' -f1)"
    export RUSTUP_TOOLCHAIN
    cd "$src"

    printf '== cargo fetch ==\n'
    cargo fetch --locked

    printf '\n== cargo build ==\n'
    cargo build --offline --locked
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
