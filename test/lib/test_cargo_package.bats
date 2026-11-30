#!/usr/bin/env bats

# lib/cargo_package.sh against real cargo and dependency-free fixtures.

load "bats_helpers"

setup() {
    REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    PKG="$REPO_ROOT/lib/cargo_package.sh"
    FIX="$BATS_TEST_TMPDIR/fix"
    export CARGO_TERM_COLOR=never
}

sha() {
    sha256sum "$1" | cut -d' ' -f1
}

@test "cargo_package: a missing Cargo.lock fails before cargo can resolve a fresh one" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    run "$PKG" package "$FIX"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no Cargo.lock"* ]]
    [ ! -e "$FIX/Cargo.lock" ]
    [ ! -e "$FIX/target" ]
}

@test "cargo_package: a placed lockfile below the repo root packages only because it is git-excluded" {
    need_cargo
    wrangle_crate_fixture "$FIX/sub"
    rm -rf "$FIX/sub/.git"
    git -C "$FIX" init -q
    git -C "$FIX" add -A
    git -C "$FIX" -c user.email=test@example.com -c user.name=test commit -qm init
    ( cd "$FIX/sub" && cargo generate-lockfile )
    mv "$FIX/sub/Cargo.lock" "$BATS_TEST_TMPDIR/Cargo.lock"

    "$PKG" place-lockfile "$FIX/sub" "$BATS_TEST_TMPDIR/Cargo.lock"
    [ -z "$(git -C "$FIX" status --porcelain)" ]
    run "$PKG" package "$FIX/sub"
    [ "$status" -eq 0 ]
    [[ "${lines[-1]}" == "$FIX/sub/target/package/wr-fixture-0.1.0.crate" ]]

    : > "$FIX/.git/info/exclude"
    run "$PKG" package "$FIX/sub"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Cargo.lock"* ]]
}

@test "cargo_package: place-lockfile anchors the exclude to the crate's subdirectory" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    mkdir -p "$FIX/sub"
    printf '# lock\n' > "$BATS_TEST_TMPDIR/Cargo.lock"
    "$PKG" place-lockfile "$FIX/sub" "$BATS_TEST_TMPDIR/Cargo.lock"
    run tail -n1 "$FIX/.git/info/exclude"
    [ "$output" = "/sub/Cargo.lock" ]
}

@test "cargo_package: place-lockfile refuses to overwrite an existing Cargo.lock" {
    mkdir -p "$FIX"
    printf 'committed\n' > "$FIX/Cargo.lock"
    printf 'generated\n' > "$BATS_TEST_TMPDIR/Cargo.lock"
    run "$PKG" place-lockfile "$FIX" "$BATS_TEST_TMPDIR/Cargo.lock"
    [ "$status" -ne 0 ]
    [ "$(cat "$FIX/Cargo.lock")" = "committed" ]
}

@test "cargo_package: an untracked file fails packaging (never --allow-dirty)" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    ( cd "$FIX" && cargo generate-lockfile )
    git -C "$FIX" add Cargo.lock
    git -C "$FIX" -c user.email=test@example.com -c user.name=test commit -qm lock
    printf 'stray\n' > "$FIX/stray.txt"

    run "$PKG" package "$FIX"
    [ "$status" -ne 0 ]
    [[ "$output" == *"stray.txt"* ]]
    [ ! -e "$FIX/target/package/wr-fixture-0.1.0.crate" ]
    run grep -rn -e '--allow-dirty' "$REPO_ROOT/lib/cargo_package.sh" \
        "$REPO_ROOT/build/actions/rust" "$REPO_ROOT/actions/publish-crate" \
        --include='*.sh' --include='*.yml'
    [ "$status" -ne 0 ]
}

@test "cargo_package: two checkouts of one commit package to the same digest" {
    need_cargo
    wrangle_crate_fixture "$FIX"
    ( cd "$FIX" && cargo generate-lockfile )
    git -C "$FIX" add Cargo.lock
    git -C "$FIX" -c user.email=test@example.com -c user.name=test commit -qm lock
    git clone -q "$FIX" "$BATS_TEST_TMPDIR/clone"

    first="$("$PKG" package "$FIX")"
    second="$("$PKG" package "$BATS_TEST_TMPDIR/clone")"
    [ "$(sha "$first")" = "$(sha "$second")" ]
}

@test "cargo_package: a workspace with several members needs the package input" {
    need_cargo
    WS="$BATS_TEST_TMPDIR/ws"
    wrangle_crate_fixture "$WS/a" wr-a
    wrangle_crate_fixture "$WS/b" wr-b
    rm -rf "$WS/a/.git" "$WS/b/.git"
    printf '[workspace]\nmembers = ["a", "b"]\nresolver = "2"\n' > "$WS/Cargo.toml"

    run "$PKG" identity "$WS"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Set the package input"* ]]

    run "$PKG" identity "$WS" wr-b
    [ "$status" -eq 0 ]
    [[ "$output" == wr-b$'\t'0.1.0$'\t'* ]]
}
