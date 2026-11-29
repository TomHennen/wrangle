#!/usr/bin/env bats

# Tests for the verify-vsa composite action. Three flavors:
#
#   - Behavioral: run verify_vsa.sh with a transparent toolbox docker stub that
#     execs an `ampel` shim recording its argv. A shim is required because a real
#     `ampel verify` needs Sigstore (Fulcio/Rekor) plus a real keyless VSA for
#     the exact file digest — that lives in test/consumer/verify_consumer_vsa.bats
#     (real fixtures, real ampel) and the verify-vsa-action e2e job in
#     .github/workflows/test.yml.
#   - Structural: fingerprints on action.yml so a drive-by edit can't
#     silently drop the env passthrough, the pinned download step, or the
#     script delegation.
#   - Contract: divergence-fail guard tying this consumer to its producer
#     (the bundle artifact-name convention in actions/verify).

load "../../test/lib/bats_helpers"

setup() {
    ACTION_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    ACTION="$ACTION_DIR/action.yml"
    SCRIPT="$ACTION_DIR/verify_vsa.sh"
    TMP="$(mktemp -d)"
    AMPEL_LOG="$TMP/ampel_calls.log"
    VSAS="$TMP/vsas"
    mkdir -p "$VSAS"

    mkdir -p "$TMP/bin"
    cat > "$TMP/bin/ampel" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$AMPEL_LOG"
exit "\${AMPEL_SHIM_EXIT:-0}"
EOF
    chmod +x "$TMP/bin/ampel"
    # ampel runs in the toolbox image: the transparent docker stub execs the
    # in-container command on the host, so the shim above records ampel's argv.
    export TEST_DIR="$TMP"
    wrangle_stub_toolbox_transparent "$TMP/bin"
}

teardown() { rm -rf "$TMP"; }

# The bundle only has to exist for the dispatch tests — the shim never reads
# it; verdict/identity/resourceUri logic runs against real VSAs in the e2e
# suites. One per-artifact bundle per build, namespaced subdir (the
# download-artifact no-merge layout).
make_bundle() {
    local sub="${1:-go-bundle-_}"
    mkdir -p "$VSAS/$sub"
    printf '{"dsseEnvelope":{"payload":""}}\n' > "$VSAS/$sub/app-1.0.0.tgz.intoto.jsonl"
}

# --- input validation ---

@test "behavior: fails without ARTIFACT_PATH" {
    ARTIFACT_PATH="" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"ARTIFACT_PATH is required"* ]]
}

@test "behavior: fails on nonexistent path" {
    ARTIFACT_PATH="$TMP/missing" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"no such file or directory"* ]]
}

@test "behavior: fails without RESOURCE_URI" {
    touch "$TMP/a.tgz"
    ARTIFACT_PATH="$TMP/a.tgz" RESOURCE_URI="" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"RESOURCE_URI is required"* ]]
}

# --- resource-uri-prefix: one resourceUri per file ---

@test "behavior: a release URL prefix is completed with each file's own name" {
    mkdir "$TMP/dist"
    touch "$TMP/dist/rg-1.0.0-x86_64-unknown-linux-gnu.tar.gz" "$TMP/dist/rg-1.0.0-aarch64-apple-darwin.tar.gz"
    make_bundle
    ARTIFACT_PATH="$TMP/dist" REPO="owner/repo" VSA_DIR="$VSAS" \
        RESOURCE_URI_PREFIX="https://github.com/owner/repo/releases/download/v1.0.0" run "$SCRIPT"
    [[ "$status" -eq 0 ]]
    [[ "$(wc -l < "$AMPEL_LOG")" -eq 2 ]]
    grep -- "--subject $TMP/dist/rg-1.0.0-x86_64-unknown-linux-gnu.tar.gz " "$AMPEL_LOG" \
        | grep -q -- "--context expectedResourceUri:https://github.com/owner/repo/releases/download/v1.0.0/rg-1.0.0-x86_64-unknown-linux-gnu.tar.gz$"
    grep -- "--subject $TMP/dist/rg-1.0.0-aarch64-apple-darwin.tar.gz " "$AMPEL_LOG" \
        | grep -q -- "--context expectedResourceUri:https://github.com/owner/repo/releases/download/v1.0.0/rg-1.0.0-aarch64-apple-darwin.tar.gz$"
}

@test "behavior: a release URL prefix and a resource URI together are rejected" {
    touch "$TMP/a.tgz"
    make_bundle
    ARTIFACT_PATH="$TMP/a.tgz" REPO="owner/repo" VSA_DIR="$VSAS" RESOURCE_URI="pkg:npm/a@1" \
        RESOURCE_URI_PREFIX="https://github.com/owner/repo/releases/download/v1" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"not both"* ]]
    [[ ! -f "$AMPEL_LOG" ]]
}

@test "behavior: a release URL prefix that could smuggle a context pair or a second path is rejected" {
    touch "$TMP/a.tgz"
    make_bundle
    for prefix in \
        "https://github.com/o/r/releases/download/v1,sourceRepo:https://github.com/attacker/evil" \
        "https://github.com/o/r/releases/download/v1/" \
        "http://github.com/o/r/releases/download/v1"; do
        ARTIFACT_PATH="$TMP/a.tgz" REPO="owner/repo" VSA_DIR="$VSAS" RESOURCE_URI_PREFIX="$prefix" run "$SCRIPT"
        [[ "$status" -eq 2 ]]
        [[ "$output" == *"RESOURCE_URI_PREFIX must be"* ]]
    done
    [[ ! -f "$AMPEL_LOG" ]]
}

@test "behavior: a file whose name cannot end a release URL is rejected, not percent-guessed" {
    touch "$TMP/b file.tar.gz"
    make_bundle
    ARTIFACT_PATH="$TMP/b file.tar.gz" REPO="owner/repo" VSA_DIR="$VSAS" \
        RESOURCE_URI_PREFIX="https://github.com/owner/repo/releases/download/v1" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"cannot complete a release URL"* ]]
    [[ ! -f "$AMPEL_LOG" ]]
}

@test "behavior: rejects malformed REPO" {
    touch "$TMP/a.tgz"
    ARTIFACT_PATH="$TMP/a.tgz" RESOURCE_URI="pkg:npm/a@1" REPO="not-a-repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"REPO must be <owner>/<repo>"* ]]
}

@test "behavior: rejects a RESOURCE_URI carrying an injected context pair (fail-closed)" {
    touch "$TMP/a.tgz"
    make_bundle
    # A comma would let a second --context pair ride in and override the
    # sourceRepo binding; reject before any ampel call.
    ARTIFACT_PATH="$TMP/a.tgz" VSA_DIR="$VSAS" REPO="owner/repo" \
        RESOURCE_URI="pkg:npm/a@1,sourceRepo:https://github.com/attacker/evil" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"RESOURCE_URI has disallowed characters"* ]]
    [[ ! -f "$AMPEL_LOG" ]]
}

@test "behavior: rejects missing VSA_DIR" {
    touch "$TMP/a.tgz"
    ARTIFACT_PATH="$TMP/a.tgz" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$TMP/nope" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"VSA_DIR is not a directory"* ]]
}

@test "behavior: refuses an empty directory" {
    mkdir "$TMP/empty"
    make_bundle
    ARTIFACT_PATH="$TMP/empty" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"refusing to pass an empty set"* ]]
}

@test "behavior: fails closed when no bundle was downloaded" {
    # An empty VSA_DIR means the bundle download produced nothing; refuse to
    # publish rather than verify against an empty attestation set.
    touch "$TMP/a.tgz"
    ARTIFACT_PATH="$TMP/a.tgz" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"no VSA bundle found"* ]]
    [[ ! -f "$AMPEL_LOG" ]]
}

@test "behavior: enumeration failure fails closed, not silent-subset" {
    mkdir "$TMP/dist"
    touch "$TMP/dist/a.tgz"
    make_bundle
    # A find that emits some entries and then dies (unreadable subdir,
    # I/O error) must fail the run, not verify the readable subset.
    cat > "$TMP/bin/find" <<EOF
#!/usr/bin/env bash
printf 'partial\0'
exit 1
EOF
    chmod +x "$TMP/bin/find"
    ARTIFACT_PATH="$TMP/dist" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 2 ]]
    [[ "$output" == *"failed to enumerate"* ]]
    [[ ! -f "$AMPEL_LOG" ]]
}

# --- verification dispatch ---

@test "behavior: verifies via the consumer policy, binding subject, repo, and resource URI" {
    touch "$TMP/a.tgz"
    make_bundle
    ARTIFACT_PATH="$TMP/a.tgz" RESOURCE_URI="pkg:npm/a@1.0.0" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 0 ]]
    [[ "$(wc -l < "$AMPEL_LOG")" -eq 1 ]]
    grep -q -- "verify --subject $TMP/a.tgz" "$AMPEL_LOG"
    # The whole bundle is passed via the jsonl: collector (not --attestation,
    # which can't parse a multi-line bundle); ampel self-selects the VSA.
    grep -q -- "--collector jsonl:" "$AMPEL_LOG"
    ! grep -q -- "--attestation " "$AMPEL_LOG"
    grep -q -- "--context sourceRepo:https://github.com/owner/repo" "$AMPEL_LOG"
    grep -q -- "--context expectedResourceUri:pkg:npm/a@1.0.0" "$AMPEL_LOG"
    grep -q -- "wrangle-vsa-consumer-v1.hjson" "$AMPEL_LOG"
    [[ "$output" == *"1 file(s) verified against PASSED VSAs"* ]]
}

# WRANGLE_VSA_NON_STRICT=1 is wrangle's own dogfood switch: it selects the
# ref-relaxed consumer policy. Hermetic here (shim records the --policy path);
# the real admit/reject behavior is exercised in test/consumer with real ampel.
@test "behavior: WRANGLE_VSA_NON_STRICT=1 selects the non-strict consumer policy" {
    touch "$TMP/a.tgz"
    make_bundle
    WRANGLE_VSA_NON_STRICT=1 \
        ARTIFACT_PATH="$TMP/a.tgz" RESOURCE_URI="pkg:npm/a@1.0.0" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 0 ]]
    grep -q -- "wrangle-vsa-consumer-nonstrict-v1.hjson" "$AMPEL_LOG"
}

@test "behavior: fails closed when ampel rejects the VSA" {
    touch "$TMP/a.tgz"
    make_bundle
    AMPEL_SHIM_EXIT=1 ARTIFACT_PATH="$TMP/a.tgz" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$VSAS" \
        run "$SCRIPT"
    [[ "$status" -eq 1 ]]
    [[ "$output" == *"ampel rejected"* ]]
}

@test "behavior: concatenates every per-build bundle so any subject resolves" {
    # A multi-build run downloads several namespaced bundles; verify_vsa.sh
    # combines them into one JSONL ampel reads. Two builds, two files — both
    # verify against the combined bundle.
    touch "$TMP/a.tgz" "$TMP/b.whl"
    make_bundle "go-bundle-_"
    make_bundle "python-bundle-pkg"
    mkdir "$TMP/dist"; mv "$TMP/a.tgz" "$TMP/b.whl" "$TMP/dist/"
    ARTIFACT_PATH="$TMP/dist" RESOURCE_URI="pkg:generic/a@1" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 0 ]]
    [[ "$(wc -l < "$AMPEL_LOG")" -eq 2 ]]
    [[ "$output" == *"2 file(s) verified"* ]]
}

@test "behavior: verifies every file under a directory recursively, spaces included" {
    mkdir -p "$TMP/dist/nested"
    touch "$TMP/dist/a.whl" "$TMP/dist/b file.tar.gz" "$TMP/dist/nested/c.txt"
    make_bundle
    ARTIFACT_PATH="$TMP/dist" RESOURCE_URI="pkg:generic/a@1" REPO="owner/repo" VSA_DIR="$VSAS" run "$SCRIPT"
    [[ "$status" -eq 0 ]]
    [[ "$(wc -l < "$AMPEL_LOG")" -eq 3 ]]
    grep -q "b file.tar.gz" "$AMPEL_LOG"
    [[ "$output" == *"3 file(s) verified"* ]]
}

@test "behavior: stops at the first failing file" {
    mkdir "$TMP/dist"
    touch "$TMP/dist/a.tgz" "$TMP/dist/b.tgz"
    make_bundle
    AMPEL_SHIM_EXIT=1 ARTIFACT_PATH="$TMP/dist" RESOURCE_URI="pkg:npm/a@1" REPO="owner/repo" VSA_DIR="$VSAS" \
        run "$SCRIPT"
    [[ "$status" -eq 1 ]]
    [[ "$(wc -l < "$AMPEL_LOG")" -eq 1 ]]
}

# --- contract (divergence-fail guards across producer/consumer files) ---

@test "contract: every build workflow uploads the bundle under the name this action resolves" {
    # The verify job folds each build's <artifact>.intoto.jsonl bundles into
    # the unified <type>-metadata-<shortname> artifact; this action downloads
    # *-metadata* and concatenates every <artifact>.intoto.jsonl found. A
    # producer-side rename must fail here before it strands every adopter
    # publish job (#469).
    PRODUCER="$ACTION_DIR/../verify/action.yml"
    grep -q 'name: ${{ inputs.artifact-name }}' "$PRODUCER"
    grep -q 'pattern: "\*-metadata\*"' "$ACTION"
    grep -q '.intoto.jsonl' "$SCRIPT"
    # verify_release owns the producer wiring: it computes the metadata name and
    # passes it to verify as artifact-name; the build workflows just call it.
    RELEASE="$ACTION_DIR/../verify_release/action.yml"
    grep -q 'artifact-name: ${{ steps.names.outputs.metadata }}' "$RELEASE"
    WF_DIR="$ACTION_DIR/../../.github/workflows"
    for type in npm python go crate rustbin container; do
        grep -q '[$]/actions/verify_release' "$WF_DIR/build_and_publish_$type.yml"
    done
}

@test "contract: each build workflow threads the resource-uri this action expects into verify_release" {
    # Each build type binds a resourceUri into its VSA via verify_release's
    # context input; a renamed or dropped binding strands the adopter publish
    # job. The shape differs by delivery model, so assert what each type does:
    #   - npm/python (file delivery): export a workflow-level resource-uri
    #     output README/examples pipe into this action, threaded into context.
    #     Match the workflow_call output (value references the build job),
    #     not the job-composition line sharing the `resource-uri:` key.
    #   - go (file delivery): no workflow output; the module purl is computed
    #     inline into context.
    #   - container (OCI): no workflow output; the image ref (imagename@digest)
    #     is the resourceUri, and the subject digest is the cryptographic bind.
    WF_DIR="$ACTION_DIR/../../.github/workflows"
    for type in npm python crate; do
        grep -q 'value: ${{ jobs.build.outputs.resource-uri }}' "$WF_DIR/build_and_publish_$type.yml"
        grep -q 'vsa.resourceUri:${{ needs.build.outputs.resource-uri }}' "$WF_DIR/build_and_publish_$type.yml"
    done
    #   - rustbin (file delivery, one URI per archive): export the release URL
    #     prefix this action completes per file; verify_release fills the same
    #     prefix per archive.
    grep -q 'value: ${{ jobs.prep.outputs.resource-uri-prefix }}' "$WF_DIR/build_and_publish_rustbin.yml"
    grep -q 'resource-uri-prefix: ${{ needs.prep.outputs.resource-uri-prefix }}$' "$WF_DIR/build_and_publish_rustbin.yml"
    grep -q 'RESOURCE_URI_PREFIX: ${{ inputs.resource-uri-prefix }}' "$ACTION"
    grep -q 'vsa.resourceUri:pkg:golang/' "$WF_DIR/build_and_publish_go.yml"
    grep -q 'vsa.resourceUri:${{ needs.build.outputs.imagename }}@${{ needs.build.outputs.digest }}' "$WF_DIR/build_and_publish_container.yml"
}

# --- structural ---

@test "structure: action.yml threads inputs through env, not interpolation" {
    grep -q 'ARTIFACT_PATH: ${{ inputs.path }}' "$ACTION"
    grep -q 'RESOURCE_URI: ${{ inputs.resource-uri }}' "$ACTION"
    grep -q 'REPO: ${{ inputs.repo }}' "$ACTION"
    # gh needs a token for the toolbox-image VSA gate.
    grep -q 'GH_TOKEN: ${{ inputs.github-token }}' "$ACTION"
}

@test "structure: ampel runs in the toolbox container and the bundle downloads via a pinned step" {
    # No in-job Go install: ampel runs inside the curated attest-toolbox image
    # via lib/toolbox_run.sh, so the action needs neither setup-go nor go install.
    ! grep -Eq 'uses: actions/setup-go@' "$ACTION"
    ! grep -q 'go install' "$ACTION"
    grep -q 'toolbox_run.sh' "$SCRIPT"
    grep -Eq 'uses: actions/download-artifact@[0-9a-f]{40}' "$ACTION"
    grep -q 'pattern: "\*-metadata\*"' "$ACTION"
}

@test "structure: the download glob matches root (suffix-less) and namespaced metadata, not premeta transients" {
    # Mirror the action's pattern: a root build's artifact is <type>-metadata
    # (no -<shortname>), which the old "*-metadata-*" missed → root adopters
    # downloaded zero bundles and verify-vsa failed closed (#469). The
    # '-premeta'/'-premeta-' transients must still not match.
    # Bash case-glob mirrors the download-artifact pattern "*-metadata*";
    # collect the verdicts and assert, so no early `return` confuses linters.
    matched="" missed=""
    # Root (suffix-less) and namespaced, all four build types.
    for name in go-metadata go-metadata-cmd_foo container-metadata container-metadata-svc \
                python-metadata python-metadata-pkg npm-metadata npm-metadata-pkg; do
        case "$name" in *-metadata*) matched="$matched $name" ;; esac
    done
    # Transients and the dist/scan siblings must never match, all four types.
    for name in internal-go-premeta internal-go-premeta-cmd_foo internal-container-premeta internal-container-premeta-svc \
                internal-python-premeta internal-python-premeta-pkg internal-npm-premeta \
                go-dist internal-go-scan container-dist internal-container-scan; do
        case "$name" in *-metadata*) missed="$missed $name" ;; esac
    done
    [[ "$matched" == " go-metadata go-metadata-cmd_foo container-metadata container-metadata-svc python-metadata python-metadata-pkg npm-metadata npm-metadata-pkg" ]]
    [[ -z "$missed" ]]
}

@test "structure: action.yml delegates to verify_vsa.sh" {
    grep -q 'verify_vsa.sh' "$ACTION"
}

@test "structure: action.yml validates inputs before the bundle download" {
    first_run="$(grep -o 'run: .*\.sh"' "$ACTION" | head -1)"
    [[ "$first_run" == *validate_inputs.sh* ]]
}
