#!/usr/bin/env bats

# The rust composites (lockfile/, checks/, crate/, bin/) and the two reusable workflows.
# Behavioral tests run real cargo against dependency-free fixtures.

load "../../../test/lib/bats_helpers"

setup() {
    RUST_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    REPO_ROOT="$(cd "$RUST_DIR/../../.." && pwd)"
    WORKFLOW="$REPO_ROOT/.github/workflows/build_and_publish_crate.yml"
    RUSTBIN_WORKFLOW="$REPO_ROOT/.github/workflows/build_and_publish_rustbin.yml"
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

# Prints one job's block from a reusable workflow (default: the crate one).
job_block() {
    awk -v job="$1" '
        $0 ~ "^  " job ":$" { on = 1; next }
        on && /^  [a-z_-]+:$/ { exit }
        on { print }
    ' "${2:-$WORKFLOW}"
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

# --- bin/: targets ---

@test "rustbin.targets: each target gets one cell on its native hosted runner" {
    run "$RUST_DIR/bin/targets.sh" matrix "x86_64-unknown-linux-gnu aarch64-apple-darwin"
    [ "$status" -eq 0 ]
    matrix="$(sed -n 's/^matrix=//p' "$GITHUB_OUTPUT")"
    [ "$(jq -r '.include | length' <<<"$matrix")" = "2" ]
    [ "$(jq -r '.include[] | select(.target == "x86_64-unknown-linux-gnu") | .runner' <<<"$matrix")" = "ubuntu-22.04" ]
    [ "$(jq -r '.include[] | select(.target == "aarch64-apple-darwin") | .runner' <<<"$matrix")" = "macos-15" ]
    grep -qx 'targets=x86_64-unknown-linux-gnu aarch64-apple-darwin' "$GITHUB_OUTPUT"
}

@test "rustbin.targets: an unknown, repeated, or multi-line target list is an error" {
    run "$RUST_DIR/bin/targets.sh" matrix "x86_64-unknown-linux-gnu riscv64gc-unknown-linux-gnu"
    [ "$status" -ne 0 ]
    [[ "$output" == *"unsupported target: riscv64gc-unknown-linux-gnu"* ]]
    run "$RUST_DIR/bin/targets.sh" matrix "aarch64-apple-darwin aarch64-apple-darwin"
    [ "$status" -ne 0 ]
    [[ "$output" == *"listed twice"* ]]
    # A second line would otherwise be dropped without a cell.
    run "$RUST_DIR/bin/targets.sh" matrix $'x86_64-unknown-linux-gnu\naarch64-apple-darwin'
    [ "$status" -ne 0 ]
    run "$RUST_DIR/bin/targets.sh" matrix ""
    [ "$status" -ne 0 ]
    [ ! -s "$GITHUB_OUTPUT" ]
}

@test "rustbin.targets: two calls on one path that differ in package or bin get distinct artifact names" {
    "$RUST_DIR/bin/targets.sh" names ws "" one
    "$RUST_DIR/bin/targets.sh" cell ws "" one x86_64-unknown-linux-gnu
    grep -qx 'dist=rustbin-dist-ws-one' "$GITHUB_OUTPUT"
    grep -qx 'metadata=rustbin-metadata-ws-one' "$GITHUB_OUTPUT"
    grep -qx 'checksums=rustbin-checksums-ws-one.txt' "$GITHUB_OUTPUT"
    grep -qx 'cell-artifact=internal-rustbin-cell-ws-one-x86_64-unknown-linux-gnu' "$GITHUB_OUTPUT"
    : > "$GITHUB_OUTPUT"
    "$RUST_DIR/bin/targets.sh" names ws member two
    grep -qx 'dist=rustbin-dist-ws-member-two' "$GITHUB_OUTPUT"
    : > "$GITHUB_OUTPUT"
    "$RUST_DIR/bin/targets.sh" names . "" ""
    grep -qx 'dist=rustbin-dist' "$GITHUB_OUTPUT"
    grep -qx 'checksums=rustbin-checksums.txt' "$GITHUB_OUTPUT"
    run "$RUST_DIR/bin/targets.sh" names ws "" "a/b"
    [ "$status" -ne 0 ]
}

# --- bin/: build_bin.sh ---

@test "rustbin.build: a missing Cargo.lock fails before cargo fetches or builds anything" {
    wrangle_crate_fixture "$FIX"
    printf 'fn main() {}\n' > "$FIX/src/main.rs"
    # Records any cargo call; none may happen.
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$BATS_TEST_TMPDIR/cargo.calls" > "$BATS_TEST_TMPDIR/bin/cargo"
    chmod +x "$BATS_TEST_TMPDIR/bin/cargo"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$RUST_DIR/bin/build_bin.sh" "$FIX" "" "" x86_64-unknown-linux-gnu "$RUNNER_TEMP/cell"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no Cargo.lock in"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/cargo.calls" ]
    [ ! -e "$FIX/Cargo.lock" ]
    [ ! -e "$RUNNER_TEMP/cell" ]
}

@test "rustbin.build: an unsupported target or a bin name carrying a flag is rejected" {
    mkdir -p "$FIX"
    run "$RUST_DIR/bin/build_bin.sh" "$FIX" "" "" wasm32-unknown-unknown "$RUNNER_TEMP/cell"
    [ "$status" -ne 0 ]
    [[ "$output" == *"unsupported target"* ]]
    run "$RUST_DIR/bin/build_bin.sh" "$FIX" "" "--config=x" x86_64-unknown-linux-gnu "$RUNNER_TEMP/cell"
    [ "$status" -ne 0 ]
    [[ "$output" == *"invalid bin name"* ]]
}

@test "rustbin.build: a package with several binaries needs the bin input" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    mkdir -p "$FIX/src/bin"
    printf 'fn main() {}\n' > "$FIX/src/bin/one.rs"
    printf 'fn main() {}\n' > "$FIX/src/bin/two.rs"
    # shellcheck source=build/actions/rust/bin/build_bin.sh
    source "$RUST_DIR/bin/build_bin.sh"
    run resolve_bin "$FIX" wr-fixture ""
    [ "$status" -ne 0 ]
    [[ "$output" == *"Set the bin input"* ]]
    run resolve_bin "$FIX" wr-fixture two
    [ "$status" -eq 0 ]
    [ "$output" = "two" ]
    run resolve_bin "$FIX" wr-fixture three
    [ "$status" -ne 0 ]
    [[ "$output" == *"no binary named three"* ]]
}

# --- bin/collect ---

# stage_cell <target> <member>...: a build cell as download-artifact lays it out.
stage_cell() {
    local target="$1" cell="$RUNNER_TEMP/cells/internal-rustbin-cell-$1"
    shift
    mkdir -p "$cell" "$BATS_TEST_TMPDIR/stage-$target"
    local member
    for member in "$@"; do
        printf 'binary %s for %s\n' "$member" "$target" > "$BATS_TEST_TMPDIR/stage-$target/$member"
    done
    tar -czf "$cell/app-1.2.3-$target.tar.gz" -C "$BATS_TEST_TMPDIR/stage-$target" "$@"
}

@test "rustbin.collect: merges the cells, writes checksums that match the archives, and extracts each binary" {
    stage_cell x86_64-unknown-linux-gnu app
    stage_cell aarch64-apple-darwin app
    # Another build's cell in the same run must not be picked up.
    mkdir -p "$RUNNER_TEMP/cells/internal-rustbin-cell-other-x86_64-unknown-linux-gnu"
    : > "$RUNNER_TEMP/cells/internal-rustbin-cell-other-x86_64-unknown-linux-gnu/evil-9-x86_64-unknown-linux-gnu.tar.gz"
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/bin/collect/collect.sh" "$RUNNER_TEMP/cells" "x86_64-unknown-linux-gnu aarch64-apple-darwin" "" dist "$RUNNER_TEMP/bins"
    [ "$status" -eq 0 ]
    [ "$(find dist -type f | sort | tr '\n' ' ')" = "dist/app-1.2.3-aarch64-apple-darwin.tar.gz dist/app-1.2.3-x86_64-unknown-linux-gnu.tar.gz dist/checksums.txt " ]
    ( cd dist && sha256sum -c checksums.txt )
    [ "$(wc -l < dist/checksums.txt)" -eq 2 ]
    [ "$(cat "$RUNNER_TEMP/bins/aarch64-apple-darwin/app")" = "binary app for aarch64-apple-darwin" ]
    grep -qx 'dist-files=\["app-1.2.3-x86_64-unknown-linux-gnu.tar.gz","app-1.2.3-aarch64-apple-darwin.tar.gz"\]' "$GITHUB_OUTPUT"
}

@test "rustbin.collect: a target with no cell fails instead of releasing a partial set" {
    stage_cell x86_64-unknown-linux-gnu app
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/bin/collect/collect.sh" "$RUNNER_TEMP/cells" "x86_64-unknown-linux-gnu aarch64-apple-darwin" "" dist "$RUNNER_TEMP/bins"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no build cell for aarch64-apple-darwin"* ]]
    [ ! -e dist/checksums.txt ]
}

@test "rustbin.collect: an archive holding more than the one binary is refused" {
    stage_cell x86_64-unknown-linux-gnu app extra
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/bin/collect/collect.sh" "$RUNNER_TEMP/cells" "x86_64-unknown-linux-gnu" "" dist "$RUNNER_TEMP/bins"
    [ "$status" -ne 0 ]
    [[ "$output" == *"must hold exactly one plainly named file"* ]]
    [ ! -e dist/checksums.txt ]
}

@test "rustbin.collect: a cell offering two archives for its target is refused" {
    stage_cell x86_64-unknown-linux-gnu app
    cp "$RUNNER_TEMP/cells/internal-rustbin-cell-x86_64-unknown-linux-gnu/app-1.2.3-x86_64-unknown-linux-gnu.tar.gz" \
        "$RUNNER_TEMP/cells/internal-rustbin-cell-x86_64-unknown-linux-gnu/app-9.9.9-x86_64-unknown-linux-gnu.tar.gz"
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/bin/collect/collect.sh" "$RUNNER_TEMP/cells" "x86_64-unknown-linux-gnu" "" dist "$RUNNER_TEMP/bins"
    [ "$status" -ne 0 ]
    [[ "$output" == *"expected exactly one"* ]]
}

@test "rustbin.collect: an archive whose member is a symlink fails the release" {
    cell="$RUNNER_TEMP/cells/internal-rustbin-cell-x86_64-unknown-linux-gnu"
    mkdir -p "$cell" "$BATS_TEST_TMPDIR/stage"
    ln -s /etc/hostname "$BATS_TEST_TMPDIR/stage/app"
    tar -czf "$cell/app-1.2.3-x86_64-unknown-linux-gnu.tar.gz" -C "$BATS_TEST_TMPDIR/stage" app
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/bin/collect/collect.sh" "$RUNNER_TEMP/cells" "x86_64-unknown-linux-gnu" "" dist "$RUNNER_TEMP/bins"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not a regular file"* ]]
    [ ! -e dist/checksums.txt ]
}

@test "rustbin.collect: an archive name starting with a dash is refused by name" {
    stage_cell x86_64-unknown-linux-gnu app
    cell="$RUNNER_TEMP/cells/internal-rustbin-cell-x86_64-unknown-linux-gnu"
    mv "$cell/app-1.2.3-x86_64-unknown-linux-gnu.tar.gz" "$cell/-c-x86_64-unknown-linux-gnu.tar.gz"
    cd "$BATS_TEST_TMPDIR"
    run "$RUST_DIR/bin/collect/collect.sh" "$RUNNER_TEMP/cells" "x86_64-unknown-linux-gnu" "" dist "$RUNNER_TEMP/bins"
    [ "$status" -ne 0 ]
    [[ "$output" == *"refusing archive name -c-"* ]]
    [ ! -e dist/checksums.txt ]
}

# --- structure: bin composites and build_and_publish_rustbin.yml ---

@test "rustbin: the steps that run cargo or read build-cell output are wrapped in stop_commands_guard.sh" {
    for pair in bin:build_bin.sh bin/collect:collect.sh; do
        run grep -B1 -F "/${pair##*:}\"" "$RUST_DIR/${pair%%:*}/action.yml"
        [ "$status" -eq 0 ]
        [[ "$output" == *'lib/stop_commands_guard.sh" run'* ]]
    done
}

@test "rustbin: the cell artifact is named before the build runs dependency code, and caches are opt-in" {
    names="$(grep -n -F 'targets.sh" cell' "$RUST_DIR/bin/action.yml" | cut -d: -f1)"
    build="$(grep -n -F '/build_bin.sh"' "$RUST_DIR/bin/action.yml" | cut -d: -f1)"
    [ "$names" -lt "$build" ]
    grep -q -F 'name: ${{ steps.cell.outputs.cell-artifact }}' "$RUST_DIR/bin/action.yml"
    run grep -A1 -F 'uses: actions/cache@' "$RUST_DIR/bin/action.yml"
    [[ "$output" == *"if: inputs.cache == 'enabled'"* ]]
}

@test "rustbin workflow: release builds run cache-free" {
    run grep -c "cache: \${{ needs.prep.outputs.should-release == 'true' && 'disabled' || 'enabled' }}" "$RUSTBIN_WORKFLOW"
    [ "$output" = "2" ]
}

@test "rustbin workflow: each job holds exactly the permissions the spec table lists" {
    for job in checks build collect; do
        run job_block "$job" "$RUSTBIN_WORKFLOW"
        [[ "$output" == *"contents: read"* ]]
        [[ "$output" != *"id-token"* ]]
        [[ "$output" != *": write"* ]]
    done
    for job in attest verify; do
        run job_block "$job" "$RUSTBIN_WORKFLOW"
        [[ "$output" == *"id-token: write"* ]]
        [[ "$output" == *"attestations: write"* ]]
        [[ "$output" != *"contents: write"* ]]
    done
    run job_block verify "$RUSTBIN_WORKFLOW"
    [[ "$output" != *"      contents:"* ]]
    run job_block publish "$RUSTBIN_WORKFLOW"
    [[ "$output" == *"contents: write"* ]]
    [[ "$output" != *"id-token"* ]]
    [[ "$output" != *"attestations"* ]]
    run job_block prep "$RUSTBIN_WORKFLOW"
    [[ "$output" == *"permissions: {}"* ]]
}

@test "rustbin workflow: provenance covers checksums.txt and each VSA names its own archive URL" {
    run job_block attest "$RUSTBIN_WORKFLOW"
    [[ "$output" == *"subject-checksums: dist/checksums.txt"* ]]
    run job_block verify "$RUSTBIN_WORKFLOW"
    [[ "$output" == *'resource-uri-prefix: ${{ needs.prep.outputs.resource-uri-prefix }}'* ]]
    [[ "$output" != *"vsa.resourceUri"* ]]
}

@test "rustbin workflow: only a tag ref is attested or given a release URL" {
    run job_block prep "$RUSTBIN_WORKFLOW"
    [[ "$output" == *"should-attest: \${{ steps.prep.outputs.should-attest == 'true' && github.ref_type == 'tag' }}"* ]]
    [[ "$output" == *"resource-uri-prefix: \${{ github.ref_type == 'tag' && format('https://github.com/{0}/releases/download/{1}', github.repository, github.ref_name) || '' }}"* ]]
    # No other route to a release URL or to the attest/verify jobs.
    [ "$(grep -c 'releases/download' "$RUSTBIN_WORKFLOW")" = "1" ]
    for job in attest verify; do
        run job_block "$job" "$RUSTBIN_WORKFLOW"
        [[ "$output" == *"needs.prep.outputs.should-attest == 'true'"* ]]
    done
}

@test "rustbin example: grants the permissions the reusable workflow's jobs declare" {
    example="$REPO_ROOT/gh_workflow_examples/build_rustbin.yml"
    for perm in 'contents: write' 'id-token: write' 'attestations: write' 'actions: read' 'security-events: write'; do
        run grep -F "$perm" "$example"
        [ "$status" -eq 0 ]
    done
    grep -q 'build_and_publish_rustbin.yml@v' "$example"
}
