#!/usr/bin/env bats

# Integration: installs the real cargo-auditable from its release assets
# (network) and builds a fixture binary with it for the host target.

load "../../../../test/lib/bats_helpers"

setup() {
    BIN_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    REPO_ROOT="$(cd "$BIN_DIR/../../../.." && pwd)"
    FIX="$BATS_TEST_TMPDIR/fix"
    GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
    : > "$GITHUB_OUTPUT"
    export GITHUB_OUTPUT
    export RUNNER_TEMP="$BATS_TEST_TMPDIR/runner_temp"
    export WRANGLE_BIN_DIR="$RUNNER_TEMP/.wrangle/bin"
    mkdir -p "$RUNNER_TEMP"
    export CARGO_TERM_COLOR=never
}

@test "rustbin: installs cargo-auditable, builds an auditable binary, and collect reads it back" {
    need_cargo
    command -v curl >/dev/null 2>&1 || skip_or_fail "curl not on PATH"
    host="$(rustc -vV | sed -n 's/^host: //p')"
    "$BIN_DIR/targets.sh" cell . "$host" || skip_or_fail "host target $host is not a rustbin target"

    run "$REPO_ROOT/tools/cargo-auditable/install.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"installed cargo-auditable"* ]]
    [ -x "$WRANGLE_BIN_DIR/cargo-auditable" ]
    run "$REPO_ROOT/tools/cargo-auditable/install.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already installed"* ]]

    wrangle_crate_fixture "$FIX"
    printf 'fn main() {\n    println!("{}", wr_fixture::answer());\n}\n' > "$FIX/src/main.rs"
    ( cd "$FIX" && cargo generate-lockfile )

    cell="$RUNNER_TEMP/cells/internal-rustbin-cell-$host"
    run "$BIN_DIR/build_bin.sh" "$FIX" "" "" "$host" "$cell"
    [ "$status" -eq 0 ]
    archive="wr-fixture-0.1.0-$host.tar.gz"
    grep -qx "archive=$archive" "$GITHUB_OUTPUT"
    [ "$(tar -tzf "$cell/$archive")" = "wr-fixture" ]

    cd "$BATS_TEST_TMPDIR"
    run "$BIN_DIR/collect/collect.sh" "$RUNNER_TEMP/cells" "$host" "" dist "$RUNNER_TEMP/bins"
    [ "$status" -eq 0 ]
    ( cd dist && sha256sum -c checksums.txt )
    # The dependency list cargo-auditable embeds names the crate itself.
    run cmp "$RUNNER_TEMP/bins/$host/wr-fixture" "$cell/bin/wr-fixture"
    [ "$status" -eq 0 ]
    run objdump -h "$RUNNER_TEMP/bins/$host/wr-fixture"
    [[ "$output" == *".dep-v0"* ]]
}
