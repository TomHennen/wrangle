# Wrangle Rust Build Types

**Status:** The `crate` type's build and publish path is implemented ([README](README.md)) and has published a test crate to crates.io end to end ([Evidence](#evidence)); the `rustbin` type is implemented too. The consumer-side checks (`cargo-lock-check`, dependency pins, WL007, WL008) are not. The rest is Phase 1 ecosystem research per [`docs/HOW_TO_ADD_A_BUILD_TYPE.md`](../../../docs/HOW_TO_ADD_A_BUILD_TYPE.md). The load-bearing ecosystem claims were checked against upstream source and on GitHub-hosted runners; the runs are linked under [Evidence](#evidence). Claims not yet proven are listed under [Open questions](#open-questions).

## Overview

Rust ships two kinds of artifact, and wrangle treats them as two build types:

| Build type | Produces | Publishes to | Registry publish runs in |
|---|---|---|---|
| `crate` | one `.crate` source tarball | crates.io | the adopter's workflow (Trusted Publishing) |
| `rustbin` | per-target binary archives + `checksums.txt` | GitHub Releases | wrangle's `publish` job |

Three facts about the ecosystem drive the design:

1. **A `.crate` is a build output.** `cargo publish` runs `cargo package` on the publishing machine: it normalizes `Cargo.toml`, adds `.cargo_vcs_info.json` and a `Cargo.lock`, and uploads a gzipped tarball. The tarball does name its source repo and commit, but nothing verifiably ties that tarball to the repository — `repository` is free text and `.cargo_vcs_info.json` is the publisher's own claim. crates.io stores the bytes unmodified and records their SHA-256 as `cksum` in the index; Cargo copies it into consumers' `Cargo.lock` and checks every download against it. That digest is the subject wrangle attests.
2. **Dependencies run code at build time.** Every `build.rs` and proc macro in the graph runs with the building user's privileges on `cargo build`, `check`, `test`, `clippy`, and a verifying `cargo package`/`cargo publish`. `cargo fetch`, `cargo metadata`, `cargo fmt`, and `cargo package --no-verify` run none of that dependency code.
3. **crates.io has Trusted Publishing but no attestations.** There is no ecosystem-specific attestation to produce or publish, so wrangle's own L3 provenance and VSA are the only attestations, alongside its usual SBOM and scan results.

Both types use one job graph, the one python and Go already use:

```
prep → scan → checks → build → attest → verify → publish (GitHub release)
                                                        ↘ adopter's publish job (crate only: crates.io)
```

`crate` adds a `lockfile` job between `prep` and `scan` (see "Lockfile"); `rustbin` adds a `collect` job between `build` and `attest`.

## Naming

`crate` and `rustbin` are the build-type tokens everywhere a token appears: `build_and_publish_crate.yml` / `build_and_publish_rustbin.yml`, `actions/prep`'s `build-type`, `crate-dist-<shortname>` / `rustbin-metadata-<shortname>`, `metadata/crate/<shortname>/`, and the policy names. Both names match the consumer policy's signer regex (`build_and_publish_[a-z]+\.yml`); `rust_bin` would not, which is why the binary type is rustbin rather than the more obvious underscored name.

The composites live together under `build/actions/rust/` (`checks/`, `crate/`, `bin/`), as Go's `build/` and `checks/` do, because they share the toolchain and fetch steps. This is the one place the directory name differs from the type token.

## Design principles

### Build tool — plain `cargo`

- **Crates:** `cargo package --locked`.
- **Binaries:** `cargo auditable build --release --locked --target <target>`, one native runner per target.
- **Not `dist`.** It is the closest analogue to goreleaser and is actively maintained, but it generates and owns its release CI and publishing, which conflicts with wrangle publishing only what it attested.
- **No cross-compilation.** `cross` pulls per-target images wrangle does not attest (and its last release is from 2023); `cargo-zigbuild` is a possible later addition.
- **Toolchain.** GitHub-hosted runners ship `rustup`, which installs whatever `rust-toolchain.toml` names on first use. An exact pin is recommended. The build job records the resolved toolchain version as an output, and later jobs select it with `RUSTUP_TOOLCHAIN`, which overrides the file. This is required, not a nicety: `.crate` bytes differ between Cargo versions (the tar timestamp changed between 1.92 and 1.93, the gzip stream before that).
- **Lockfile.** Every job builds with `--locked` against one lockfile.
  - `rustbin` requires a committed `Cargo.lock`: it decides what is linked into the shipped binary.
  - `crate` uses the committed `Cargo.lock` when there is one. Otherwise the `lockfile` job generates one — with a 7-day `min-publish-age`, so resolution skips versions inside the cooldown and fails, naming the crate, when no version is old enough — and hands it to `scan`, `checks`, and `build`. The cooldown is passed as `--config` flags, which outrank a checked-in `.cargo/config.toml` that would relax it. It covers crates.io resolution in the `lockfile` job only: not a `[source]` replacement, `[patch]`, git or path dependencies, an alternate registry with its own `min-publish-age`, or the entries Cargo re-resolves at package time. Those are repo content, and the foreign-source check is the control for them. Each job that places it also lists it in `.git/info/exclude`: Cargo rejects an untracked, un-ignored `Cargo.lock` as a dirty tree when it sits inside the package directory below the repo root (a package in a subdirectory, or a workspace root package there). At the repo root, and for a workspace member whose lockfile sits outside its directory, Cargo does not reject it.
  - Wrangle checks for the lockfile itself. `--locked` does not fail when `Cargo.lock` is absent; Cargo quietly resolves a fresh one. Downstream users of a library resolve their own dependencies and ignore the library's lockfile, so for a library the lockfile only governs wrangle's own jobs: what code runs in them, and what the scan and SBOM describe. A generated lockfile gives up reviewable dependency changes and run-to-run reproducibility; it is the price of not turning away libraries that do not commit one.

### SBOM — `syft`

- **Crates:** the existing `sbom` tool over the source tree; syft's `rust-cargo-lock-cataloger` reads `Cargo.lock`.
- **Binaries:** [`cargo auditable`](https://github.com/rust-secure-code/cargo-auditable) embeds the resolved dependency list in each binary (under 4 kB), so the shipped file is self-describing for `cargo audit bin`, Trivy, Grype, and OSV-Scanner. wrangle's existing syft adapter, unchanged, reads that list when pointed at a directory of the built binaries, including Mach-O and PE binaries scanned on Linux. The result is what was actually linked: 18 crates for a test binary whose `Cargo.lock` scan reported 47, the difference being dev-, build-, and other-platform dependencies. syft does not look inside archives, so `collect` extracts the binary from each archive it is about to checksum and scans those: the SBOM describes the bytes inside the attested archives, not a second copy a build cell uploaded beside them.
- Cargo's native SBOM (`-Zsbom`) is still unstable.

### Publish targets and authentication

- **Crates → crates.io via Trusted Publishing**, from the adopter's workflow. crates.io matches the *caller's* workflow filename (the OIDC `workflow_ref` claim) and never reads `job_workflow_ref`, so it cannot bind a publish to wrangle's reusable workflow. The caller-publishes split is therefore the right shape, as for python and npm.
- **Binaries → GitHub Releases**, uploaded by wrangle's `publish` job with `GITHUB_TOKEN`. No registry credential exists.

Adopter onboarding for crates:

1. Publish the crate's first version by hand; crates.io rejects Trusted Publishing for a crate that does not exist yet.
2. Add a trusted publisher in the crate's settings: owner, repository, the calling workflow's filename, and an environment.
3. Turn on the crate's Trusted-Publishing-only restriction. Any owner, or an API token with the `trusted-publishing` scope, can turn it off again; owners are emailed when that happens.
4. Trigger the publishing workflow on `push`, `release`, or `workflow_dispatch`. crates.io refuses token exchange for `pull_request_target` and `workflow_run`.

### Attestation and VSA

- **Provenance:** `actions/attest_provenance` in the `attest` job — `subject-path: dist/*.crate` for crates, `subject-checksums: dist/checksums.txt` for binaries.
- **Verify:** `actions/verify_release` against `wrangle-default-<type>-v1` by default, emitting one signed VSA per subject. Bundles are delivered as for every other type: the `<artifact>.intoto.jsonl` release asset and the repo's attestation store.
- **`resourceUri`:** `pkg:cargo/<name>@<version>` for crates, the package identity, as Go uses the module purl and python the PyPI purl; a consumer's lockfile already names it. For binaries, each archive's download URL, `https://github.com/<owner>/<repo>/releases/download/<tag>/<archive>`: it is fixed once `prep` names the tag, and it is the address consumers fetch, so they never have to work out a package name that can differ from the binary's (ripgrep ships `rg`). Each archive's VSA names its own URL. This is the first type to name a download location, and the verify actions gain per-subject URIs for it (Shared changes). A repo rename or transfer changes the URL, so older VSAs keep naming the old one.
- **Consumers already hold the digest.** The attested `.crate` digest is the lockfile `checksum`, so a consumer can look up the provenance and VSA for any locked crate without downloading anything new.

### Fetch online, build offline

Every job that compiles (`checks`, `build`) runs in two phases:

1. **Fetch, network on:** `cargo fetch --locked`. Cargo downloads every `.crate` and checks it against `Cargo.lock`. No dependency code runs.
2. **Build, offline:** `cargo test`, `cargo package`, and `cargo build`, all with `--offline --locked`.

`--offline` only stops Cargo's own fetches. Build scripts and proc macros can still reach the network, and blocking that is future work ([Future work](#future-work-build-sandbox)). The control in v1 is job separation: the jobs that run dependency code hold no credential.

### Tests and lint

- **Tests** run in a separate `checks` job (`contents: read`), as Go's do, so test code never runs in the job that produces the artifact.
- **Lint is source-stage.** `cargo fmt --check` runs in `checks` as a stop-gap, as `gofmt` does for Go; it compiles nothing. `clippy` compiles and is off by default.

### Cache isolation

Same asymmetry as Go and python-uv: caches on for PR builds, off when `should-release` is true. Cargo checks cached `.crate` files against the lockfile but trusts already-extracted sources (`~/.cargo/registry/src`, which are writable) and everything in `target/`. So no `Swatinem/rust-cache`, `sccache`, or restored `CARGO_HOME`/`target/` on release builds.

## The `crate` type

| Job | Permissions | What it does |
|---|---|---|
| `prep` | none | guard, release gate, names (`actions/prep`) |
| `lockfile` | `contents: read` | use the committed `Cargo.lock`, or resolve one with the cooldown and upload it; runs no dependency code |
| `scan` | `actions: read`, `contents: read`, `security-events: write` | `actions/scan` |
| `checks` | `contents: read` | fetch; `cargo fmt --check`; compile and run tests |
| `build` | `contents: read` | package; upload dist; fetch; verifying build; SBOM; upload metadata |
| `attest` | `id-token: write`, `attestations: write`, `contents: read` | provenance over `dist/*.crate` |
| `verify` | `id-token: write`, `attestations: write` | ampel, one VSA |
| `publish` | `contents: write` | `actions/publish_release` |

Details that differ from python:

- **One package per invocation.** A workspace member is chosen with a `package` input; `path` stays the directory holding the workspace `Cargo.lock`. Multi-crate releases chain invocations in dependency order.
- **The build job packages, then verifies, as two steps.** `cargo package --offline` fails for workspace members: 7 of 15 libraries sampled, because `cargo fetch` does not download the sibling crates that packaging rewrites into registry dependencies. So the job splits what `cargo package` does in one go:
  1. `cargo package --no-verify --locked`, network on. This writes the `.crate` and runs no code.
  2. Extract the `.crate`, then `cargo fetch --locked` inside it, network on.
  3. `cargo build --offline --locked` inside it. This proves the crate compiles from exactly the files it ships; it runs dependency code, which is why this job holds no credential.
- The split sequence passed for axum, clap, jiff, regex, tracing, and tokio, and step 1's digest equals a plain verifying `cargo package`.
- **Never `--allow-dirty`.** An untracked file fails packaging; with `--allow-dirty` it would be silently packaged and change the digest.
- **Linux only.** `.crate` bytes are identical across Linux and macOS, x86-64 and arm64, but differ on Windows (CRLF checkout, lost exec bits).
- **Caller permissions:** `contents: write`, `id-token: write`, `attestations: write`, `actions: read`, `security-events: write` — the same union as python.
- `attest-and-verify: disabled` is exposed for private repos, as elsewhere.

### Publishing to crates.io

`cargo publish` always packages again and uploads what it just built; there is no flag to upload an existing `.crate` ([rust-lang/cargo#12747](https://github.com/rust-lang/cargo/issues/12747)). Packaging is byte-deterministic, so the publish step repackages and checks the digest before the upload, then checks the index `cksum` after it. A composite, `actions/publish-crate`, runs in the adopter's publish job:

1. Download the `.crate` to `$RUNNER_TEMP` (never into the checkout, where it would count as an untracked file) and verify it with `actions/verify-vsa`.
2. Check out the built commit and select the toolchain version the build job recorded. If the repo commits no `Cargo.lock`, extract the one embedded in the verified `.crate`; Cargo then adds the entries of any other workspace members, under the same cooldown.
3. **Pre-check, before any credential exists:** `cargo package --no-verify --locked` must reproduce the verified digest.
4. Look the version up in the sparse index. Already there with the verified digest: stop here, successfully, with no token and no upload, so a re-run is safe. Already there with another digest: fail. Otherwise `rust-lang/crates-io-auth-action` exchanges the OIDC token for a 30-minute crates.io token, revoked in its post step.
5. `cargo publish --no-verify --locked`.
6. **Gate:** the version's `cksum` in the sparse index must equal the verified digest, retried while the index catches up. There is no local file to compare: measured on Cargo 1.100 ([Evidence](#evidence)), `cargo publish` keeps its tarball only in undocumented temp directories (`target/package/tmp-crate/`, `tmp-registry/`), not at `target/package/<name>-<version>.crate`.

Nothing in this job compiles: `--no-verify` skips the build, so no dependency code runs while the token is live. Steps 2, 3 and 5 still read the registry index.

Step 6 is the binding check, and it runs after the upload. A mismatch cannot be undone — the version number is spent — so the step fails loudly and tells the owner to yank. If the index never lists the version or cannot be read, the step fails without saying to yank: the upload may have succeeded, and a re-run settles it through step 4. The Trusted Publishing token is publish-only, so yanking takes the owner's own credentials. Consumers who pin the crate (below) reject the version regardless, because the published digest has no VSA. Given step 3 passed seconds earlier in the same checkout, a mismatch means Cargo itself behaved non-deterministically.

**Alternative considered: upload the verified bytes directly** through crates.io's publish endpoint. It is correct by construction, but it means reimplementing the metadata JSON Cargo derives from the manifest and tracking Cargo's changes to it. Revisit if Cargo gains a prebuilt-upload flag or if step 6 ever fires.

## The `rustbin` type

| Job | Permissions | What it does |
|---|---|---|
| `prep`, `scan`, `checks` | as above | as above |
| `build` (matrix) | `contents: read` | one cell per `{target, runner}`: fetch, `cargo auditable build`, archive, upload |
| `collect` | `contents: read` | merge cells into `dist/`, write `checksums.txt`, generate the SBOM; runs no adopter code |
| `attest` | `id-token: write`, `attestations: write`, `contents: read` | provenance over `checksums.txt` |
| `verify` | `id-token: write`, `attestations: write` | ampel, one VSA per archive |
| `publish` | `contents: write` | `actions/publish_release`: create the release if absent, upload the attested set |

- **`collect` is the one job Go does not have.** Go builds every target in one goreleaser invocation; a native-runner matrix needs a merge point before `attest`.
- **Targets and runners.** The adopter passes `targets`, a space-separated list of triples; wrangle, not the adopter, picks each target's runner, so a call cannot move a cell onto a self-hosted runner. The table lives in `bin/targets.sh`:

  | Target | Runner |
  |---|---|
  | `x86_64-unknown-linux-gnu` | `ubuntu-22.04` |
  | `aarch64-unknown-linux-gnu` | `ubuntu-22.04-arm` |
  | `aarch64-apple-darwin` | `macos-15` |
  | `x86_64-apple-darwin` | `macos-15-intel` |

  Linux cells use the oldest hosted image so the binaries need the oldest glibc. The default is the first three; `macos-15-intel` is the last Intel macOS image GitHub hosts.
- **One binary per invocation.** `bin` picks one when the package has several; `package` picks a workspace member. An archive holds that one file and nothing else.
- **Archives** are `<bin>-<version>-<target>.tar.gz`. The version is the package's, from `cargo metadata`; one carrying `+build` metadata is rejected, because `+` does not survive a release-asset name.
- **The cell artifact is named before the build runs.** `collect` reads each target's cell by the exact name `prep`'s target list implies and takes exactly one archive from it, so a cell cannot supply another target's archive, and a missing cell fails the release rather than shrinking it.
- **Names carry the path, package, and bin inputs.** The shortname joins the three, so two calls on one workspace that differ in `package` or `bin` have distinct workflow artifacts, metadata zips, and checksums manifests, in one run or on one tag. The join is a plain `-`, so it is not injective: `package: x` and `bin: x` at one path share a name, as do `path: a` with `package: b` and `path: a-b`. Two such calls fail in one run on the duplicate artifact name; from separate runs on one tag the later metadata zip and checksums manifest replace the earlier.
- **The checksums manifest is published as `rustbin-checksums[-<shortname>].txt`.** `dist/checksums.txt` stays the attest input; the release asset takes the per-build name, built like the metadata zip's, so several builds on one tag each keep theirs. Go's `checksums.txt` is unchanged (#916).
- **Only a tag is attested.** A VSA names its archive's release download URL, and only a tag has one. On any other ref the archives are built, tested, and scanned but get no provenance or VSA, whatever `release-events` says: a branch sharing a tag's name must never hold a VSA naming the tag's URL.
- **The SBOM tool is not configurable.** `collect` has no checkout, so it cannot read an adopter-defined tool from `.wrangle/tools.json`; it always runs the curated one.
- **`cargo-auditable`** is installed from its release assets (prebuilt for Linux and macOS) by `tools/cargo-auditable/install.sh`, through `lib/download_verify.sh` with a hardcoded checksum per runner platform, never `cargo install` (which would compile its dependencies from source in the build job). The binary reports no version of its own, so the installer records the checksum it installed beside it to stay idempotent.
- **`cargo install` users** rebuild from source and never see these VSAs. `cargo-binstall` verifies opt-in minisign signatures only, not Sigstore or GitHub attestations, so release-binary consumers verify with `actions/verify-vsa` or `ampel`.
- macOS codesigning and notarization are build-type-agnostic (#240).

## Consuming crates

### Inherited

- **OSV-Scanner** already reads `Cargo.lock`. RustSec feeds OSV and publishes an advisory for every crate removed for malware.
- **dependency-review** covers `Cargo.lock` on PRs, provided the repo's dependency graph is enabled.
- **WL005** (Dependabot cooldown) already applies to a `cargo` entry; Dependabot's cooldown supports Cargo.
- **WL007 (new, error):** the repo calls a wrangle Rust workflow but has no `package-ecosystem: cargo` Dependabot entry. Keyed on the build workflow, like WL006, not on manifest sniffing.

### Lockfile checks — a new first-party scan tool

Three checks need the same inputs (the lockfile plus a registry lookup per entry), so they share one first-party Go adapter, `tools/cargo-lock-check/`, built like `wrangle-lint`. It reads `Cargo.lock` from the read-only source tree, has network egress, and writes SARIF.

| Check | Level | Fires when | Source |
|---|---|---|---|
| Foreign source | error | a locked package comes from anything but crates.io and is not allowlisted | the entry's `source` field |
| Too new | error | a locked version is younger than `min-age` (default 7 days, matching WL005) | `pubtime` in the sparse index, backfilled for every version |
| Publishing regression | warning | a recent locked version was published with an API token although earlier versions were trusted-published | `trustpub_data` in the crates.io API, `null` for token publishes |

- **"Too new" needs no diff.** It checks every locked entry on every run, so it gates PRs and releases alike, however the lockfile was changed. Old entries pass forever.
- **Overriding the cooldown.** Adopters can change `min-age` (zero turns the check off), make the whole tool advisory with `cargo-lock-check:info`, or exempt one `name@version` with a required justification in the tool's config file. The per-version exemption is the one that matters: a security fix published today is younger than the cooldown, and waiting it out leaves the vulnerability in place. The same `min-age` and exemptions apply when wrangle generates a lockfile; if a required dependency has no version old enough, generation fails naming the crate, and the adopter exempts it.
- **"Publishing regression"** is the visible signature of a stolen token. `trustpub_data` is unsigned, so it is a warning, and it only looks at recently published versions: the crates.io API asks for at most one request per second, while the sparse index is unmetered.
- **This replaces three pieces of the earlier draft:**
  - *`cargo-deny`.* Its source allowlist is a field comparison on `Cargo.lock`. Running it needs `cargo metadata` — a toolchain, a populated `CARGO_HOME`, and egress — which does not fit the adapter contract. Bans and licenses are worth having but are not supply-chain controls wrangle needs to own; adopters can run `cargo deny` themselves.
  - *A PR-diff cooldown checker.* Replaced by the diff-free check above.
  - *A lint rule for `registry.global-min-publish-age`.* The CI check enforces the outcome regardless of local configuration. The README recommends the setting so local `cargo update` does not produce a lockfile that fails CI, and warns that `resolver.incompatible-publish-age = "allow"` disables it.
- **Dropped:** flagging a dependency that newly has a `build.rs`. Too many legitimate crates have one for the signal to mean anything.

### Dependency pins

A pin says: this dependency must carry a wrangle VSA from this repository, with these properties.

`.wrangle/dependency-pins.json`:

```json
{ "pins": [ {
    "purl": "pkg:cargo/foo",
    "repo": "org/foo",
    "since": "1.4.0",
    "verified-levels": ["SLSA_BUILD_LEVEL_3", "WRANGLE_HAS_SBOM", "WRANGLE_VULN_SCANNED"]
} ] }
```

For each locked version of a pinned crate at or above `since`, wrangle runs the documented consumer check — `ampel verify --subject sha256:<lockfile checksum> --collector github:<repo>` against `wrangle-vsa-consumer-v1` — and additionally requires every listed level. A version uploaded with a stolen token, or built outside the repo's CI, has no VSA and fails even though crates.io accepted it.

- **Cross-repo lookup works today.** A workflow's default `GITHUB_TOKEN` can read a public repository's attestation store by digest (5000 requests/hour; one request per crate, bundles inline). The store's `predicate_type` filter rejects the VSA type, so filtering is client-side — which ampel's collector already does. Private upstream repos need a token that can read them and cannot attest today (#600).
- **Only pinned crates are looked up.** There is no scan of unpinned crates for VSAs to suggest.
- **Property requirements** need a `requiredLevels` context on the consumer policy, empty by default so existing consumers are unaffected, and a matching optional input on `actions/verify-vsa`. Contexts are strings, so this needs a CEL split that no wrangle policy uses yet.
- **The pin file is ecosystem-neutral.** Keyed by purl, it works unchanged for any ecosystem whose lockfile carries a SHA-256 wrangle attests. Rust goes first because `Cargo.lock` does.
- **Pins bind only the repo that holds them.** A library's lockfile and pins do not constrain its downstream users.

**Alternative considered: cargo-vet's `trusted` entries** (`trusted-publisher = "github:org/repo"`, cargo-vet ≥ 0.10.2). Reusing an existing store is attractive, but it fights the tool:

- the entry's window matches the crate's *publish time*, not the check date, so nothing ever expires;
- `end` is capped only by the `cargo vet trust` command, not for hand-written entries;
- custom criteria in an imported audit set are meaningless without a per-consumer `criteria-map`;
- the `trusted-publisher` key is absent from the cargo-vet book;
- the format ties pins to Rust.

Teams already on cargo-vet lose nothing: its unsigned Trusted Publishing check and wrangle's signed check are independent and can both run.

### Publish-job hygiene

`actions/publish-crate` is the paved path, and the safest publish job is one that only calls it. One lint rule guards hand-rolled jobs — **WL008 (error):** a job that mints a crates.io token (`crates-io-auth-action`, or a `CARGO_REGISTRY_TOKEN` secret) also compiles (`cargo build`, `test`, `clippy`, or `cargo publish` without `--no-verify`) or restores a Cargo cache. wrangle-lint's scope becomes supply-chain configuration generally rather than Dependabot configuration, so its SPEC's Scope section changes with it.

## What wrangle adds

| Attack | What Rust provides | What wrangle adds |
|---|---|---|
| Tarball built outside the repo, or files injected that are not in git | A `.crate` names its repository and commit, but only as the publisher's unverified claim. | Greater certainty about where the crate came from: signed L3 provenance and a VSA over the `.crate` digest show it was built by wrangle in that repo's CI, and the publish gate confirms crates.io serves exactly those bytes. |
| Publish with stolen credentials or from a maintainer's machine | Trusted Publishing and its only-mode, which an owner or a scoped token can turn off. Consumers cannot verify how a version was published. | A consumer who pins the crate rejects any version that lacks a wrangle VSA from that repo's CI. A version uploaded with a stolen token, or from a laptop, fails their build even though crates.io accepted it. For crates nobody pins, the publishing-regression check warns when a token-published version follows trusted-published ones. |
| Build-time payload that needs the network | None; `--offline` only stops Cargo's own fetches. | Nothing in v1. A future network-off sandbox (Linux and macOS) would block it. |
| Build-time code stealing the publish credential | Short-lived tokens, but a verifying `cargo publish` compiles dependencies while the token is live. | The build job, which runs dependency code, has no credentials to steal. The publish job, which holds the credential, runs no dependency code. WL008 flags jobs that mix the two. |
| Tampering between build and publish | None. | VSA verification, then digest equality before and after upload. |
| Poisoned build cache | Extracted sources and `target/` are trusted on reuse. | No caches on release builds. |
| Freshly published malicious version | `min-publish-age`, opt-in and local. | The "too new" check in CI. |
| A dependency pulled from a git repo or another registry instead of crates.io, for example added quietly in a PR | `Cargo.lock` records each package's source, but Cargo builds from any source the manifest names. | The "foreign source" check fails when a locked package comes from anywhere but crates.io and isn't allowlisted. Such sources skip crates.io's malware removal, and they have no publish time or lockfile checksum, so the "too new" check and pins can't cover them. |
| Tampered or off-CI release binaries | Nothing for release assets. Trusted Publishing covers crates.io uploads only, and cargo-binstall checks only opt-in minisign signatures. | L3 provenance and a VSA per archive, naming its download URL. A consumer who verifies finds no valid VSA for a swapped or off-CI archive and rejects it. Anyone with write access can still upload such an archive; verification is the control. |
| Shipped binaries with unknown linked crates | `cargo auditable`, opt-in. | On by default, plus an SBOM. |

The 2026 incidents show where this helps and where it does not. In the `arrayref` compromise, malicious releases of three established crates added a dependency on `proc-macro1`, a typosquat whose `build.rs` downloaded and ran a second stage; `onering` 1.4.1's `build.rs` sent repository data to a remote endpoint. Both payloads needed the network, so the future sandbox would have stopped them on Linux. How the publishing accounts were compromised has not been disclosed.

## SLSA Build L3 evaluation

Both types reach Build L3 on the same terms as Go, python, and npm. No L3 sub-point requires the network-off sandbox, which is why it is future work. It goes beyond L3, because Isolated covers the platform's secrets, overlapping builds, persistence, and caches, not what the tenant's own build steps can reach. Rows follow [REQUIREMENTS_MAPPING.md](../../../docs/REQUIREMENTS_MAPPING.md).

| Requirement | Existing types | crate | rustbin |
|---|---|---|---|
| Provenance exists | MEETS: SHA-256 subjects from attest-build-provenance | MEETS: subject-path dist/*.crate | MEETS: subject-checksums dist/checksums.txt |
| Authentic: signer and source repo bound | MEETS: per-type workflow SAN plus source-repo extension | MEETS: build_and_publish_crate.yml matches the signer regex | MEETS: build_and_publish_rustbin.yml matches it |
| Accuracy: tenant-computed subject digests (permitted, disclosed) | Disclosed: hash step in the build job | Disclosed: digest taken and `.crate` uploaded in the build job, before the step that runs dependency code | Disclosed, narrower: checksums written in collect, which runs no adopter code |
| Unforgeable: no id-token in jobs that run adopter code | MEETS | MEETS: build is contents: read | MEETS: build cells and collect are contents: read |
| Unforgeable: workflow-command injection blocked | MEETS: ::stop-commands:: guard in each composite | MEETS: guard in lockfile/, checks/, crate/ | MEETS: guard in bin/, bin/collect/, bin/targets/ |
| Completeness: externalParameters full, resolvedDependencies best-effort | MEETS, disclosed | MEETS, disclosed; a generated Cargo.lock is not in source, so disclose it too | Same |
| builder.id differs per build mode | MEETS: one workflow per mode | MEETS: own workflow | MEETS: own workflow |
| Isolated: build can't reach platform secrets | MEETS: env -i allowlist, persist-credentials: false | MEETS with the same controls; a future sandbox would add more | Same |
| Isolated: no overlap or persistence between builds | MEETS: fresh GitHub-hosted VM per job | MEETS: Linux | MEETS: Linux and macOS hosted runners |
| Isolated: no cache poisoning | MEETS: per-type cache table | MEETS: no rust-cache, sccache, or restored CARGO_HOME/target on release | Same |
| Isolated: no remote-influence services | MEETS | MEETS | MEETS |
| Hosted | MEETS: ubuntu-latest; self-hosted voids it | MEETS: ubuntu; self-hosted voids it | MEETS: wrangle picks the ubuntu or macos hosted runner per target; the caller cannot |
| Distribution and publish order | Go and container publish before verify; python and npm stop before publish | Verify-vsa before Trusted Publishing; digest gate after upload | Publish after verify; only the attested set is uploaded |
| Build Track level | Build L3 | Build L3 | Build L3 |

## Known limitations

- **A malicious dependency can still tamper with the build's own output** and receive valid provenance. A future sandbox would remove the network and the cross-step injection paths, but it would not stop writes to the workspace or `target/`. Only dependency review addresses this.
- **A compromised maintainer pushing to the repo** produces a validly attested release. Source-track controls are the answer.
- **The crates.io publish gate runs after the upload.**
- **No network isolation for build scripts in v1. Planned for Linux and macOS, with none possible on Windows hosted runners.**
- **The crates.io index is unsigned**; wrangle relies on TLS plus the lockfile checksum.
- **`trustpub_data` is unsigned**, and records the repository, run, and commit but not the workflow or environment.

## Reference workflow patterns

Release workflows read on 2026-11-27:

| Project | Publishes | Auth | Notable |
|---|---|---|---|
| [jiff](https://github.com/BurntSushi/jiff) | crates, on tag push | Trusted Publishing, `environment: publish` | separate `publish.yml`; no `--locked`; runner-default toolchain |
| [ripgrep](https://github.com/BurntSushi/ripgrep) | ~16 binary targets, on tag push | Trusted Publishing (manual dispatch) | native runners plus pinned `cross`; per-asset `.sha256`; `attest-build-provenance`; draft release first |
| [bat](https://github.com/sharkdp/bat) | 13 binary targets, on tag push | crates published by hand | `--locked` everywhere; build, test, and packaging share a job; no checksums or attestations |
| [cargo-binstall](https://github.com/cargo-bins/cargo-binstall) | binaries and crates, via release-plz | Trusted Publishing | caches disabled on release; `cargo publish --no-verify` after a dry run; attestations |
| [uv](https://github.com/astral-sh/uv) | binaries and crates, on tag | Trusted Publishing, approval-gated environment | publish is its own job with `--no-verify`; caches off; per-asset `.sha256`; attestations |

serde and tokio have no release workflow at all; their crates are published from a maintainer's machine.

What wrangle absorbs, because the careful projects already converged on it:

- Trusted Publishing through `crates-io-auth-action`, in a minimal publish job gated by an `environment`.
- `cargo publish --no-verify` in that job, with the verifying build done earlier and elsewhere.
- A native-runner matrix, `<name>-<version>-<target>` archives, and checksums.
- Caches off for release builds.
- `actions/attest-build-provenance`.

What none of them do, and wrangle adds: a check that the published bytes are the built bytes, SBOMs, `cargo auditable`, and any consumer-side verification of dependencies.

## Implementation notes

- **Layout:** `build/actions/rust/{SPEC.md, README.md, test.bats}` plus `checks/`, `crate/`, and `bin/` (with `bin/targets/` and `bin/collect/`) composites with their helper scripts; `actions/publish-crate/` (adopter-invoked, beside `actions/verify-vsa`); `tools/cargo-auditable/` (installer); `tools/cargo-lock-check/`.
- **Workflows and examples:** `.github/workflows/build_and_publish_{crate,rustbin}.yml`; `gh_workflow_examples/build_{crate,rustbin}.yml`.
- **Policies:** add `crate` and `rustbin` to `ECOS` in `tools/gen_policies/gen.sh` for the default and strict tiers; hand-write `wrangle-provenance-{crate,rustbin}-v1.hjson`, as for the other types.
- **Shared changes:** `actions/prep` accepts the two new build types; `tools/catalog.json` gains `cargo-lock-check`; the consumer policy and `actions/verify-vsa` gain the optional levels requirement; `actions/verify`, `actions/verify_release`, and `actions/verify-vsa` each take a `resource-uri-prefix`, completed per file as `<prefix>/<basename>`, alongside today's single value.
- **wrangle-test fixtures:**
  - `crate/` — a library whose `build.rs` runs during the verifying build;
  - `rustbin/` — one binary, two targets;
  - a two-job determinism check that guards the repackaging assumption against Cargo upgrades.
- **Showcase:** a real crate published to crates.io on tag pushes; not yet written. The first version is published by hand, as it was for the playground's [`wrangle-test-fixture`](https://crates.io/crates/wrangle-test-fixture).
- **Docs in the same PRs:** `build/README.md`, `gh_workflow_examples/README.md`, the build-type table in `docs/SPEC.md`, the resourceUri table in `docs/verifying_artifacts.md`, `docs/threat_coverage.md`.

## Future work: build sandbox

Deferred. v1 ships `--offline --locked` only, like every other build type, which runs builds unsandboxed. No SLSA Build L3 sub-point needs a sandbox (see the L3 evaluation). It would add two things over a runner with no write credentials. It would block build scripts from using passwordless `sudo` to read runner tokens out of the Runner.Worker process. It would also stop second-stage downloads, so that what ran matches the lockfile. It belongs in a cross-ecosystem PR, because npm install scripts and python builds face the same threat. The design and measurements below are kept for that PR.

`--offline` alone is not the control — it only stops Cargo's own fetches. The planned control is a sandbox, treating the build script as an adversary running as the build user:

```sh
sudo unshare -n bash -c '
  ip link set lo up
  exec setpriv --reuid "$uid" --regid "$gid" --clear-groups --no-new-privs \
    env -i <allowlisted env> "$@"'
```

| Piece | What it closes |
|---|---|
| `unshare -n` | all network, including DNS |
| `ip link set lo up` | keeps tests that bind `127.0.0.1` working |
| `--no-new-privs` | the runner user's passwordless `sudo`, and with it `nsenter` back into the host network |
| `--clear-groups` | the `docker` group, and with it `docker run --network host` through the socket |
| scrubbed environment | `GITHUB_ENV`, `GITHUB_PATH`, and `GITHUB_OUTPUT`, which would let a build script inject into later steps |

Each row is a measured escape, not a hypothetical: the naive `sudo unshare -n sudo -u runner` form, `systemd-run -p PrivateNetwork=yes`, and a uid-matched firewall rule all leaked on a hosted runner (through `sudo`, the docker socket, and the local DNS stub respectively). Unprivileged `bwrap` fails outright because the runner image restricts user namespaces. Measured overhead is 3–9 seconds.

- **Shared helper.** The wrapper is ecosystem-agnostic and lives in `lib/`, so other build types can adopt it.
- **macOS binary targets** use `sandbox-exec` with the profile below, which blocked every network, DNS, and out-of-process probe (`sudo`, `launchctl`, `osascript`) on `macos-15` while keeping loopback tests working. The three localhost rules must stay separate: the obvious single `(allow network* (local ip "localhost:*"))` rule leaks raw UDP, and with it DNS. This is a weaker boundary than the Linux namespace — a deprecated interface, allow-by-default, with every localhost service on the runner reachable — so treat it as egress blocking, not containment.
- **Windows binary targets** get `--offline` and no isolation. There is no equivalent on hosted runners.
- **Compiling is sandboxed by default.** Across 45 real projects and native-dependency probes, 41 built and compiled their tests inside the sandbox. The four that did not all have build scripts that download: `v8`, `ort`, and `skia-safe` fetch prebuilt libraries, and helix fetches tree-sitter grammars. openssl (system and vendored), ring, aws-lc-rs, rustls, rusqlite, git2, zstd, prost-build, pyo3, bindgen, jemalloc, and rdkafka all built offline. `offline-build: disabled` is the opt-out, also needed on self-hosted runners without `sudo`.
- **Running tests is not sandboxed by default.** Tests are compiled in the sandbox and executed outside it. Of the projects that built, about one in ten had tests that failed only because of the sandbox — tests that reach the network (reqwest, cargo-binstall) or read an environment variable the scrub removed (`XDG_RUNTIME_DIR` for just). The `checks` job produces no artifact and holds no credential, so the exposure is exfiltration of the source, which matters for private repos; `offline-tests: enabled` closes it.
- **Environment.** The scrub passes `HOME`, `CARGO_HOME`, `RUSTUP_HOME`, `PATH`, `LANG`, `TERM`, `USER`, and `LOGNAME` through unchanged, plus any names the adopter lists in a `build-env` input.

macOS profile:

```
(version 1)(allow default)(deny network*)
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (remote ip "localhost:*"))
```

## Open questions

- **System prerequisites.** The breakage sample ran with `protoc`, `cmake`, `libclang`, and OpenSSL headers preinstalled, so it does not measure how often adopters need a setup step.
- **Windows targets (#915).** Not supported. `cargo auditable build` works on `windows-2025`, but the first helper to run, `lib/download_verify.sh`, rejects a correct download: `sha256sum` prefixes the digest with a backslash when the path holds one, as `RUNNER_TEMP` does there. That is a small fix (hash from stdin). It is deferred because `.zip` and `.exe` handling and every other helper are untested under Git Bash.
- **`requiredLevels` in CEL.** Unproven until a policy test exists.
- **crates.io API rate policy.** The one-request-per-second figure comes from a summary of [crates.io/data-access](https://crates.io/data-access), not the page itself; confirm before sizing the publishing-regression check.
- **Sandbox on self-hosted runners.** The wrapper assumes passwordless `sudo`. Without it the job fails closed and the adopter must opt out.

## Evidence

Runs in [`TomHennen/wrangle-agent-playground`](https://github.com/TomHennen/wrangle-agent-playground), 2026-11-27 to 2026-11-30:

| Question | Result | Run |
|---|---|---|
| Is `cargo package` byte-deterministic across jobs? | Yes across Linux x86-64, Linux arm64, and macOS; verify and `--no-verify` agree; `cargo publish --dry-run` agrees. No on Windows. | [46004694147](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46004694147), branch `exp/rust-determinism` |
| Which sandbox holds against a hostile `build.rs`? | `unshare` + `setpriv` as specified; Docker `--network none` also holds. `systemd-run` and a uid firewall leak. | [46005463988](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46005463988), branch `exp/rust-sandbox` |
| Does split packaging work for workspace members? Does a generated lockfile reproduce? Are digests stable across Cargo versions? | Yes; yes, when the second job reuses the lockfile embedded in the `.crate`; no. | [46027020932](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46027020932), [46027349841](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46027349841), branch `exp/rust-pkg2` |
| Is there a macOS profile that blocks egress but keeps localhost? Does the syft adapter read auditable binaries? | Yes, with split localhost rules; yes, unchanged. | [46028138803](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46028138803), [46027057472](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46027057472), branch `exp/rust-bin` |
| How many real projects break under the sandbox? | Build: 4 of 45, all downloading build scripts. Test runs: about one in ten of the rest. `cargo package --offline`: 7 of 15 libraries, sandbox or not. | [46014779336](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46014779336), branch `exp/rust-breakage` |
| Can a workflow read another public repo's attestations? | Yes, with the default token or none. | [46004392882](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46004392882), branch `exp/rust-attest` |
| Does `rustbin` release four native targets end to end, and do consumers reject a changed byte, another archive's URL, and another tag's URL? Do two calls on one path share a run and a release? Is a branch push that counts as a release event left unattested? Do the helper scripts run on `windows-2025`? | Yes; yes, all three; yes; yes; no — `lib/download_verify.sh` fails there. | [46262731559](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46262731559) (tag), [46262731288](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46262731288) (branch), [46234125490](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46234125490) (Windows), branch `exp/rust-bin-e2e` (2026-11-29) |
| Does `cargo publish` leave `target/package/<name>-<version>.crate` to compare after a real upload? | No. The upload was correct, and the gate that looked for that file failed. | [46325616582](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46325616582), branch `exp/rust-crate-publish` |
| Does the publish path work end to end against crates.io? | Yes: Trusted Publishing upload, index `cksum` equal to the attested digest, a consumer's `Cargo.lock` checksum verified against the attestation, and a second publish skipped with no token. | [46326800731](https://github.com/TomHennen/wrangle-agent-playground/actions/runs/46326800731), branch `exp/rust-crate-publish` |

Upstream sources:

- Cargo: [`cargo package`](https://doc.rust-lang.org/cargo/commands/cargo-package.html), [registry web API](https://doc.rust-lang.org/cargo/reference/registry-web-api.html), [Rust 1.100.0](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/) (`min-publish-age`).
- crates.io: [Trusted Publishing](https://crates.io/docs/trusted-publishing), [RFC 3691](https://rust-lang.github.io/rfcs/3691-trusted-publishing-cratesio.html), [`crates-io-auth-action`](https://github.com/rust-lang/crates-io-auth-action), [malicious-crate policy](https://blog.rust-lang.org/2026/02/13/crates.io-malicious-crate-update).
- Incidents: [arrayref](https://blog.rust-lang.org/2026/08/20/supply-chain-attack-on-arrayref/), [onering (RUSTSEC-2026-0175)](https://osv.dev/vulnerability/RUSTSEC-2026-0175).
- Tooling: [`cargo-auditable`](https://github.com/rust-secure-code/cargo-auditable), [cargo-vet CHANGELOG](https://github.com/mozilla/cargo-vet/blob/main/CHANGELOG.md), runner user-namespace restriction ([actions/runner-images#10443](https://github.com/actions/runner-images/issues/10443)).
