#!/bin/bash
# Steps of the publish-crate action. `cargo publish` cannot upload an existing
# .crate, so the crate is repackaged and its digest checked against the
# VSA-verified one before a token exists and again after the upload.
#
# Usage: publish_crate.sh <validate|prepare|precheck|published|publish|gate>
# Env: RESOURCE_URI (pkg:cargo/<name>@<version>), TOOLCHAIN, INPUT_PATH,
#      DRY_RUN, REF; DIST_DIR (holds the verified .crate) for all but validate.
#      The caller selects the toolchain with RUSTUP_TOOLCHAIN.
#      WRANGLE_CRATES_INDEX overrides the sparse index URL.

set -euo pipefail
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/cargo_package.sh
source "$SCRIPT_DIR/../../lib/cargo_package.sh"

INDEX_ATTEMPTS="${WRANGLE_INDEX_ATTEMPTS:-12}"
INDEX_DELAY="${WRANGLE_INDEX_DELAY:-10}"

die() {
    printf 'wrangle/publish-crate: %s\n' "$1" >&2
    exit 1
}

validate() {
    [[ "${RESOURCE_URI:-}" =~ ^pkg:cargo/[A-Za-z0-9_][A-Za-z0-9_-]*@[0-9][A-Za-z0-9.+-]*$ ]] \
        || die "resource-uri must be pkg:cargo/<name>@<version>, got: ${RESOURCE_URI:-<empty>}"
    require_release_toolchain "${TOOLCHAIN:-}" || exit 1
    [[ "${DRY_RUN:-}" == "true" || "${DRY_RUN:-}" == "false" ]] \
        || die "dry-run must be true or false, got: ${DRY_RUN:-<empty>}"
    [[ "${REF:-}" =~ ^[A-Za-z0-9._/-]+$ ]] || die "invalid ref: ${REF:-<empty>}"
    "$SCRIPT_DIR/../../lib/validate_path.sh" "${INPUT_PATH:-}"
}

crate_name() {
    local rest="${RESOURCE_URI#pkg:cargo/}"
    printf '%s' "${rest%%@*}"
}

crate_version() {
    printf '%s' "${RESOURCE_URI#*@}"
}

# The .crate verify-vsa checked, named by the resource URI it was checked against.
verified_crate() {
    local crate
    crate="$DIST_DIR/$(crate_name)-$(crate_version).crate"
    [[ -f "$crate" ]] || die "no $(crate_name)-$(crate_version).crate in the dist artifact"
    printf '%s' "$crate"
}

sha256_of() {
    sha256sum "$1" | cut -d' ' -f1
}

# Sparse-index path for a crate name (https://doc.rust-lang.org/cargo/reference/registry-index.html#index-files).
index_path() {
    local name="${1,,}"
    case "${#name}" in
        1) printf '1/%s' "$name" ;;
        2) printf '2/%s' "$name" ;;
        3) printf '3/%s/%s' "${name:0:1}" "$name" ;;
        *) printf '%s/%s/%s' "${name:0:2}" "${name:2:2}" "$name" ;;
    esac
}

# Prints <cksum>\t<yanked: true|false> as the index records <name> <version>;
# empty if not listed. Fails when the index cannot be read.
index_entry() {
    local name="$1" version="$2"
    local url body status
    url="${WRANGLE_CRATES_INDEX:-https://index.crates.io}/$(index_path "$name")"
    body="$(mktemp "${RUNNER_TEMP:-/tmp}/wrangle-crate-index.XXXXXX")"
    status="$(curl --silent --show-error --location --user-agent wrangle-publish-crate \
        --output "$body" --write-out '%{http_code}' "$url")" || status="unreadable"
    # curl reports 000 for a file:// index.
    [[ "$status" == "000" && "$url" == file://* ]] && status=200
    case "$status" in
        200) jq -r --arg v "$version" 'select(.vers == $v) | [.cksum, (.yanked // false | tostring)] | @tsv' "$body" ;;
        404) ;;
        *) return 1 ;;
    esac
}

# .crate bytes differ between Cargo versions.
require_toolchain() {
    local active
    active="$(cd "$INPUT_PATH" && cargo --version | cut -d' ' -f2)"
    [[ "$active" == "$TOOLCHAIN" ]] \
        || die "Cargo $active is active, but the crate was packaged with Cargo $TOOLCHAIN"
}

prepare() {
    local crate
    crate="$(verified_crate)"
    rustup toolchain install "$TOOLCHAIN" --profile minimal
    [[ -f "$INPUT_PATH/Cargo.lock" ]] && return 0
    printf 'No committed Cargo.lock; using the one embedded in the verified .crate.\n'
    local lock_dir
    lock_dir="$(mktemp -d "${RUNNER_TEMP:-/tmp}/wrangle-crate-lock.XXXXXX")"
    tar -xzf "$crate" -O "$(crate_name)-$(crate_version)/Cargo.lock" > "$lock_dir/Cargo.lock"
    place_lockfile "$INPUT_PATH" "$lock_dir/Cargo.lock"
    # The embedded lockfile covers this crate only; Cargo adds the other
    # workspace members' entries (reading the registry) and keeps the existing ones.
    ( cd "$INPUT_PATH" && cargo_with_cooldown metadata --format-version 1 > /dev/null )
}

precheck() {
    local crate expected rebuilt actual
    crate="$(verified_crate)"
    expected="$(sha256_of "$crate")"
    require_toolchain
    rebuilt="$(cargo_package_crate "$INPUT_PATH" "$(crate_name)")"
    [[ "${rebuilt##*/}" == "${crate##*/}" ]] \
        || die "this checkout packages ${rebuilt##*/}, but the verified crate is ${crate##*/}"
    actual="$(sha256_of "$rebuilt")"
    if [[ "$actual" != "$expected" ]]; then
        die "repackaging did not reproduce the verified .crate (verified sha256:$expected, repackaged sha256:$actual). Nothing was published."
    fi
    printf 'Repackaging reproduced the verified digest sha256:%s\n' "$expected"
}

# Writes already-published=true|false. A version crates.io already serves is
# never uploaded again: same digest is success, another digest is an error.
published() {
    local name version expected entry cksum yanked
    name="$(crate_name)"
    version="$(crate_version)"
    expected="$(sha256_of "$(verified_crate)")"
    entry="$(index_entry "$name" "$version")" \
        || die "cannot read the crates.io index for $name. Nothing was uploaded."
    if [[ -z "$entry" ]]; then
        printf '%s@%s is not on crates.io yet; requesting a token.\n' "$name" "$version"
        printf 'already-published=false\n' >> "$GITHUB_OUTPUT"
        return 0
    fi
    IFS=$'\t' read -r cksum yanked <<<"$entry"
    [[ "$cksum" == "$expected" ]] \
        || die "crates.io already serves $name@$version as sha256:$cksum, not the verified sha256:$expected. Nothing was uploaded."
    printf '%s@%s is already on crates.io with the verified digest sha256:%s. Skipping the token and the upload.\n' \
        "$name" "$version" "$expected"
    if [[ "$yanked" == "true" ]]; then
        printf 'Note: %s@%s is YANKED on crates.io; this run did not change that.\n' "$name" "$version"
    fi
    printf 'already-published=true\n' >> "$GITHUB_OUTPUT"
}

publish() {
    require_toolchain
    # The gate must hash what cargo publish writes, not the pre-check's copy.
    local name target_dir
    name="$(crate_name)"
    IFS=$'\t' read -r _ _ target_dir < <(cargo_package_identity "$INPUT_PATH" "$name")
    [[ -n "$target_dir" ]] || die "cannot locate the cargo target directory"
    rm -f "$target_dir/package/$name-$(crate_version).crate"
    ( cd "$INPUT_PATH" && cargo publish --no-verify --locked --package "$(crate_name)" )
}

gate() {
    local name version crate expected target_dir uploaded actual cksum="" i
    name="$(crate_name)"
    version="$(crate_version)"
    crate="$(verified_crate)"
    expected="$(sha256_of "$crate")"
    local yank="If this run uploaded $name@$version, yank it: cargo yank --version $version $name"

    IFS=$'\t' read -r _ _ target_dir < <(cargo_package_identity "$INPUT_PATH" "$name")
    uploaded="$target_dir/package/$name-$version.crate"
    [[ -f "$uploaded" ]] || die "cargo publish left no $uploaded to check. $yank"
    actual="$(sha256_of "$uploaded")"
    [[ "$actual" == "$expected" ]] \
        || die "cargo publish uploaded sha256:$actual, not the verified sha256:$expected. $yank"

    for (( i = 1; i <= INDEX_ATTEMPTS; i++ )); do
        IFS=$'\t' read -r cksum _ < <(index_entry "$name" "$version") || cksum=""
        [[ -n "$cksum" ]] && break
        sleep "$INDEX_DELAY"
    done
    [[ -n "$cksum" ]] || die "$name@$version is not in the crates.io index; cannot confirm the published bytes. $yank"
    [[ "$cksum" == "$expected" ]] \
        || die "crates.io serves sha256:$cksum for $name@$version, not the verified sha256:$expected. $yank"
    printf 'crates.io serves the verified digest sha256:%s for %s@%s\n' "$expected" "$name" "$version"
}

main() {
    case "${1:-}" in
        validate|prepare|precheck|published|publish|gate)
            validate
            [[ "$1" == "validate" ]] || "$1"
            ;;
        *)
            printf 'Usage: %s <validate|prepare|precheck|published|publish|gate>\n' "$0" >&2
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
