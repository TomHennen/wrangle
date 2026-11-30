#!/bin/bash
# Installs cargo-auditable from its upstream release assets into
# $WRANGLE_BIN_DIR, verified against a hardcoded SHA-256 per platform. Upstream
# publishes no signature or provenance, so the pinned checksum is the only tier.
#
# Usage: tools/cargo-auditable/install.sh

set -euo pipefail
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/download_verify.sh
source "$SCRIPT_DIR/../../lib/download_verify.sh"

VERSION="0.7.7"
BIN_DIR="${WRANGLE_BIN_DIR:-${RUNNER_TEMP:-.}/.wrangle/bin}"
WORK_DIR=""

# Prints "<asset triple> <sha256>" for a platform.
# Linux uses the static musl build so it runs on any hosted image.
host_asset() {
    local os="$1" arch="$2"
    case "$os/$arch" in
        Linux/x86_64)
            printf 'x86_64-unknown-linux-musl 7676443367c5e33d9fb22acef63cccb5e9202de12dae1b0579995eb3e2bc7a18\n' ;;
        Linux/aarch64|Linux/arm64)
            printf 'aarch64-unknown-linux-musl c324af56990601354bbf40080f582ba46f8ec8b807a1388e25bb7e429d285c18\n' ;;
        Darwin/arm64)
            printf 'aarch64-apple-darwin a66ad6392861ca1abfe0b02b522622d91edf63e5d7b60f4d3088b5c23d240c72\n' ;;
        Darwin/x86_64)
            printf 'x86_64-apple-darwin 4b87f06ea13d32466bbc68b1f5715ac11753a052d9935245380bddce8a3f0e50\n' ;;
        *)
            printf 'wrangle: no cargo-auditable release asset for %s/%s\n' "$os" "$arch" >&2
            return 1
            ;;
    esac
}

main() {
    if [[ $# -ne 0 ]]; then
        printf 'Usage: %s\n' "$0" >&2
        exit 1
    fi

    local info triple sha exe="cargo-auditable"
    info="$(host_asset "$(uname -s)" "$(uname -m)")"
    read -r triple sha <<<"$info"

    # The binary reports no version, so a stamp records the asset it came from.
    local stamp="$BIN_DIR/cargo-auditable.sha256"
    if [[ -x "$BIN_DIR/$exe" && -f "$stamp" && "$(cat "$stamp")" == "$sha" ]]; then
        printf 'wrangle: cargo-auditable %s already installed\n' "$VERSION"
        exit 0
    fi

    mkdir -p "$BIN_DIR"
    WORK_DIR="$(mktemp -d "$BIN_DIR/wrangle-cargo-auditable-XXXXXX")"
    trap 'rm -rf "$WORK_DIR"' EXIT

    local asset="cargo-auditable-$triple.tar.xz"
    wrangle_download_verify \
        "https://github.com/rust-secure-code/cargo-auditable/releases/download/v$VERSION/$asset" \
        "$sha" "$WORK_DIR/$asset"

    tar -xJf "$WORK_DIR/$asset" -C "$WORK_DIR" "cargo-auditable-$triple/$exe"
    chmod +x "$WORK_DIR/cargo-auditable-$triple/$exe"
    mv "$WORK_DIR/cargo-auditable-$triple/$exe" "$BIN_DIR/$exe"
    printf '%s\n' "$sha" > "$stamp"

    printf 'wrangle: installed cargo-auditable %s to %s\n' "$VERSION" "$BIN_DIR/$exe"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
