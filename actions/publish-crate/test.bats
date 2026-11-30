#!/usr/bin/env bats

# actions/publish-crate: the upload of the verified .crate and the index
# checks around it, against a file:// sparse index and a local HTTP endpoint.

load "../../test/lib/bats_helpers"

setup() {
    ACTION_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    REPO_ROOT="$(cd "$ACTION_DIR/../.." && pwd)"
    ACTION="$ACTION_DIR/action.yml"
    SCRIPT="$ACTION_DIR/publish_crate.sh"
    export RUNNER_TEMP="$BATS_TEST_TMPDIR/runner_temp"
    export DIST_DIR="$RUNNER_TEMP/dist"
    mkdir -p "$DIST_DIR"
    export RESOURCE_URI="pkg:cargo/wr-fixture@0.1.0"
    export DRY_RUN="false"
    export WRANGLE_INDEX_ATTEMPTS=1 WRANGLE_INDEX_DELAY=0
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
    : > "$GITHUB_OUTPUT"
    CRATE="$DIST_DIR/wr-fixture-0.1.0.crate"
    REGISTRY="$BATS_TEST_TMPDIR/registry"
}

teardown() {
    [[ -z "${REGISTRY_PID:-}" ]] || kill "$REGISTRY_PID" 2>/dev/null || true
}

# make_crate [<readme line>]: a .crate laid out as cargo package writes one,
# "built and verified" into DIST_DIR.
make_crate() {
    local src="$BATS_TEST_TMPDIR/src/wr-fixture-0.1.0"
    mkdir -p "$src/src"
    printf '[package]\nedition = "2021"\nname = "wr-fixture"\nversion = "0.1.0"\n%s\n\n[lib]\nname = "wr_fixture"\nreadme = "not-the-package-key"\n' \
        "${1-readme = \"README.md\"}" > "$src/Cargo.toml"
    printf '# wr-fixture\n\nQuotes " and a snowman \xe2\x98\x83.\n' > "$src/README.md"
    : > "$src/src/lib.rs"
    tar -czf "$CRATE" -C "$BATS_TEST_TMPDIR/src" wr-fixture-0.1.0
    DIGEST="$(sha256sum "$CRATE" | cut -d' ' -f1)"
}

write_index() {
    mkdir -p "$BATS_TEST_TMPDIR/index/wr/-f"
    printf '{"name":"wr-fixture","vers":"0.0.9","cksum":"%064d"}\n{"name":"wr-fixture","vers":"0.1.0","cksum":"%s"}\n' 0 "$1" \
        > "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    export WRANGLE_CRATES_INDEX="file://$BATS_TEST_TMPDIR/index"
}

# start_registry <status> <response body>: stands in for crates.io's publish
# endpoint, which no local binary provides. It splits the request body the way
# the registry API frames it and saves the parts under $REGISTRY.
start_registry() {
    command -v python3 >/dev/null 2>&1 || skip_or_fail "python3 not on PATH"
    rm -rf "$REGISTRY"
    mkdir -p "$REGISTRY"
    cat > "$BATS_TEST_TMPDIR/registry.py" <<'PY'
import http.server, struct, sys

out, status, response = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_PUT(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        (json_len,) = struct.unpack("<I", data[:4])
        (crate_len,) = struct.unpack("<I", data[4 + json_len:8 + json_len])
        crate = data[8 + json_len:]
        assert len(crate) == crate_len
        open(out + "/json", "wb").write(data[4:4 + json_len])
        open(out + "/crate", "wb").write(crate)
        open(out + "/request", "w").write(f"{self.command} {self.path}\n{self.headers}")
        self.send_response(status)
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(out + "/port", "w").write(str(server.server_port))
server.serve_forever()
PY
    [[ -z "${REGISTRY_PID:-}" ]] || kill "$REGISTRY_PID"
    python3 -I "$BATS_TEST_TMPDIR/registry.py" "$REGISTRY" "$1" "$2" 3>&- &
    REGISTRY_PID=$!
    local i
    for (( i = 0; i < 50; i++ )); do
        [[ -s "$REGISTRY/port" ]] && break
        sleep 0.1
    done
    WRANGLE_CRATES_API="http://127.0.0.1:$(cat "$REGISTRY/port")"
    export WRANGLE_CRATES_API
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

@test "publish-crate: a dry-run value other than true|false fails instead of publishing" {
    DRY_RUN="True" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
    DRY_RUN="" run "$SCRIPT" validate
    [ "$status" -ne 0 ]
}

# --- already published ---

@test "publish-crate: a version crates.io does not list yet proceeds to the upload" {
    make_crate
    write_index "$DIGEST"
    sed -i '/"vers":"0.1.0"/d' "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    run "$SCRIPT" published
    [ "$status" -eq 0 ]
    [[ "$output" == *"not on crates.io yet"* ]]
    grep -qx 'already-published=false' "$GITHUB_OUTPUT"
}

@test "publish-crate: a version already on crates.io with the verified digest skips the token and the upload" {
    make_crate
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
    make_crate
    write_index "$DIGEST"
    sed -i 's/"vers":"0.1.0",/"vers":"0.1.0","yanked":true,/' "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    run "$SCRIPT" published
    [ "$status" -eq 0 ]
    [[ "$output" == *"wr-fixture@0.1.0 is YANKED"* ]]
    grep -qx 'already-published=true' "$GITHUB_OUTPUT"
}

@test "publish-crate: a version already on crates.io with another digest fails before any token" {
    make_crate
    write_index "$(printf '%064d' 1)"
    run "$SCRIPT" published
    [ "$status" -ne 0 ]
    [[ "$output" == *"already serves wr-fixture@0.1.0"* ]]
    [[ "$output" == *"Nothing was uploaded."* ]]
    [ ! -s "$GITHUB_OUTPUT" ]
}

@test "publish-crate: an unreadable index stops the publish" {
    make_crate
    export WRANGLE_CRATES_INDEX="file://$BATS_TEST_TMPDIR/no-such-index"
    run "$SCRIPT" published
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot read the crates.io index"* ]]
}

# --- upload ---

@test "publish-crate: uploads the verified bytes, framed as the registry API specifies, with the crate's README" {
    make_crate
    start_registry 200 '{"warnings":{"invalid_categories":[],"invalid_badges":[],"other":[]}}'
    CRATES_IO_TOKEN="cio-test-token" run "$SCRIPT" publish
    [ "$status" -eq 0 ]
    [[ "$output" != *"cio-test-token"* ]]
    cmp "$REGISTRY/crate" "$CRATE"
    [ "$(jq -r '[.name, .vers, .readme_file] | join(" ")' "$REGISTRY/json")" = "wr-fixture 0.1.0 README.md" ]
    [ "$(jq -r 'keys | join(" ")' "$REGISTRY/json")" = "name readme readme_file vers" ]
    jq -j '.readme' "$REGISTRY/json" | cmp - "$BATS_TEST_TMPDIR/src/wr-fixture-0.1.0/README.md"
    grep -qx 'PUT /api/v1/crates/new' "$REGISTRY/request"
    grep -qx 'Authorization: cio-test-token' "$REGISTRY/request"
    grep -qx 'Content-Type: application/octet-stream' "$REGISTRY/request"
    grep -qxF 'User-Agent: wrangle-publish-crate (https://github.com/TomHennen/wrangle)' "$REGISTRY/request"
}

@test "publish-crate: an upload crates.io rejects fails with its reason, by status or by an errors body" {
    make_crate
    start_registry 403 '{"errors":[{"detail":"this crate exists but you are not an owner"}]}'
    CRATES_IO_TOKEN="t" run "$SCRIPT" publish
    [ "$status" -ne 0 ]
    [[ "$output" == *"HTTP 403"*"you are not an owner"* ]]
    start_registry 200 '{"errors":[{"detail":"crate version `0.1.0` is already uploaded"}]}'
    CRATES_IO_TOKEN="t" run "$SCRIPT" publish
    [ "$status" -ne 0 ]
    [[ "$output" == *"is already uploaded"* ]]
}

@test "publish-crate: dry-run builds the upload and sends nothing" {
    make_crate
    start_registry 200 '{}'
    DRY_RUN="true" CRATES_IO_TOKEN="t" run "$SCRIPT" publish
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing uploaded"* ]]
    [ ! -e "$REGISTRY/request" ]
}

@test "publish-crate: without a token nothing is sent" {
    make_crate
    start_registry 200 '{}'
    run "$SCRIPT" publish
    [ "$status" -ne 0 ]
    [[ "$output" == *"no crates.io token"* ]]
    [ ! -e "$REGISTRY/request" ]
}

@test "publish-crate: a crate with no README uploads without one; an unreadable readme key stops before the upload" {
    make_crate 'readme = false'
    start_registry 200 '{}'
    CRATES_IO_TOKEN="t" run "$SCRIPT" publish
    [ "$status" -eq 0 ]
    [ "$(jq -r '.readme + "|" + .readme_file' "$REGISTRY/json")" = "|" ]
    make_crate 'readme = "docs/MISSING.md"'
    CRATES_IO_TOKEN="t" run "$SCRIPT" publish
    [ "$status" -eq 0 ]
    [[ "$output" == *"No docs/MISSING.md in the crate"* ]]
    [ "$(jq -r '.readme' "$REGISTRY/json")" = "" ]
    make_crate "readme = 'a\\b.md'"
    start_registry 200 '{}'
    CRATES_IO_TOKEN="t" run "$SCRIPT" publish
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot read the readme path"* ]]
    [ ! -e "$REGISTRY/request" ]
}

@test "publish-crate: finds the README path in the Cargo.toml a real cargo package writes" {
    need_cargo
    local fix="$BATS_TEST_TMPDIR/fix"
    wrangle_crate_fixture "$fix"
    printf '# from cargo\n' > "$fix/README.md"
    git -C "$fix" add README.md
    git -C "$fix" -c user.email=test@example.com -c user.name=test commit -qm readme
    ( cd "$fix" && cargo generate-lockfile )
    cp "$("$REPO_ROOT/lib/cargo_package.sh" package "$fix")" "$DIST_DIR/"
    start_registry 200 '{}'
    CRATES_IO_TOKEN="t" run "$SCRIPT" publish
    [ "$status" -eq 0 ]
    [ "$(jq -r '.readme_file + "|" + .readme' "$REGISTRY/json")" = "README.md|# from cargo" ]
}

# --- post-upload gate ---

@test "publish-crate: gate passes when the index records the verified cksum" {
    make_crate
    write_index "$DIGEST"
    run "$SCRIPT" gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"crates.io serves the verified digest sha256:$DIGEST"* ]]
}

@test "publish-crate: gate says to yank only when crates.io records another cksum" {
    make_crate
    write_index "$(printf '%064d' 1)"
    run "$SCRIPT" gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"not the verified sha256:$DIGEST"* ]]
    [[ "$output" == *"cargo yank --version 0.1.0 wr-fixture"* ]]
}

@test "publish-crate: gate does not say to yank when the version is not listed" {
    make_crate
    write_index "$DIGEST"
    sed -i '/"vers":"0.1.0"/d' "$BATS_TEST_TMPDIR/index/wr/-f/wr-fixture"
    run "$SCRIPT" gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"could not confirm wr-fixture@0.1.0"* ]]
    [[ "$output" == *"The upload may have succeeded"* ]]
    [[ "$output" != *"cargo yank"* ]]
}

@test "publish-crate: gate does not say to yank when the index cannot be read" {
    make_crate
    export WRANGLE_CRATES_INDEX="file://$BATS_TEST_TMPDIR/no-such-index"
    run "$SCRIPT" gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"could not confirm wr-fixture@0.1.0"* ]]
    [[ "$output" != *"cargo yank"* ]]
}

@test "publish-crate: gate retries until the index lists the version" {
    make_crate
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

@test "publish-crate: no token is requested until verify-vsa and the index lookup have run" {
    vsa="$(grep -n 'uses: \$/actions/verify-vsa' "$ACTION" | cut -d: -f1)"
    index="$(grep -n 'publish_crate.sh" published' "$ACTION" | cut -d: -f1)"
    auth="$(grep -n 'uses: rust-lang/crates-io-auth-action@' "$ACTION" | cut -d: -f1)"
    publish="$(grep -n 'publish_crate.sh" publish$' "$ACTION" | cut -d: -f1)"
    [ "$vsa" -lt "$index" ]
    [ "$index" -lt "$auth" ]
    [ "$auth" -lt "$publish" ]
}

@test "publish-crate: dry-run skips the index lookup, the token, and the gate" {
    run grep -c "inputs.dry-run != 'true'" "$ACTION"
    [ "$output" = "3" ]
    run grep -A2 -F 'uses: rust-lang/crates-io-auth-action@' "$ACTION"
    [[ "$output" == *"if: inputs.dry-run != 'true'"* ]]
}

@test "publish-crate: the token reaches only the upload step, in a job with no checkout and no toolchain" {
    run grep -c 'steps.auth.outputs.token' "$ACTION"
    [ "$output" = "1" ]
    run grep -B10 'publish_crate.sh" publish$' "$ACTION"
    [[ "$output" == *'CRATES_IO_TOKEN: ${{ steps.auth.outputs.token }}'* ]]
    run grep -E 'actions/checkout|rustup|cargo_package' "$ACTION" "$SCRIPT"
    [ "$status" -ne 0 ]
}
