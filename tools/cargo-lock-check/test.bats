#!/usr/bin/env bats

# Tests for tools/cargo-lock-check/adapter.sh with the real binary. Every
# fixture is decided from the lockfile alone, so nothing here reaches the
# network; registry behavior is covered by main_test.go and the image test.

setup_file() {
    load "../../test/lib/bats_helpers"
    command -v go >/dev/null 2>&1 || return 0
    BIN_DIR="$BATS_FILE_TMPDIR/bin"
    mkdir -p "$BIN_DIR"
    go -C "$BATS_TEST_DIRNAME/.." build -buildvcs=false -o "$BIN_DIR/cargo-lock-check" ./cargo-lock-check
    export BIN_DIR
}

setup() {
    load "../../test/lib/bats_helpers"
    [[ -x "${BIN_DIR:-}/cargo-lock-check" ]] || skip_or_fail "go toolchain not available to build cargo-lock-check"
    ADAPTER="$BATS_TEST_DIRNAME/adapter.sh"
    SRC="$BATS_TEST_TMPDIR/src"
    OUT="$BATS_TEST_TMPDIR/out"
    mkdir -p "$SRC" "$OUT"
    PATH="$BIN_DIR:$PATH"
}

@test "no Rust in the tree: exit 0 with an empty SARIF" {
    run "$ADAPTER" "$SRC" "$OUT"
    [ "$status" -eq 0 ]
    [ "$(jq '.runs[0].results | length' "$OUT/output.sarif")" -eq 0 ]
}

@test "workspace members only: exit 0" {
    printf 'version = 4\n\n[[package]]\nname = "app"\nversion = "0.1.0"\n' > "$SRC/Cargo.lock"
    run "$ADAPTER" "$SRC" "$OUT"
    [ "$status" -eq 0 ]
}

@test "git-sourced dependency: exit 1 with CLC001 at the package's line" {
    printf 'version = 4\n\n[[package]]\nname = "dep"\nversion = "0.1.0"\nsource = "git+https://github.com/example/dep?branch=main#0123abc"\n' > "$SRC/Cargo.lock"
    run "$ADAPTER" "$SRC" "$OUT"
    [ "$status" -eq 1 ]
    [ "$(jq -r '.runs[0].results[0].ruleId' "$OUT/output.sarif")" = "CLC001" ]
    [ "$(jq -r '.runs[0].results[0].locations[0].physicalLocation.region.startLine' "$OUT/output.sarif")" -eq 3 ]
}

@test "allowlisted git source: exit 0" {
    printf 'version = 4\n\n[[package]]\nname = "dep"\nversion = "0.1.0"\nsource = "git+https://github.com/example/dep?branch=main#0123abc"\n' > "$SRC/Cargo.lock"
    mkdir -p "$SRC/.wrangle"
    printf '{"allowed-sources": ["git+https://github.com/example/dep"]}\n' > "$SRC/.wrangle/cargo-lock-check.json"
    run "$ADAPTER" "$SRC" "$OUT"
    [ "$status" -eq 0 ]
}

@test "malformed Cargo.lock: exit 2" {
    printf '[[package]\nname = \n' > "$SRC/Cargo.lock"
    run "$ADAPTER" "$SRC" "$OUT"
    [ "$status" -eq 2 ]
}

@test "exemption without a justification: exit 2" {
    mkdir -p "$SRC/.wrangle"
    printf '{"exemptions": [{"package": "dep@0.1.0"}]}\n' > "$SRC/.wrangle/cargo-lock-check.json"
    run "$ADAPTER" "$SRC" "$OUT"
    [ "$status" -eq 2 ]
}

@test "missing source directory or wrong argument count: exit 2" {
    run "$ADAPTER" "$SRC/absent" "$OUT"
    [ "$status" -eq 2 ]
    run "$ADAPTER" "$SRC"
    [ "$status" -eq 2 ]
}
