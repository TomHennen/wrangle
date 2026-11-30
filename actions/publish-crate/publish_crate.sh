#!/bin/bash
# Steps of the publish-crate action: upload the VSA-verified .crate bytes
# through crates.io's publish endpoint, then confirm the index cksum.
#
# Usage: publish_crate.sh <validate|published|publish|gate>
# Env: RESOURCE_URI (pkg:cargo/<name>@<version>), DRY_RUN; DIST_DIR (holds the
#      verified .crate) for all but validate; CRATES_IO_TOKEN for publish.
#      WRANGLE_CRATES_INDEX and WRANGLE_CRATES_API override the crates.io URLs.

set -euo pipefail
set -f

INDEX_ATTEMPTS="${WRANGLE_INDEX_ATTEMPTS:-12}"
INDEX_DELAY="${WRANGLE_INDEX_DELAY:-10}"
USER_AGENT="wrangle-publish-crate (https://github.com/TomHennen/wrangle)"

die() {
    printf 'wrangle/publish-crate: %s\n' "$1" >&2
    exit 1
}

validate() {
    [[ "${RESOURCE_URI:-}" =~ ^pkg:cargo/[A-Za-z0-9_][A-Za-z0-9_-]*@[0-9][A-Za-z0-9.+-]*$ ]] \
        || die "resource-uri must be pkg:cargo/<name>@<version>, got: ${RESOURCE_URI:-<empty>}"
    [[ "${DRY_RUN:-}" == "true" || "${DRY_RUN:-}" == "false" ]] \
        || die "dry-run must be true or false, got: ${DRY_RUN:-<empty>}"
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
    status="$(curl --silent --show-error --location --user-agent "$USER_AGENT" \
        --output "$body" --write-out '%{http_code}' "$url")" || status="unreadable"
    # curl reports 000 for a file:// index.
    [[ "$status" == "000" && "$url" == file://* ]] && status=200
    case "$status" in
        200) jq -r --arg v "$version" 'select(.vers == $v) | [.cksum, (.yanked // false | tostring)] | @tsv' "$body" ;;
        404) ;;
        *) return 1 ;;
    esac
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

# Prints the readme path from the .crate's Cargo.toml, empty when it has none.
# Cargo generates that file with one `key = value` per line.
manifest_readme() {
    local crate="$1" line
    line="$(tar -xzOf "$crate" "$(crate_name)-$(crate_version)/Cargo.toml" \
        | awk '/^\[/ { in_package = ($0 == "[package]") } in_package && /^readme[ =]/')" \
        || die "${crate##*/} holds no $(crate_name)-$(crate_version)/Cargo.toml"
    [[ -z "$line" || "$line" == "readme = false" ]] && return 0
    [[ "$line" =~ ^readme\ =\ \"([^\"\\]+)\"$ ]] \
        || die "cannot read the readme path in ${crate##*/}: $line. Nothing was uploaded."
    printf '%s' "${BASH_REMATCH[1]}"
}

le32() {
    printf '%b' "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' \
        $(( $1 & 255 )) $(( $1 >> 8 & 255 )) $(( $1 >> 16 & 255 )) $(( $1 >> 24 & 255 )))"
}

# Writes the publish request body for <crate> to <work>/body:
# u32 LE length + JSON, u32 LE length + .crate
# (https://doc.rust-lang.org/cargo/reference/registry-web-api.html#publish).
# crates.io reads everything but the README from the .crate's own Cargo.toml.
write_body() {
    local crate="$1" work="$2" readme_file
    readme_file="$(manifest_readme "$crate")"
    : > "$work/readme"
    if [[ -n "$readme_file" ]]; then
        tar -xzOf "$crate" "$(crate_name)-$(crate_version)/$readme_file" > "$work/readme" 2>/dev/null \
            || printf 'No %s in the crate; publishing without a README.\n' "$readme_file"
    fi
    jq -cjn --arg name "$(crate_name)" --arg vers "$(crate_version)" \
        --arg readme_file "$readme_file" --rawfile readme "$work/readme" \
        '{name: $name, vers: $vers, readme: $readme, readme_file: $readme_file}' > "$work/json"
    {
        le32 "$(wc -c < "$work/json")"
        cat "$work/json"
        le32 "$(wc -c < "$crate")"
        cat "$crate"
    } > "$work/body"
}

publish() {
    local crate work status
    crate="$(verified_crate)"
    work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/wrangle-crate-upload.XXXXXX")"
    write_body "$crate" "$work"
    if [[ "$DRY_RUN" == "true" ]]; then
        printf 'dry-run: built the upload for %s (sha256:%s); no token requested, nothing uploaded.\n' \
            "${crate##*/}" "$(sha256_of "$crate")"
        return 0
    fi
    [[ -n "${CRATES_IO_TOKEN:-}" ]] || die "no crates.io token. Nothing was uploaded."
    # The token reaches curl on stdin, never argv.
    status="$(curl --silent --show-error --max-time 300 --user-agent "$USER_AGENT" \
        --header @- --header 'Content-Type: application/octet-stream' --header 'Accept: application/json' \
        --upload-file "$work/body" --output "$work/response" --write-out '%{http_code}' \
        "${WRANGLE_CRATES_API:-https://crates.io}/api/v1/crates/new" <<<"Authorization: $CRATES_IO_TOKEN")" \
        || die "the upload request did not complete; the next step checks whether crates.io recorded it."
    if [[ "$status" != "200" ]] || ! jq -e '(.errors // []) | length == 0' "$work/response" > /dev/null; then
        die "crates.io rejected the upload (HTTP $status): $(jq -r '[.errors[]?.detail] | join("; ")' "$work/response" 2>/dev/null || cat "$work/response")"
    fi
    printf 'Uploaded %s (sha256:%s) to crates.io.\n' "${crate##*/}" "$(sha256_of "$crate")"
}

# Confirms what crates.io recorded for the upload.
gate() {
    local name version expected entry cksum="" i
    name="$(crate_name)"
    version="$(crate_version)"
    expected="$(sha256_of "$(verified_crate)")"

    for (( i = 1; i <= INDEX_ATTEMPTS; i++ )); do
        entry="$(index_entry "$name" "$version")" || entry=""
        IFS=$'\t' read -r cksum _ <<<"$entry"
        [[ -n "$cksum" ]] && break
        (( i < INDEX_ATTEMPTS )) && sleep "$INDEX_DELAY"
    done
    if [[ -z "$cksum" ]]; then
        die "could not confirm $name@$version in the crates.io index after $INDEX_ATTEMPTS attempts. The upload may have succeeded. Do not yank on this alone: look for version $version at ${WRANGLE_CRATES_INDEX:-https://index.crates.io}/$(index_path "$name") (its cksum must be $expected), or re-run this job, which does not upload again."
    fi
    [[ "$cksum" == "$expected" ]] \
        || die "crates.io serves sha256:$cksum for $name@$version, not the verified sha256:$expected. Yank it: cargo yank --version $version $name"
    printf 'crates.io serves the verified digest sha256:%s for %s@%s\n' "$expected" "$name" "$version"
}

main() {
    case "${1:-}" in
        validate|published|publish|gate)
            validate
            [[ "$1" == "validate" ]] || "$1"
            ;;
        *)
            printf 'Usage: %s <validate|published|publish|gate>\n' "$0" >&2
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
