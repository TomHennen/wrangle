#!/usr/bin/env bats

# The rust composites (lockfile/, checks/, crate/) and build_and_publish_crate.yml.
# Behavioral tests run real cargo against dependency-free fixtures.

load "../../../test/lib/bats_helpers"

setup() {
    RUST_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    REPO_ROOT="$(cd "$RUST_DIR/../../.." && pwd)"
    WORKFLOW="$REPO_ROOT/.github/workflows/build_and_publish_crate.yml"
    EXAMPLE="$REPO_ROOT/gh_workflow_examples/build_crate.yml"
    FIX="$BATS_TEST_TMPDIR/fix"
    GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
    : > "$GITHUB_OUTPUT"
    export GITHUB_OUTPUT
    export RUNNER_TEMP="$BATS_TEST_TMPDIR/runner_temp"
    mkdir -p "$RUNNER_TEMP"
    export CARGO_TERM_COLOR=never
}

commit_lockfile() {
    ( cd "$1" && cargo generate-lockfile )
    git -C "$1" add Cargo.lock
    git -C "$1" -c user.email=test@example.com -c user.name=test commit -qm lock
}

# --- validate_inputs.sh ---

@test "rust.validate: a missing Cargo.lock is an error, not a fresh resolve" {
    mkdir -p "$FIX"
    printf '[package]\nname = "x"\nversion = "0.1.0"\n' > "$FIX/Cargo.toml"
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/validate_inputs.sh" fix "" enabled
    [ "$status" -ne 0 ]
    [[ "$output" == *"no Cargo.lock found"* ]]
    run "$RUST_DIR/validate_inputs.sh" fix "" enabled optional
    [ "$status" -eq 0 ]
}

@test "rust.validate: rejects a cache value outside enabled|disabled" {
    mkdir -p "$FIX"
    : > "$FIX/Cargo.toml"
    : > "$FIX/Cargo.lock"
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/validate_inputs.sh" fix "" off
    [ "$status" -ne 0 ]
    [[ "$output" == *"invalid cache value"* ]]
}

@test "rust.validate: rejects a package name that could carry a flag or shell metacharacter" {
    mkdir -p "$FIX"
    : > "$FIX/Cargo.toml"
    : > "$FIX/Cargo.lock"
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/validate_inputs.sh" fix 'a --allow-dirty' enabled
    [ "$status" -ne 0 ]
    run "$RUST_DIR/validate_inputs.sh" fix 'a;b' enabled
    [ "$status" -ne 0 ]
    run "$RUST_DIR/validate_inputs.sh" fix '--offline' enabled
    [ "$status" -ne 0 ]
    run "$RUST_DIR/validate_inputs.sh" fix my_crate-2 enabled
    [ "$status" -eq 0 ]
}

# --- lockfile/generate_lockfile.sh ---

@test "rust.lockfile: a committed Cargo.lock is used as is" {
    mkdir -p "$FIX"
    printf 'committed\n' > "$FIX/Cargo.lock"
    run "$RUST_DIR/lockfile/generate_lockfile.sh" "$FIX" "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    grep -qx 'generated=false' "$GITHUB_OUTPUT"
    [ "$(cat "$FIX/Cargo.lock")" = "committed" ]
    [ ! -e "$BATS_TEST_TMPDIR/out" ]
}

@test "rust.lockfile: without a committed Cargo.lock one is resolved and staged outside the checkout" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    run "$RUST_DIR/lockfile/generate_lockfile.sh" "$FIX" "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    grep -qx 'generated=true' "$GITHUB_OUTPUT"
    [ -f "$BATS_TEST_TMPDIR/out/Cargo.lock" ]
    [ ! -e "$FIX/Cargo.lock" ]
}

@test "rust.lockfile: Cargo older than 1.100 cannot apply min-publish-age" {
    # shellcheck source=build/actions/rust/lockfile/generate_lockfile.sh
    source "$RUST_DIR/lockfile/generate_lockfile.sh"
    run cargo_supports_min_publish_age 1.99.0
    [ "$status" -ne 0 ]
    run cargo_supports_min_publish_age 1.100.1
    [ "$status" -eq 0 ]
    run cargo_supports_min_publish_age 1.101.0-nightly
    [ "$status" -eq 0 ]
}

# --- crate/ ---

@test "rust.crate: package then verifying build, from a generated lockfile" {
    need_cargo
    command -v rustup >/dev/null 2>&1 || skip_or_fail "rustup not on PATH"
    wrangle_crate_fixture "$FIX"
    cd "$BATS_TEST_TMPDIR"
    "$RUST_DIR/lockfile/generate_lockfile.sh" fix "$BATS_TEST_TMPDIR/out"
    "$REPO_ROOT/lib/cargo_package.sh" place-lockfile fix "$BATS_TEST_TMPDIR/out/Cargo.lock"

    run "$RUST_DIR/crate/package_crate.sh" fix "" "$RUNNER_TEMP/dist"
    [ "$status" -eq 0 ]
    crate="$RUNNER_TEMP/dist/wr-fixture-0.1.0.crate"
    [ -f "$crate" ]
    grep -qx 'name=wr-fixture' "$GITHUB_OUTPUT"
    grep -qx 'version=0.1.0' "$GITHUB_OUTPUT"
    grep -qx "digest=$(sha256sum "$crate" | cut -d' ' -f1)" "$GITHUB_OUTPUT"
    grep -qx "toolchain=$(cargo --version | cut -d' ' -f2)" "$GITHUB_OUTPUT"
    grep -qx 'metadata-dir=metadata/crate/fix' "$GITHUB_OUTPUT"

    run "$RUST_DIR/crate/verify_build.sh" "$crate" fix "$RUNNER_TEMP/verify"
    [ "$status" -eq 0 ]
    # Compiled from the extracted .crate, not the checkout.
    [ -d "$RUNNER_TEMP/verify/wr-fixture-0.1.0/target/debug" ]
    [ ! -e "$FIX/target/debug" ]
}

@test "rust.crate: the verifying build fails a crate that does not compile from what it ships" {
    need_cargo
    command -v rustup >/dev/null 2>&1 || skip_or_fail "rustup not on PATH"
    wrangle_crate_fixture "$FIX"
    # The checkout compiles; the .crate leaves out a module lib.rs declares.
    printf 'exclude = ["src/other.rs"]\n' >> "$FIX/Cargo.toml"
    printf 'mod other;\n' >> "$FIX/src/lib.rs"
    : > "$FIX/src/other.rs"
    git -C "$FIX" add -A
    git -C "$FIX" -c user.email=test@example.com -c user.name=test commit -qm exclude
    commit_lockfile "$FIX"

    "$RUST_DIR/crate/package_crate.sh" "$FIX" "" "$RUNNER_TEMP/dist"
    run "$RUST_DIR/crate/verify_build.sh" "$RUNNER_TEMP/dist/wr-fixture-0.1.0.crate" "$FIX" "$RUNNER_TEMP/verify"
    [ "$status" -ne 0 ]
    [[ "$output" == *"other"* ]]
}

# --- checks/ ---

@test "rust.checks: unformatted code fails cargo fmt --check" {
    need_cargo
    cargo fmt --version >/dev/null 2>&1 || skip_or_fail "rustfmt not installed"
    wrangle_crate_fixture "$FIX"
    commit_lockfile "$FIX"
    run "$RUST_DIR/checks/run_checks.sh" "$FIX" "" true
    [ "$status" -eq 0 ]

    printf 'pub fn answer()->u32{42}\n' > "$FIX/src/lib.rs"
    run "$RUST_DIR/checks/run_checks.sh" "$FIX" "" true
    [ "$status" -ne 0 ]
    run "$RUST_DIR/checks/run_checks.sh" "$FIX" "" false
    [ "$status" -eq 0 ]
}

# --- structure: composites ---

@test "rust: every step that runs cargo is wrapped in stop_commands_guard.sh" {
    for pair in lockfile:generate_lockfile.sh checks:run_checks.sh crate:package_crate.sh crate:verify_build.sh; do
        action="$RUST_DIR/${pair%%:*}/action.yml"
        script="${pair##*:}"
        run grep -B1 -F "/$script\"" "$action"
        [ "$status" -eq 0 ]
        [[ "$output" == *'lib/stop_commands_guard.sh" run'* ]]
    done
    publish="$REPO_ROOT/actions/publish-crate/action.yml"
    [ "$(grep -c -F '/publish_crate.sh" ' "$publish")" -eq 4 ]
    [ "$(grep -B1 -F '/publish_crate.sh" ' "$publish" | grep -c -F 'lib/stop_commands_guard.sh" run')" -eq 4 ]
}

@test "rust.crate: the .crate is uploaded before the verifying build runs dependency code" {
    upload="$(grep -n -F "if: inputs.dist-artifact-name != ''" "$RUST_DIR/crate/action.yml" | cut -d: -f1)"
    package="$(grep -n -F 'name: Package the crate' "$RUST_DIR/crate/action.yml" | cut -d: -f1)"
    verify="$(grep -n -F 'name: Verifying build' "$RUST_DIR/crate/action.yml" | cut -d: -f1)"
    [ "$package" -lt "$upload" ]
    [ "$upload" -lt "$verify" ]
    run grep -F 'dist-artifact-name: ${{ needs.prep.outputs.dist }}' "$REPO_ROOT/.github/workflows/build_and_publish_crate.yml"
    [ "$status" -eq 0 ]
}

@test "rust.crate: a nightly or beta Cargo fails before anything is packaged" {
    wrangle_crate_fixture "$FIX"
    # Stands in for a nightly cargo, which the unit suite cannot install offline.
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\nprintf "cargo 1.101.0-nightly (abc 2026-01-01)\\n"\n' > "$BATS_TEST_TMPDIR/bin/cargo"
    chmod +x "$BATS_TEST_TMPDIR/bin/cargo"
    cd "$FIX"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$RUST_DIR/crate/package_crate.sh" . "" "$BATS_TEST_TMPDIR/dist"
    [ "$status" -ne 0 ]
    [[ "$output" == *"released Cargo version (X.Y.Z), got: 1.101.0-nightly"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/dist" ]
}

# Reads the crates.io index: the cooldown is only observable on a real dependency.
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
    WRANGLE_MIN_PUBLISH_AGE="14600 days" run "$RUST_DIR/lockfile/generate_lockfile.sh" . "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"itoa"* ]]
    [[ "$output" == *"too new"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/out/Cargo.lock" ]
}

@test "rust: composites restore a cache only when cache is enabled" {
    for c in checks crate; do
        run grep -A1 -F 'uses: actions/cache@' "$RUST_DIR/$c/action.yml"
        [ "$status" -eq 0 ]
        [[ "$output" == *"if: inputs.cache == 'enabled'"* ]]
    done
}

# --- structure: reusable workflow ---

@test "crate workflow: release builds run cache-free" {
    run grep -c "cache: \${{ needs.prep.outputs.should-release == 'true' && 'disabled' || 'enabled' }}" "$WORKFLOW"
    [ "$output" = "2" ]
}

# Prints one job's block from the reusable workflow.
job_block() {
    awk -v job="$1" '
        $0 ~ "^  " job ":$" { on = 1; next }
        on && /^  [a-z_-]+:$/ { exit }
        on { print }
    ' "$WORKFLOW"
}

@test "crate workflow: jobs that run adopter or dependency code hold contents: read only" {
    for job in lockfile checks build; do
        run job_block "$job"
        [[ "$output" == *"contents: read"* ]]
        [[ "$output" != *"id-token"* ]]
        [[ "$output" != *": write"* ]]
    done
    run job_block publish
    [[ "$output" == *"contents: write"* ]]
    [[ "$output" != *"id-token"* ]]
}

@test "crate workflow: scan, checks, and build all take the one generated lockfile" {
    for job in scan checks build; do
        run job_block "$job"
        [[ "$output" == *'uses: $/build/actions/rust/lockfile'* ]]
        [[ "$output" == *'mode: restore'* ]]
        [[ "$output" == *'artifact-name: ${{ needs.lockfile.outputs.artifact }}'* ]]
    done
}

@test "crate example: grants the permissions the reusable workflow's jobs declare" {
    for perm in 'contents: write' 'id-token: write' 'attestations: write' 'actions: read' 'security-events: write'; do
        run grep -F "$perm" "$EXAMPLE"
        [ "$status" -eq 0 ]
    done
    grep -q 'build_and_publish_crate.yml@v' "$EXAMPLE"
    grep -q 'actions/publish-crate@v' "$EXAMPLE"
    grep -q "if: \${{ needs.build.outputs.should-release == 'true' }}" "$EXAMPLE"
}
