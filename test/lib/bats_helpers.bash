# test/lib/bats_helpers.bash — shared bats helpers, pulled in with `load`.
# A sourced helper library: no shebang (it's loaded into a bats test, never
# executed on its own), so it carries no script preamble. Not a *.bats file, so
# the suite's glob doesn't run it as a test.

# in_ci: true under CI (CI/GITHUB_ACTIONS set). The single definition of
# "are we in CI" for test helpers — skip policy and preflight probes must
# agree on it.
in_ci() {
    [[ -n "${CI:-}${GITHUB_ACTIONS:-}" ]]
}

# skip_or_fail <reason>: under CI the real binary + network are present, so a
# skip means the test silently degraded — fail instead. Locally skip, so
# sandboxed dev isn't blocked.
skip_or_fail() {
    if in_ci; then
        printf 'FATAL: %s (skip not allowed in CI)\n' "$1" >&2
        exit 1
    fi
    skip "$1"
}

# need_cargo: the Rust tests run real cargo against dependency-free fixtures (no network).
need_cargo() {
    command -v cargo >/dev/null 2>&1 || skip_or_fail "cargo not on PATH"
}

# wrangle_crate_fixture <dir> [name]: a committed, dependency-free library crate
# with a build.rs and no Cargo.lock.
wrangle_crate_fixture() {
    local dir="$1" name="${2:-wr-fixture}"
    mkdir -p "$dir/src"
    cat > "$dir/Cargo.toml" <<TOML
[package]
name = "$name"
version = "0.1.0"
edition = "2021"
description = "wrangle test fixture"
license = "MIT"
build = "build.rs"
TOML
    printf 'fn main() {\n    println!("cargo:rerun-if-changed=build.rs");\n}\n' > "$dir/build.rs"
    printf 'pub fn answer() -> u32 {\n    42\n}\n' > "$dir/src/lib.rs"
    printf 'target/\n' > "$dir/.gitignore"
    git -C "$dir" init -q
    git -C "$dir" add -A
    git -C "$dir" -c user.email=test@example.com -c user.name=test commit -qm init
}

# A digest-pinned curated toolbox image used across the signer tests.
WRANGLE_TEST_TOOLBOX_IMAGE="ghcr.io/tomhennen/wrangle/attest-toolbox@sha256:0000000000000000000000000000000000000000000000000000000000000000"

# wrangle_stub_toolbox_transparent [dir]: make the always-containerized signer
# path transparent for orchestration tests — the token grant is present, the VSA
# gate passes, the mint succeeds, and `docker run … -- <image> <tool> <args>`
# execs `<tool> <args>` on the host (host==container paths), so a test's in-PATH
# tool stub runs and its arg/IO assertions hold. Tests that inspect the docker
# argv or exercise fail-closed paths install their own recording docker stub +
# catalog, which override this.
wrangle_stub_toolbox_transparent() {
    local dir="${1:-$TEST_DIR}"
    cat > "$dir/docker" <<'EOF'
#!/bin/bash
# Exec the in-container command: everything after `-- <image>`.
args=("$@")
i=0
while [[ $i -lt ${#args[@]} && "${args[$i]}" != "--" ]]; do i=$((i + 1)); done
exec "${args[@]:$((i + 2))}"
EOF
    cat > "$dir/gh" <<EOF
#!/bin/bash
cat <<JSON
[{"verificationResult":{"statement":{"predicate":{"verificationResult":"PASSED","resourceUri":"$WRANGLE_TEST_TOOLBOX_IMAGE","verifiedLevels":["SLSA_BUILD_LEVEL_3"]}}}}]
JSON
EOF
    cat > "$dir/curl" <<'EOF'
#!/bin/bash
printf '{"value":"MINTED-SIGSTORE-JWT"}\n'
EOF
    chmod +x "$dir/docker" "$dir/gh" "$dir/curl"
    cat > "$dir/catalog.json" <<EOF
{"tools":{"attest-toolbox":{"kind":"attest","image":"$WRANGLE_TEST_TOOLBOX_IMAGE","network":"egress","token":"sigstore"}}}
EOF
    export PATH="$dir:$PATH"
    export WRANGLE_CATALOG="$dir/catalog.json"
    export ACTIONS_ID_TOKEN_REQUEST_URL="https://oidc.example/token"
    export ACTIONS_ID_TOKEN_REQUEST_TOKEN="request-bearer-secret"
    export GITHUB_TOKEN="${GITHUB_TOKEN:-registry-token}"
}

# wrangle_stub_attest_assemble [dir]: a stand-in for `wrangle-attest assemble` on
# PATH, recording its argv in <dir>/assemble-args and emitting the bundles and
# signed lines the real engine would. The real engine cannot run here: assemble
# requires --sign, whose keyless flow needs OIDC/network (its own behavior is
# covered by go test ./wrangle-attest/). Each emitted line is a DSSE envelope
# binding the subject's sha256, so a test can assert which subject a bundle line
# carries.
wrangle_stub_attest_assemble() {
    local dir="${1:-$TEST_DIR}"
    cat > "$dir/wrangle-attest" <<EOF
#!/bin/bash
set -euo pipefail
printf '%s\n' "\$@" > "$dir/assemble-args"
EOF
    cat >> "$dir/wrangle-attest" <<'EOF'
[[ "$1" == "assemble" ]] || exit 2
subjects=""; provenance=""; referrers=""; bundle_dir=""; stmts=""
for a in "$@"; do case "$a" in
    --subjects-file=*)  subjects="${a#*=}" ;;
    --provenance=*)           provenance="${a#*=}" ;;
    --provenance-referrers=*) referrers="${a#*=}" ;;
    --bundle-dir=*)     bundle_dir="${a#*=}" ;;
    --statements-out=*) stmts="${a#*=}" ;;
esac; done
if [[ -n "$referrers" ]]; then
    provenance="$referrers.provenance"
    jq -ce 'select((.dsseEnvelope.payload | @base64d | fromjson | .predicateType) == "https://slsa.dev/provenance/v1")' \
        "$referrers" > "$provenance"
    [[ -s "$provenance" ]] || { printf 'stub: no SLSA provenance referrer\n' >&2; exit 2; }
fi
mkdir -p "$bundle_dir"
: > "$stmts"
while IFS= read -r subject; do
    [[ -z "$subject" ]] && continue
    if [[ "$subject" == sha256:* ]]; then
        digest="${subject#sha256:}"
    else
        digest="$(sha256sum "$subject" | cut -d' ' -f1)"
    fi
    name="${subject##*/}"
    bundle="$bundle_dir/${name//:/-}.intoto.jsonl"
    [[ -e "$bundle" ]] && { printf 'stub: duplicate bundle basename\n' >&2; exit 2; }
    payload="$(printf '{"predicateType":"https://spdx.dev/Document","subject":[{"digest":{"sha256":"%s"}}]}' "$digest" | base64 | tr -d '\n')"
    line="$(printf '{"dsseEnvelope":{"payload":"%s"}}' "$payload")"
    cat "$provenance" > "$bundle"
    printf '%s\n' "$line" >> "$bundle"
    printf '%s\n' "$line" >> "$stmts"
done < "$subjects"
EOF
    chmod +x "$dir/wrangle-attest"
}
