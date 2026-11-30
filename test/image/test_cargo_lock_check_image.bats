#!/usr/bin/env bats

# Integration test: the locally-built cargo-lock-check image under the adapter
# contract, against the real crates.io sparse index (network egress, as its
# catalog entry grants). The locked versions are years old, so the result does
# not depend on the day the test runs and the rate-limited API is never called.

setup_file() {
    load "../lib/bats_helpers"
    load "../lib/image_test_harness.sh"
    command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 || return 0
    if wrangle_prebuilt_image wrangle-cargo-lock-check:test; then return 0; fi
    local root
    root="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    docker build -q -f "$root/tools/cargo-lock-check/Dockerfile" \
        -t wrangle-cargo-lock-check:test "$root" >/dev/null
}

setup() {
    load "../lib/bats_helpers"
    load "../lib/image_test_harness.sh"
    wrangle_require_docker
    docker image inspect wrangle-cargo-lock-check:test >/dev/null 2>&1 \
        || skip_or_fail "local cargo-lock-check image (wrangle-cargo-lock-check:test) not built"

    TMP_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/wrangle-clc-img.XXXXXX")"
    SRC="$TMP_DIR/src"
    OUT="$TMP_DIR/out"
    mkdir -p "$SRC" "$OUT"
    export TMP_DIR SRC OUT
}

teardown() {
    [[ -n "${TMP_DIR:-}" ]] && rm -rf "$TMP_DIR"
}

_old_lock() {
    cat > "$SRC/Cargo.lock" <<'TOML'
version = 4

[[package]]
name = "app"
version = "0.1.0"
dependencies = ["cfg-if", "serde"]

[[package]]
name = "cfg-if"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "baf1de4339761588bc0619e3cbc0120ee582ebb74b53b4efbf79117bd2da40fd"

[[package]]
name = "serde"
version = "1.0.100"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "f4473e8506b213730ff2061073b48fa51dcc66349219e2e7c5608f0296a1d95a"
TOML
}

@test "cargo-lock-check image: crates.io versions -> exit 0 (read from the live index)" {
    _old_lock
    run wrangle_image_scan wrangle-cargo-lock-check:test "$SRC" "$OUT" bridge
    [ "$status" -eq 0 ]
    wrangle_assert_sarif "$OUT"
    [ "$(jq '[.runs[].results[]] | length' "$OUT/output.sarif")" -eq 0 ]
    wrangle_assert_src_unchanged "$SRC" 1
}

@test "cargo-lock-check image: version and crate absent from the live index -> exit 1 (CLC006)" {
    _old_lock
    printf '\n[[package]]\nname = "serde"\nversion = "0.0.999"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' >> "$SRC/Cargo.lock"
    printf '\n[[package]]\nname = "zz-no-such-crate-wrangle-test"\nversion = "1.0.0"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' >> "$SRC/Cargo.lock"
    run wrangle_image_scan wrangle-cargo-lock-check:test "$SRC" "$OUT" bridge
    [ "$status" -eq 1 ]
    [ "$(jq -r '[.runs[].results[].ruleId] | join(",")' "$OUT/output.sarif")" = "CLC006,CLC006" ]
}

@test "cargo-lock-check image: checksum differs from the live index -> exit 1 (CLC007)" {
    _old_lock
    sed -i 's/^checksum = "f4473e85/checksum = "00000000/' "$SRC/Cargo.lock"
    run wrangle_image_scan wrangle-cargo-lock-check:test "$SRC" "$OUT" bridge
    [ "$status" -eq 1 ]
    [ "$(jq -r '[.runs[].results[].ruleId] | join(",")' "$OUT/output.sarif")" = "CLC007" ]
}

@test "cargo-lock-check image: registry unreachable -> exit 2, not a clean scan" {
    _old_lock
    run wrangle_image_scan wrangle-cargo-lock-check:test "$SRC" "$OUT" none
    [ "$status" -eq 2 ]
}
