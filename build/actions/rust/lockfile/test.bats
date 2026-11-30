#!/usr/bin/env bats

# Integration: resolves against the live crates.io index, so it runs with the
# INTEGRATION_BATS suites, not the unit suite.

load "../../../../test/lib/bats_helpers"

setup() {
    LOCKFILE_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    FIX="$BATS_TEST_TMPDIR/fix"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
    export CARGO_TERM_COLOR=never
}

@test "rust.lockfile: a checked-in cargo config cannot relax the cooldown, and too-new fails naming the crate" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    printf '\n[dependencies]\nitoa = "1"\n' >> "$FIX/Cargo.toml"
    mkdir -p "$FIX/.cargo"
    cat > "$FIX/.cargo/config.toml" <<'TOML'
[registry]
global-min-publish-age = "0 days"

[registries.crates-io]
min-publish-age = "0 days"

[resolver]
incompatible-publish-age = "allow"
TOML
    cd "$FIX"
    # No itoa release is 40 years old, so any resolved lockfile means the cooldown was relaxed.
    WRANGLE_MIN_PUBLISH_AGE="14600 days" run "$LOCKFILE_DIR/generate_lockfile.sh" . "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"itoa"* ]]
    [[ "$output" == *"too new"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/out/Cargo.lock" ]
}

@test "rust.lockfile: a cooldown value that is not <n> days is refused" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    cd "$FIX"
    WRANGLE_MIN_PUBLISH_AGE='0 days"' run "$LOCKFILE_DIR/generate_lockfile.sh" . "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"invalid WRANGLE_MIN_PUBLISH_AGE"* ]]
}
