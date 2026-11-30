#!/bin/bash
# Append the signed VSA to each per-artifact <artifact>.intoto.jsonl bundle the
# attest job assembled (provenance + that subject's signed SBOM + scan/v1), and
# deliver the result.
#
# Subcommands:
#   run    per subject: verify against the policy, sign the VSA, and append it to
#          the attest-assembled bundle — all in one process, so an unsigned VSA
#          never lives on disk across a step boundary. Each signed VSA is also
#          posted to the GitHub attestation store (by-digest discovery); with
#          OCI_TARGET set it is additionally pushed as its own OCI referrer. The
#          SBOM + scan/v1 metadata is signed AND assembled into the bundle in the
#          attest job (all build types); verify only appends the VSA.
#   attach upload the rationalized asset set (per-subject dist + bundle, and one
#          <type>-metadata-<sn>.zip) to the GitHub release for the current tag.
#          Inputs: BUNDLE_OUT, BUILD_TYPE, DIST_DIR, METADATA_ROOT (zipped into
#          the metadata asset), METADATA_ZIP_NAME.
#   attach-unattested  the disabled-attestation publish: no bundles/VSAs, so
#          upload the release artifacts (a checksums manifest scopes them when
#          present, else the flat dist) and the metadata zip, and mark the
#          release body unattested. Inputs: DIST_DIR, METADATA_ROOT, METADATA_ZIP_NAME.
#
# Both attach subcommands drive a draft -> attach-all -> publish flow: the
# release is created as a draft, every asset (and, for unattested, the body
# marker) is attached, then the draft is flipped to published as the final step.
# GitHub immutable releases freeze a release at publish, so no asset or body edit
# may happen after the flip.
#
# Arg-builder functions are pure so unit tests can assert the CLI shape offline.
# Inputs arrive as env vars: SUBJECTS (newline-separated), POLICY, COLLECTOR,
# FAIL, CONTEXT, BUNDLE_IN (the attest-assembled bundle directory), BUNDLE_OUT,
# GITHUB_REPOSITORY (store push target), GITHUB_TOKEN (bnd reads it to auth the
# store push), and optional ATTESTATION, OCI_TARGET, and RESOURCE_URI_PREFIX.

set -euo pipefail
set -f  # disable globbing — processes external input

VERIFY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$VERIFY_DIR/../../lib" && pwd)"
REPO_ROOT="$(cd "$VERIFY_DIR/../.." && pwd)"

# Resolve a relative policy path against the action's checkout (where the
# PolicySets ship), not the caller's CWD. Absolute paths and ampel locators
# (anything with ://) pass through unchanged.
wrangle_resolve_policy() {
    case "$1" in
        /*|*://*) printf '%s\n' "$1" ;;
        *)        printf '%s\n' "$REPO_ROOT/$1" ;;
    esac
}

# Shared build-metadata primitives, also used by the attest job: wrangle_retry_once,
# wrangle_push_store, wrangle_push_oci_referrer, wrangle_read_subjects.
# shellcheck source=../../lib/sign_metadata.sh
source "$LIB_DIR/sign_metadata.sh"

# shellcheck source=../../lib/read_catalog.sh
source "$LIB_DIR/read_catalog.sh"
# shellcheck source=../../lib/verify_image_vsa.sh
source "$LIB_DIR/verify_image_vsa.sh"
# Toolbox dispatch (image resolution + VSA gate + hardened docker run + token
# mint), shared with the attest job's signer helpers.
# shellcheck source=../../lib/toolbox_run.sh
source "$LIB_DIR/toolbox_run.sh"

# Shared dist-artifact resolution (checksums manifest / glob) into WRANGLE_RESOLVED,
# the same resolvers the attest and verify jobs use to derive subjects.
# shellcheck source=../../lib/resolve_subjects.sh
source "$LIB_DIR/resolve_subjects.sh"

WRANGLE_CATALOG="${WRANGLE_CATALOG:-$REPO_ROOT/tools/catalog.json}"

# Emit the ampel subject flag for one subject, one arg per line. A digest-form
# subject (algo:hex, e.g. a container) passes through; a file subject is hashed
# to sha256 ourselves and passed as --subject-hash so the VSA subject carries a
# single sha256 digest — ampel's file hasher emits sha256+sha512, but the GitHub
# attestation store rejects a multi-digest subject.
wrangle_subject_arg() {
    local subject="$1" digest
    if [[ "$subject" =~ ^[a-z0-9]+:[a-f0-9]+$ ]]; then
        printf -- '--subject=%s\n' "$subject"
        return 0
    fi
    # A missing/unreadable subject file must fail closed, not yield an empty hash.
    digest="$(sha256sum "$subject")" || return 1
    printf -- '--subject-hash=sha256:%s\n' "${digest%% *}"
}

# Print the ampel context for one subject: CONTEXT as given, or — when
# RESOURCE_URI_PREFIX is set — CONTEXT plus a vsa.resourceUri of
# <prefix>/<the subject file's basename>.
wrangle_subject_context() {
    local subject="$1" prefix="${RESOURCE_URI_PREFIX:-}" asset
    if [[ -z "$prefix" ]]; then
        printf '%s\n' "${CONTEXT:-}"
        return 0
    fi
    # No comma or '=': the URI lands inside ampel's comma-split context list.
    if [[ ! "$prefix" =~ ^[A-Za-z0-9._:/@+-]*[A-Za-z0-9._:@+-]$ ]]; then
        printf 'wrangle: invalid resource-uri-prefix "%s" — [A-Za-z0-9._:/@+-] with no trailing slash\n' "$prefix" >&2
        return 1
    fi
    if [[ ",${CONTEXT:-}" == *,vsa.resourceUri:* ]]; then
        printf 'wrangle: pass vsa.resourceUri in context or resource-uri-prefix, not both\n' >&2
        return 1
    fi
    asset="${subject##*/}"
    if [[ "$subject" =~ ^[a-z0-9]+:[a-f0-9]+$ || ! "$asset" =~ ^[A-Za-z0-9._-]+$ ]]; then
        printf 'wrangle: resource-uri-prefix needs a plainly named file subject, got: %s\n' "$subject" >&2
        return 1
    fi
    printf '%s%svsa.resourceUri:%s/%s\n' "${CONTEXT:-}" "${CONTEXT:+,}" "$prefix" "$asset"
}

# Build the ampel verify arg vector (one arg per line for mapfile). $1 = subject;
# $2 = unsigned-VSA output; $3 = the attest-assembled per-artifact bundle
# (provenance + that subject's SBOM/scan), fed as a jsonl: collector so the
# verdict (and VSA) cover those tenets. COLLECTOR (when set, e.g. container's
# oci:) is an additional collector. Must be a collector, not --attestation (which
# parses only one statement; the bundle is multi-line).
wrangle_ampel_verify_args() {
    local subject="$1" results_path="$2" bundle="$3"
    # Capture (not process-substitute) so a subject-hashing failure aborts.
    local subject_arg context
    subject_arg="$(wrangle_subject_arg "$subject")"
    context="$(wrangle_subject_context "$subject")" || return 1
    local args=(verify "$subject_arg"
        --collector="jsonl:$bundle")
    [[ -n "${COLLECTOR:-}" ]] && args+=(--collector="$COLLECTOR")
    # shellcheck disable=SC2153 # env-var inputs; the sourced validate script's lowercase locals trip the misspelling heuristic
    args+=(--policy="$(wrangle_resolve_policy "$POLICY")"
        --exit-code="$FAIL"
        --attest-results
        --attest-format=vsa
        --results-path="$results_path")
    [[ -n "$context" ]] && args+=(--context "$context")
    [[ -n "${ATTESTATION:-}" ]] && args+=(--attestation "$ATTESTATION")
    args+=(--format=html)
    printf '%s\n' "${args[@]}"
}

# Build the wrangle-attest argument vector that signs the statement at $1 into
# a compact signed bundle line at $2.
wrangle_attest_sign_args() {
    printf '%s\n' --sign "--statement=$1" "--out=$2"
}

# Run ampel verify in the VSA-gated toolbox image. The bundle, results path, and
# (relative) BUNDLE_OUT ride the workspace/temp mounts; only the policy dir needs
# an extra mount — a disk policy resolves under the action checkout, outside the
# workspace (a *://* locator is fetched, not read). An oci: collector reads
# attestations from ghcr, so it also gets the job's registry login and token.
wrangle_ampel() {
    local policy
    policy="$(wrangle_resolve_policy "$POLICY")"
    local -a extra=()
    case "$policy" in
        *://*) ;;
        *)     extra+=(--mount "$(dirname "$policy")") ;;
    esac
    [[ -n "${COLLECTOR:-}" ]] && extra+=(--docker-config --env GITHUB_TOKEN)
    wrangle_toolbox_exec "${extra[@]}" -- ampel "$@"
}

# ampel verify one subject -> unsigned VSA at $2, streaming the report to the
# step summary. $1 is the subject; $3 the attest-assembled bundle fed to the
# policy as the jsonl collector.
wrangle_verify_emit_vsa() {
    local subject="$1" results_path="$2" bundle="$3"
    local args report rc=0
    mapfile -t args < <(wrangle_ampel_verify_args "$subject" "$results_path" "$bundle")
    # Fail closed: an aborted arg builder (e.g. a subject file we couldn't hash)
    # yields a short/empty vector, never a silently mis-verified subject.
    if [[ "${args[0]:-}" != "verify" || "${args[1]:-}" != --subject* ]]; then
        printf 'wrangle: could not build ampel args for %s\n' "$subject" >&2
        return 2
    fi

    # Capture the report to a file before sanitizing: ampel's --exit-code carries
    # the policy verdict, and piping straight into the truncating sanitizer could
    # SIGPIPE ampel and flip a PASS into a blocked release.
    report="$(mktemp)"
    wrangle_retry_once "$report" wrangle_ampel "${args[@]}" || rc=$?
    wrangle_sanitize_output < "$report" >> "$GITHUB_STEP_SUMMARY"
    # The step summary is easy to miss, so echo a failed report to the job log.
    if [[ "$rc" -ne 0 ]]; then
        printf 'wrangle: ampel verification failed for %s (exit %s):\n' "$subject" "$rc" >&2
        cat "$report" >&2
    fi
    rm -f "$report"
    return "$rc"
}

# Sign the unsigned VSA at $1 in place via wrangle-attest (in the toolbox
# container, minting a step-local SIGSTORE_ID_TOKEN threaded by name); the
# signed statement lands at $1.
wrangle_sign_vsa() {
    local vsa="$1"
    local args
    mapfile -t args < <(wrangle_attest_sign_args "$vsa.unsigned" "$vsa")
    mv "$vsa" "$vsa.unsigned"
    local rc=0
    wrangle_retry_once /dev/null wrangle_toolbox_exec \
        --sigstore -- wrangle-attest "${args[@]}" || rc=$?
    rm -f "$vsa.unsigned"
    # An empty signed VSA would silently append no line to the bundle (jq -c on
    # empty input yields nothing). Fail closed, matching the attest side
    # (lib/sign_metadata.sh).
    if [[ "$rc" -eq 0 && ! -s "$vsa" ]]; then
        printf 'wrangle: VSA signing produced no output for %s\n' "$vsa" >&2
        return 1
    fi
    return "$rc"
}

# Push the signed VSA at $1 as its own OCI referrer (container only). Fails
# closed: a missing by-digest VSA is a real delivery gap. No-op without OCI_TARGET.
wrangle_push_bundle() {
    wrangle_push_oci_referrer "$1"
}

# Verify every subject, sign its VSA, and append it to that subject's
# attest-assembled bundle — all in one process so an unsigned VSA never crosses a
# boundary.
wrangle_run() {
    # shellcheck source=validate_verify_inputs.sh
    source "$VERIFY_DIR/validate_verify_inputs.sh"

    # shellcheck source=../../lib/env.sh
    source "$LIB_DIR/env.sh"
    # shellcheck source=../../lib/sanitize.sh
    source "$LIB_DIR/sanitize.sh"

    local -a WRANGLE_SUBJECTS
    wrangle_read_subjects

    # Validate each subject; shared inputs revalidate identically. The artifact-
    # name arg is a fixed placeholder — that input never reaches a shell command.
    # shellcheck disable=SC2153 # env-var inputs; the sourced validate script's lowercase locals trip the misspelling heuristic
    local subject
    for subject in "${WRANGLE_SUBJECTS[@]}"; do
        wrangle_validate_verify_inputs "vsa.intoto.jsonl" "$subject" "$POLICY" \
            "$COLLECTOR" "$FAIL" "${CONTEXT:-}" "${ATTESTATION:-}" "${OCI_TARGET:-}"
        wrangle_subject_context "$subject" >/dev/null
    done

    mkdir -p "$BUNDLE_OUT"
    local tmp_vsa vsa_line
    tmp_vsa="$(mktemp "${RUNNER_TEMP:-/tmp}/vsa.XXXXXX")"
    vsa_line="$(mktemp "${RUNNER_TEMP:-/tmp}/vsaline.XXXXXX")"
    local name src bundle
    for subject in "${WRANGLE_SUBJECTS[@]}"; do
        name="$(wrangle_bundle_name "$subject")"
        # Fail closed: the attest job assembled this subject's provenance + signed
        # metadata into BUNDLE_IN; a missing bundle is a wiring/attest bug, never a
        # VSA-only bundle.
        src="$BUNDLE_IN/$name"
        if [[ ! -s "$src" ]]; then
            printf 'wrangle: attest-assembled bundle %s missing or empty\n' "$src" >&2
            rm -f "$tmp_vsa" "$vsa_line"
            return 1
        fi
        bundle="$BUNDLE_OUT/$name"
        # When BUNDLE_OUT == BUNDLE_IN (the metadata dir) the bundle is already in
        # place; otherwise stage attest's copy so the VSA appends to it.
        [[ "$src" -ef "$bundle" ]] || cp "$src" "$bundle"
        # Truncate the reused temp so a prior subject's VSA can never survive an
        # emit that exits 0 without writing.
        : > "$tmp_vsa"
        # Verify against the policy, feeding the bundle (provenance + SBOM/scan) as
        # the jsonl collector so the verdict/VSA cover those tenets.
        wrangle_verify_emit_vsa "$subject" "$tmp_vsa" "$bundle"
        wrangle_sign_vsa "$tmp_vsa"
        # Normalize the signed statement to one compact JSON line: appended to
        # the bundle, posted to the store, and pushed alone as the OCI referrer
        # (cosign attach rejects multi-line).
        jq -c . "$tmp_vsa" > "$vsa_line"
        cat "$vsa_line" >> "$bundle"
        wrangle_push_store "$vsa_line"
        wrangle_push_bundle "$vsa_line"
    done
    rm -f "$tmp_vsa" "$vsa_line"
}

# Ensure a DRAFT release exists for $1, creating one if absent. A draft so every
# asset attaches before publish — GitHub immutable releases forbid post-publish
# asset changes (#407). Race-safe: a peer build-type job sharing the tag can win
# the create, so re-check existence and fail closed only if still absent.
wrangle_ensure_release() {
    local ref="$1" create_err
    gh release view "$ref" >/dev/null 2>&1 && return 0
    if ! create_err="$(gh release create "$ref" --draft --generate-notes --title "$ref" 2>&1)" \
        && ! gh release view "$ref" >/dev/null 2>&1; then
        printf 'wrangle: failed to create GitHub release for %s: %s\n' "$ref" "$create_err" >&2
        return 1
    fi
}

# Publish the tag's release: flip the ensure_release draft to published. The LAST
# asset/body mutation in an attach flow, so an immutable release freezes only
# once every asset is attached (#407). Tolerant of an already-published release
# (a peer build-type publish won the flip): re-check visibility and succeed.
wrangle_publish_release() {
    local ref="$1"
    gh release edit "$ref" --draft=false >/dev/null 2>&1 && return 0
    [[ "$(gh release view "$ref" --json isDraft -q .isDraft 2>/dev/null)" == "false" ]] && return 0
    printf 'wrangle: failed to publish release for %s\n' "$ref" >&2
    return 1
}

# Upload the checksums manifest $2 to release $1. go keeps goreleaser's
# checksums.txt; rustbin publishes it as CHECKSUMS_ASSET_NAME so several builds
# on one tag each keep theirs.
wrangle_upload_checksums() {
    local ref="$1" checksums="$2" staged
    if [[ "${BUILD_TYPE:-}" != "rustbin" ]]; then
        gh release upload "$ref" "$checksums" --clobber
        return
    fi
    if [[ ! "${CHECKSUMS_ASSET_NAME:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        printf 'wrangle: invalid checksums asset name: %s\n' "${CHECKSUMS_ASSET_NAME:-<empty>}" >&2
        return 1
    fi
    staged="$(mktemp -d "${RUNNER_TEMP:-/tmp}/checksums.XXXXXX")/$CHECKSUMS_ASSET_NAME"
    cp "$checksums" "$staged" || return 1
    gh release upload "$ref" "$staged" --clobber
}

# Attach the rationalized asset set to the current tag's GitHub release, creating
# a draft for the tag if none exists and publishing it once every asset is
# attached. Per subject: the <artifact> dist file and its <artifact>.intoto.jsonl
# bundle (flat); once per build: a <type>-metadata-<sn>.zip of the metadata dir
# (sbom + scan/ + bundles). The dist is attached alongside its bundle so no
# bundle is orphaned without its artifact. For go, wrangle owns the publish: it
# also attaches checksums.txt (goreleaser built but published nothing). Enumerate
# via a temp file, not a process substitution, so a find that dies mid-traversal
# fails closed.
wrangle_attach_release() {
    local ref="$GITHUB_REF_NAME"
    wrangle_ensure_release "$ref" || return 1
    local listing bundle base dist rc=0
    listing="$(mktemp "${RUNNER_TEMP:-/tmp}/bundles.XXXXXX")"
    if ! find "$BUNDLE_OUT" -type f -name '*.intoto.jsonl' -print0 | sort -z > "$listing"; then
        rm -f "$listing"
        printf 'wrangle: failed to enumerate bundles under %s\n' "$BUNDLE_OUT" >&2
        return 1
    fi
    # Fail closed before any upload if two bundles share a basename: assets attach
    # by basename, so a collision would clobber or cross-wire a release asset.
    local dup
    dup="$(tr '\0' '\n' < "$listing" | sed 's#.*/##' | sort | uniq -d | head -n1)"
    if [[ -n "$dup" ]]; then
        rm -f "$listing"
        printf 'wrangle: duplicate release-asset basename %s — refusing to clobber\n' "$dup" >&2
        return 1
    fi
    while IFS= read -r -d '' bundle; do
        gh release upload "$ref" "$bundle" --clobber
        # Attach the dist sibling alongside its bundle so no bundle is orphaned.
        base="${bundle##*/}"
        dist="${DIST_DIR:-dist}/${base%.intoto.jsonl}"
        if [[ -f "$dist" ]]; then
            gh release upload "$ref" "$dist" --clobber
        else
            printf 'wrangle: dist file %s for bundle %s not found\n' "$dist" "$bundle" >&2
            rc=1
            break
        fi
    done < "$listing"
    rm -f "$listing"
    [[ "$rc" -ne 0 ]] && return "$rc"
    # go, rustbin: the attested-artifact set includes checksums.txt — it's not a
    # VSA subject (it's the manifest the subjects derive from), so it has no
    # bundle of its own. wrangle owns the publish, so attach it too. Fail closed
    # if it's missing.
    if [[ "${BUILD_TYPE:-}" == "go" || "${BUILD_TYPE:-}" == "rustbin" ]]; then
        local checksums="${DIST_DIR:-dist}/checksums.txt"
        if [[ -f "$checksums" ]]; then
            wrangle_upload_checksums "$ref" "$checksums" || return 1
        else
            printf 'wrangle: %s checksums.txt (%s) not found\n' "$BUILD_TYPE" "$checksums" >&2
            return 1
        fi
    fi
    wrangle_attach_metadata_zip "$ref" || return 1
    wrangle_publish_release "$ref"
}

# Zip the metadata dir (sbom + scan/ + bundles) and attach it once per build as
# <type>-metadata-<sn>.zip. The SBOM rides inside this zip, not as a flat asset.
wrangle_attach_metadata_zip() {
    local ref="$1" zip rc=0
    zip="${RUNNER_TEMP:-/tmp}/$METADATA_ZIP_NAME"
    rm -f "$zip"
    # Capture each step's rc explicitly: this runs on the left of `||`, so set -e
    # is disabled throughout the body — a swallowed zip-build or upload failure
    # would let the caller flip the draft to published with an incomplete release.
    ( cd "$METADATA_ROOT" && zip -r -q "$zip" . ) || rc=1
    [[ "$rc" -eq 0 ]] && { gh release upload "$ref" "$zip" --clobber || rc=1; }
    rm -f "$zip"
    return "$rc"
}

# The marker appended to an unattested release body, and a substring unique to
# it used as the idempotency key (a generic alert line would false-match adopter
# notes and suppress the marker).
WRANGLE_UNATTESTED_MARKER='> [!WARNING]
> Unattested build (attest-and-verify: disabled) — no SLSA provenance or VSA. See https://github.com/TomHennen/wrangle/issues/600.'
WRANGLE_UNATTESTED_MARKER_KEY='Unattested build (attest-and-verify: disabled)'

# Append the unattested marker to the release body, preserving adopter-authored
# or generated notes. Idempotent: a re-run that finds the marker already present
# leaves the body untouched.
wrangle_mark_release_unattested() {
    local ref="$1" body
    body="$(gh release view "$ref" --json body -q .body)" || return 1
    case "$body" in
        *"$WRANGLE_UNATTESTED_MARKER_KEY"*) return 0 ;;
    esac
    [[ -n "$body" ]] && body+=$'\n\n'
    body+="$WRANGLE_UNATTESTED_MARKER"
    gh release edit "$ref" --notes "$body"
}

# Unattested publish (attest-and-verify: disabled): there are no bundles or VSAs, so
# attach every dist file (go: the archives + checksums.txt) and the metadata zip
# (sbom + scan/, no bundles). Same draft -> attach -> publish flow as the attested
# attach; only the per-subject bundle pairing is dropped. Mark the draft body
# unattested (before the publish flip, so the edit lands while still mutable) so a
# reader knows it carries no provenance.
wrangle_attach_unattested() {
    local ref="$GITHUB_REF_NAME"
    wrangle_ensure_release "$ref" || return 1
    wrangle_mark_release_unattested "$ref" || return 1
    local dist_dir="${DIST_DIR:-dist}" checksums="${DIST_DIR:-dist}/checksums.txt" dist
    # Reuse the attest/verify subject resolvers (lib/resolve_subjects.sh): a
    # checksums manifest names exactly the released artifacts — excluding any
    # build-tool bookkeeping dropped into dist/ (e.g. goreleaser's config.yaml) —
    # and add the manifest itself; without one (npm/python) every regular dist
    # file is an artifact.
    local -a WRANGLE_RESOLVED=()
    if [[ -f "$checksums" ]]; then
        wrangle_resolve_checksums "$checksums" || return 1
        [[ "${BUILD_TYPE:-}" == "rustbin" ]] || WRANGLE_RESOLVED+=("$checksums")
    else
        wrangle_resolve_glob "$dist_dir/"'*' || return 1
    fi
    # Fail closed: nothing to publish means the build produced no artifacts.
    if [[ "${#WRANGLE_RESOLVED[@]}" -eq 0 ]]; then
        printf 'wrangle: no dist files to publish under %s\n' "$dist_dir" >&2
        return 1
    fi
    for dist in "${WRANGLE_RESOLVED[@]}"; do
        if [[ ! -f "$dist" ]]; then
            printf 'wrangle: artifact %s listed but not found\n' "$dist" >&2
            return 1
        fi
        gh release upload "$ref" "$dist" --clobber || return 1
    done
    if [[ "${BUILD_TYPE:-}" == "rustbin" && -f "$checksums" ]]; then
        wrangle_upload_checksums "$ref" "$checksums" || return 1
    fi
    wrangle_attach_metadata_zip "$ref" || return 1
    wrangle_publish_release "$ref"
}

main() {
    case "${1:-}" in
        run)               wrangle_run ;;
        attach)            wrangle_attach_release ;;
        attach-unattested) wrangle_attach_unattested ;;
        *) printf 'Usage: %s {run|attach|attach-unattested}\n' "${0##*/}" >&2; return 2 ;;
    esac
}

# Run on direct execution; sourcing (the unit tests) exposes the helpers only.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
