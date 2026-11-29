#!/usr/bin/env bats

# Unit tests for tools/cargo-auditable/install.sh. The real download and
# install run in build/actions/rust/bin/test.bats (network).

setup() {
    INSTALL="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)/install.sh"
    export WRANGLE_BIN_DIR="$BATS_TEST_TMPDIR/bin"
}

@test "cargo-auditable install: every rustbin runner platform has a pinned asset" {
    # shellcheck source=tools/cargo-auditable/install.sh
    source "$INSTALL"
    for platform in "Linux x86_64" "Linux aarch64" "Darwin arm64" "Darwin x86_64"; do
        read -r os arch <<<"$platform"
        run host_asset "$os" "$arch"
        [ "$status" -eq 0 ]
        [[ "$output" =~ ^[a-z0-9_-]+\ tar\.xz\ [a-f0-9]{64}$ ]]
    done
}

@test "cargo-auditable install: a platform with no pinned asset fails without downloading" {
    # Stands in for an unsupported host, which no test runner is.
    mkdir -p "$BATS_TEST_TMPDIR/shim"
    printf '#!/bin/bash\nprintf "FreeBSD\\n"\n' > "$BATS_TEST_TMPDIR/shim/uname"
    chmod +x "$BATS_TEST_TMPDIR/shim/uname"
    PATH="$BATS_TEST_TMPDIR/shim:$PATH" run "$INSTALL"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no cargo-auditable release asset for FreeBSD/FreeBSD"* ]]
    [ ! -e "$WRANGLE_BIN_DIR" ]
}
