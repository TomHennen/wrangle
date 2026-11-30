#!/usr/bin/env bats

# actions/publish-crate: the digest checks on both sides of the crates.io
# upload, against real cargo and a file:// sparse index.

load "../../test/lib/bats_helpers"

setup() {
    ACTION_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    REPO_ROOT="$(cd "$ACTION_DIR/../.." && pwd)"
    ACTION="$ACTION_DIR/action.yml"
    SCRIPT="$ACTION_DIR/publish_crate.sh"
    FIX="$BATS_TEST_TMPDIR/fix"
    export RUNNER_TEMP="$BATS_TEST_TMPDIR/runner_temp"
    export DIST_DIR="$RUNNER_TEMP/dist"
    mkdir -p "$DIST_DIR"
    export RESOURCE_URI="pkg:cargo/wr-fixture@0.1.0"
    export TOOLCHAIN="1.100.0"
    export INPUT_PATH="."
    export DRY_RUN="true"
    export REF="0123456789abcdef0123456789abcdef01234567"
    export CARGO_TERM_COLOR=never
    export WRANGLE_INDEX_ATTEMPTS=1 WRANGLE_INDEX_DELAY=0
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
    : > "$GITHUB_OUTPUT"
}

# A committed-lockfile fixture, its .crate "built and verified" into DIST_DIR,
# and a fresh clone standing in for the publish job's checkout.
build_and_clone() {
    need_cargo
    wrangle_crate_fixture "$FIX"
    ( cd "$FIX" && cargo generate-lockfile )
    git -C "$FIX" add Cargo.lock
    git -C "$FIX" -c user.email=test@example.com -c user.name=test commit -qm lock
    cp "$("$REPO_ROOT/lib/cargo_package.sh" package "$FIX")" "$DIST_DIR/"
    TOOLCHAIN="$(cargo --version | cut -d' ' -f2)"
    CHECKOUT="$BATS_TEST_TMPDIR/checkout"
    git clone -q "$FIX" "$CHECKOUT"
    DIGEST="$(sha256sum "$DIST_DIR/wr-fixture-0.1.0.crate" | cut -d' ' -f1)"
}

write_index() {
    mkdir -p "$BATS_TEST_TMPDIR/index/wr/-f"
    printf '{"name":"wr-fixture","vers":"0.0.9","cksum":"%064d"}\n{"name":"wr-fixture","vers":"0.1.0","cksum":"%s"}\n' 0 "$1" \
        > "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    export WRANGLE_CRATES_INDEX="file://$BATS_TEST_TMPDIR/index"
}

# --- validate ---

@test "publish-crate: rejects a resource-uri that is not a cargo purl" {
    RESOURCE_URI="pkg:pypi/x@1.0.0" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
    RESOURCE_URI="pkg:cargo/x@1.0.0,sourceRepo:evil" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
    RESOURCE_URI="pkg:cargo/--offline@1.0.0" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
    run "$SCRIPT" validate
    [ "$status" -eq 0 ]
}

@test "publish-crate: rejects a toolchain that is not a released version" {
    TOOLCHAIN="1.101.0-nightly" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
    [[ "$output" == *"released Cargo version"* ]]
    TOOLCHAIN="stable" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
}

@test "publish-crate: a dry-run value other than true|false fails instead of publishing" {
    DRY_RUN="True" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
    DRY_RUN="" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
}

# --- pre-check ---

@test "publish-crate: repackaging the built commit reproduces the verified digest" {
    build_and_clone
    cd "$CHECKOUT"
    run "$SCRIPT" precheck
    [ "$status" -eq 0 ]
    [[ "$output" == *"reproduced the verified digest sha256:$DIGEST"* ]]
}

@test "publish-crate: a checkout that packages to a different digest fails the pre-check" {
    build_and_clone
    printf '// drift\n' >> "$CHECKOUT/src/lib.rs"
    git -C "$CHECKOUT" -c user.email=test@example.com -c user.name=test commit -qam drift
    cd "$CHECKOUT"
    run "$SCRIPT" precheck
    [ "$status" -ne 0 ]
    [[ "$output" == *"did not reproduce the verified .crate"* ]]
    [[ "$output" == *"Nothing was published"* ]]
}

@test "publish-crate: a different Cargo version than the build recorded fails the pre-check" {
    build_and_clone
    cd "$CHECKOUT"
    TOOLCHAIN="1.0.0" run "$SCRIPT" precheck
    [ "$status" -ne 0 ]
    [[ "$output" == *"packaged with Cargo 1.0.0"* ]]
}

@test "publish-crate: without a committed Cargo.lock the pre-check uses the one in the verified .crate" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    # A second workspace member: the lockfile embedded in the .crate omits it.
    mkdir -p "$FIX/other/src"
    printf '[package]\nname = "wr-other"\nversion = "0.1.0"\nedition = "2021"\n' > "$FIX/other/Cargo.toml"
    : > "$FIX/other/src/lib.rs"
    printf '\n[workspace]\nmembers = ["other"]\n' >> "$FIX/Cargo.toml"
    git -C "$FIX" add -A
    git -C "$FIX" -c user.email=test@example.com -c user.name=test commit -qm workspace
    ( cd "$FIX" && cargo generate-lockfile )
    mv "$FIX/Cargo.lock" "$BATS_TEST_TMPDIR/Cargo.lock"
    "$REPO_ROOT/lib/cargo_package.sh" place-lockfile "$FIX" "$BATS_TEST_TMPDIR/Cargo.lock"
    cp "$("$REPO_ROOT/lib/cargo_package.sh" package "$FIX" wr-fixture)" "$DIST_DIR/"
    TOOLCHAIN="$(cargo --version | cut -d' ' -f2)"
    git clone -q "$FIX" "$BATS_TEST_TMPDIR/checkout"
    cd "$BATS_TEST_TMPDIR/checkout"
    [ ! -e Cargo.lock ]

    # prepare also installs the toolchain; stand in for rustup, which needs the network.
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/rustup"
    chmod +x "$BATS_TEST_TMPDIR/bin/rustup"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$SCRIPT" prepare
    [ "$status" -eq 0 ]
    cmp Cargo.lock "$BATS_TEST_TMPDIR/Cargo.lock"

    run "$SCRIPT" precheck
    [ "$status" -eq 0 ]
}

# --- already published ---

@test "publish-crate: a version crates.io does not list yet proceeds to the upload" {
    build_and_clone
    cd "$CHECKOUT"
    write_index "$DIGEST"
    sed -i '/"vers":"0.1.0"/d' "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    run "$SCRIPT" published
    [ "$status" -eq 0 ]
    [[ "$output" == *"not on crates.io yet"* ]]
    grep -qx 'already-published=false' "$GITHUB_OUTPUT"
}

@test "publish-crate: a version already on crates.io with the verified digest skips the token and the upload" {
    build_and_clone
    cd "$CHECKOUT"
    write_index "$DIGEST"
    run "$SCRIPT" published
    [ "$status" -eq 0 ]
    [[ "$output" == *"already on crates.io with the verified digest"* ]]
    [[ "$output" != *"YANKED"* ]]
    grep -qx 'already-published=true' "$GITHUB_OUTPUT"
    run grep -A2 -F 'uses: rust-lang/crates-io-auth-action@' "$ACTION"
    [[ "$output" == *"steps.index.outputs.already-published != 'true'"* ]]
    run grep -A2 -F 'id: publish' "$ACTION"
    [[ "$output" == *"steps.index.outputs.already-published != 'true'"* ]]
}

@test "publish-crate: an already-published version that is yanked says so and still skips the upload" {
    build_and_clone
    cd "$CHECKOUT"
    write_index "$DIGEST"
    sed -i 's/"vers":"0.1.0",/"vers":"0.1.0","yanked":true,/' "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    run "$SCRIPT" published
    [ "$status" -eq 0 ]
    [[ "$output" == *"wr-fixture@0.1.0 is YANKED"* ]]
    grep -qx 'already-published=true' "$GITHUB_OUTPUT"
}

@test "publish-crate: a version already on crates.io with another digest fails before any token" {
    build_and_clone
    cd "$CHECKOUT"
    write_index "$(printf '%064d' 1)"
    run "$SCRIPT" published
    [ "$status" -ne 0 ]
    [[ "$output" == *"already serves wr-fixture@0.1.0"* ]]
    [[ "$output" == *"Nothing was uploaded."* ]]
    [ ! -s "$GITHUB_OUTPUT" ]
}

@test "publish-crate: an unreadable index stops the publish" {
    build_and_clone
    cd "$CHECKOUT"
    export WRANGLE_CRATES_INDEX="file://$BATS_TEST_TMPDIR/no-such-index"
    run "$SCRIPT" published
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot read the crates.io index"* ]]
}

# --- post-upload gate ---

# cargo publish (1.100) writes target/package/tmp-crate/ and tmp-registry/, never
# target/package/<name>-<version>.crate, so the gate has only the index to go on.
@test "publish-crate: gate passes on what a real publish leaves: no .crate in target/package, the verified cksum in the index" {
    build_and_clone
    cd "$CHECKOUT"
    "$SCRIPT" precheck
    rm target/package/wr-fixture-0.1.0.crate
    [ -f target/package/tmp-crate/wr-fixture-0.1.0.crate ]
    write_index "$DIGEST"
    run "$SCRIPT" gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"crates.io serves the verified digest sha256:$DIGEST"* ]]
}

@test "publish-crate: gate says to yank only when crates.io records another cksum" {
    build_and_clone
    cd "$CHECKOUT"
    write_index "$(printf '%064d' 1)"
    run "$SCRIPT" gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"not the verified sha256:$DIGEST"* ]]
    [[ "$output" == *"cargo yank --version 0.1.0 wr-fixture"* ]]
}

@test "publish-crate: gate does not say to yank when the version is not listed" {
    build_and_clone
    cd "$CHECKOUT"
    write_index "$DIGEST"
    sed -i '/"vers":"0.1.0"/d' "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    run "$SCRIPT" gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"could not confirm wr-fixture@0.1.0"* ]]
    [[ "$output" == *"The upload may have succeeded"* ]]
    [[ "$output" != *"cargo yank"* ]]
}

@test "publish-crate: gate does not say to yank when the index cannot be read" {
    build_and_clone
    cd "$CHECKOUT"
    export WRANGLE_CRATES_INDEX="file://$BATS_TEST_TMPDIR/no-such-index"
    run "$SCRIPT" gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"could not confirm wr-fixture@0.1.0"* ]]
    [[ "$output" != *"cargo yank"* ]]
}

@test "publish-crate: gate retries until the index lists the version" {
    build_and_clone
    cd "$CHECKOUT"
    write_index "$DIGEST"
    entry="$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    mv "$entry" "$entry.later"
    ( sleep 2; mv "$entry.later" "$entry" ) &
    WRANGLE_INDEX_ATTEMPTS=10 WRANGLE_INDEX_DELAY=1 run "$SCRIPT" gate
    [ "$status" -eq 0 ]
}

@test "publish-crate: index_path follows the sparse-index layout" {
    # shellcheck source=actions/publish-crate/publish_crate.sh
    source "$SCRIPT"
    [ "$(index_path a)" = "1/a" ]
    [ "$(index_path ab)" = "2/ab" ]
    [ "$(index_path abc)" = "3/a/abc" ]
    [ "$(index_path Serde_JSON)" = "se/rd/serde_json" ]
}

# --- structure ---

@test "publish-crate: no token is requested until verify-vsa and the pre-check have run" {
    vsa="$(grep -n 'uses: \$/actions/verify-vsa' "$ACTION" | cut -d: -f1)"
    precheck="$(grep -n 'publish_crate.sh" precheck' "$ACTION" | cut -d: -f1)"
    index="$(grep -n 'publish_crate.sh" published' "$ACTION" | cut -d: -f1)"
    auth="$(grep -n 'uses: rust-lang/crates-io-auth-action@' "$ACTION" | cut -d: -f1)"
    publish="$(grep -n 'publish_crate.sh" publish$' "$ACTION" | cut -d: -f1)"
    [ "$vsa" -lt "$precheck" ]
    [ "$precheck" -lt "$index" ]
    [ "$index" -lt "$auth" ]
    [ "$auth" -lt "$publish" ]
}

@test "publish-crate: dry-run skips the token, the publish, and the gate" {
    run grep -c "inputs.dry-run != 'true'" "$ACTION"
    [ "$output" = "4" ]
    run grep -A2 -F 'uses: rust-lang/crates-io-auth-action@' "$ACTION"
    [[ "$output" == *"if: inputs.dry-run != 'true'"* ]]
}

@test "publish-crate: the token reaches only the cargo publish step, which does not compile" {
    run grep -c 'steps.auth.outputs.token' "$ACTION"
    [ "$output" = "1" ]
    run grep -B14 'publish_crate.sh" publish$' "$ACTION"
    [[ "$output" == *'CARGO_REGISTRY_TOKEN: ${{ steps.auth.outputs.token }}'* ]]
    grep -q 'cargo publish --no-verify --locked' "$SCRIPT"
}
