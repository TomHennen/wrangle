# cargo-lock-check — Tool Specification

Checks every `Cargo.lock` in a repository against the crates.io registry, for
supply-chain signals a vulnerability scanner does not carry: where each locked
package comes from, whether it is what crates.io serves, and how it was
published.
Design rationale is in the [Rust build-type spec](../../build/actions/rust/SPEC.md#lockfile-checks--a-new-first-party-scan-tool).

| Property | Value |
|----------|-------|
| Pattern | Adapter (`tools/cargo-lock-check/adapter.sh` + the first-party `cargo-lock-check` Go binary) |
| Integrity verification | First-party Go (`tool` directive in `tools/go.mod`), built into the tool's image at image-build time; dependency integrity via go.sum / sum.golang.org (DEP_MGMT branch 1) |
| Network | `egress` — reads `index.crates.io` and `crates.io`; no secret |
| SARIF output | `$WRANGLE_METADATA_DIR/cargo-lock-check/output.sarif` (written by the binary) |
| SARIF upload | Wrangle uploads with category `wrangle/cargo-lock-check` |
| Default policy | `:fail`; opt-in (not in the default `tools` list) |
| Configuration | `.wrangle/cargo-lock-check.json` in the scanned repository |

## Rules

| Rule | Level | What it flags | Source |
|------|-------|---------------|--------|
| CLC001 | error | A locked package whose `source` is not crates.io and is not in `allowed-sources`. Packages with no `source` (workspace members, path dependencies) pass. | the lockfile |
| CLC007 | error | A locked crates.io version whose lockfile `checksum` differs from the index `cksum` for that version, or that has no `checksum`: the lockfile accepts bytes other than what crates.io serves (a replaced source, or a hand edit). Not exemptable. Yanked versions are compared too. | `cksum` in the sparse index |
| CLC003 | warning | A locked version published in the last 30 days with an API token, when an earlier version of the crate was published through Trusted Publishing. | `pubtime` in the [sparse index](https://doc.rust-lang.org/cargo/reference/registry-index.html) for recency, `trustpub_data` in the crates.io API |
| CLC006 | warning | A locked crates.io version, or its whole crate, is not in the sparse index: crates.io deleted it or never published it. Yanked versions stay in the index and do not fire. | the sparse index |
| CLC004 | warning | A `Cargo.toml` exists but no `Cargo.lock` does, so nothing was checked. Located at the shallowest manifest. | the source tree |

Every lockfile named `Cargo.lock` under the source tree is read, except under
`.git`, `target`, `vendor`, and `node_modules`. Each finding is located at the
package's `[[package]]` line. A tree with neither a `Cargo.lock` nor a
`Cargo.toml` is a clean scan.

## Configuration

```json
{
  "allowed-sources": ["git+https://github.com/example/forked-dep"],
  "exemptions": [
    { "package": "serde@1.0.230", "justification": "fixes RUSTSEC-2026-0001" }
  ]
}
```

- `allowed-sources` — lockfile `source` values, without the `?query` and
  `#commit` suffix. An entry allows every revision of that repository or
  registry.
- `exemptions` — one `name@version` each, with a required `justification`. An
  exempted version skips CLC003 and CLC006, and is never looked up in the API.
  It does not skip CLC001 or CLC007.

An unknown key, a malformed entry, or an exemption without a justification is
a tool error. To make the whole tool advisory, select it as
`cargo-lock-check:info`.

## Registry access

Follows the [crates.io data-access policy](https://crates.io/data-access):

- **Sparse index** (`index.crates.io`, no rate limit): one request per distinct
  crate, eight at a time.
- **API** (`crates.io/api/v1/crates/<name>/versions`, at most one request per
  second): one request per crate that has a locked version published in the
  last 30 days, started at least one second apart. A run makes at most 120
  such requests, for the most recently published crates. The older ones in
  the window are not checked; the run says how many on stderr and in the
  SARIF run's `invocations[].toolExecutionNotifications`, never as a result.
- Every request sends `User-Agent: wrangle-cargo-lock-check (https://github.com/TomHennen/wrangle)`, the contact the policy asks for.

HTTP 429 and 5xx responses are retried with backoff. The first lookup that
still fails stops the run. That failure, a malformed lockfile, or a recent
version missing from the API's 25 most recent releases is a tool error
(exit 2), not a clean scan.

## Testing

- `main_test.go` (`make gotest`) runs the checks against an `httptest` server
  that replays crates.io responses recorded in `testdata/`.
- `test.bats` drives `adapter.sh` with the real binary on lockfiles that need
  no registry lookup.
- `test/image/test_cargo_lock_check_image.bats` runs the built image against
  the live sparse index.

## Known limitations

- The index and `trustpub_data` are unsigned; the tool trusts TLS.
- CLC003 sees only versions published in the last 30 days, and compares
  against the crate's 25 most recent releases.
- A lockfile with many recently published crates costs about one second each
  for CLC003, up to the 120-request budget. Past it, the crates published
  longest ago within the 30 days get no CLC003 check, on this run or a later
  one with the same lockfile.
- CLC004 is a result like any other: under `:fail` it fails the check.
- The tool does not check how old a locked version is. That is enforced where
  versions are chosen: Dependabot's cooldown (wrangle-lint WL005 and WL007).
- A version the index lists without a `pubtime` gets no CLC003 check. The run
  names it on stderr and in `toolExecutionNotifications`, never as a result.
- CLC007 needs no API request, so the lookup budget never skips it. It
  cannot run for a version the index does not list; that is CLC006.
- An index entry without a SHA-256 `cksum` is a tool error.
- Any `checksum` key under `[metadata]` is a CLC007 for the file. Cargo
  discards every checksum in a current-format lockfile that has one, and the
  tool does not read them, so a lockfile still in Cargo's original format
  (before format 2) must be regenerated.
- Rule ids CLC002 and CLC005 are retired and not reused.
