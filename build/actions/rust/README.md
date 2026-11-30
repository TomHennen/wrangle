# Wrangle Build Rust

Wrangle packages your crate into the exact `.crate` crates.io will serve, tests it, generates an SBOM, produces SLSA Build L3 provenance, and publishes to crates.io via Trusted Publishing — no API tokens in your repo. The digest wrangle attests is the `checksum` your users' `Cargo.lock` already records, so they can check any locked version against a signed VSA.

One wrinkle is crates.io's, not wrangle's: the publish step must live in *your* workflow, because crates.io matches the calling workflow's filename. The example wires it — see [Your publish job](#your-publish-job).

This README covers the `crate` build type (libraries published to crates.io). Release binaries (`rustbin`) are designed in [`SPEC.md`](./SPEC.md) and not shipped yet.

## Quick start

Copy [`build_crate.yml`](../../../gh_workflow_examples/build_crate.yml) into `.github/workflows/`. It wires the permissions, the build call, and the publish job — most adopters only need to set `path`:

```yaml
jobs:
  build:
    permissions:
      contents: write         # the .crate and its signed bundle are attached to the release on tags
      id-token: write         # Sigstore keyless signing
      attestations: write     # GitHub-issued SLSA provenance
      actions: read           # source scan
      security-events: write  # scan findings -> Security tab
    uses: TomHennen/wrangle/.github/workflows/build_and_publish_crate.yml@v0.4.2 # zizmor: ignore[unpinned-uses] - immutable
    with:
      path: "."
      release-events: tag-only   # only tag pushes publish

  publish:
    # ... see the example: gates on should-release, then calls actions/publish-crate
```

## Before first use

These steps set up [crates.io Trusted Publishing](https://crates.io/docs/trusted-publishing): CI publishes via OIDC, so no token ever lives in your repo.

1. **Publish the first version by hand.** crates.io only accepts Trusted Publishing for a crate that already exists.
2. **Add a Trusted Publisher** in the crate's settings: your repo, the workflow filename (`build_crate.yml`), and the environment the publish job names (`crates-io` in the example).
3. **Turn on "Trusted Publishing only"** for the crate. A stolen or leftover API token can otherwise publish without ever touching your CI.
4. **Publish from `push`, `release`, or `workflow_dispatch` triggers.** crates.io refuses the others.

## What you get

- **The published bytes are the built bytes.** wrangle attests the `.crate` digest, and the publish job proves crates.io serves exactly that digest.
- **Tests in their own job** — `cargo fmt --check` and `cargo test` run with read-only permissions, apart from the job that packages.
- **A build that proves the crate compiles from the files it ships**, in a job that holds no credential. Dependencies are fetched first; the compile runs with Cargo offline.
- **Source scan** built in — vulnerable dependencies (OSV), unsafe workflow patterns (Zizmor), and more ([details](../../../actions/scan/README.md)); a load-bearing finding blocks publish.
- **An SPDX SBOM, scan findings, and the signed bundle** in one `crate-metadata-<sn>` workflow artifact ([what's in it](../../../docs/metadata_layout.md)).
- **SLSA Build L3 provenance** ([the requirements it meets](../../../docs/REQUIREMENTS_MAPPING.md)) and a signed VSA.
- **Release assets on tag pushes** — the `.crate` and its `<crate>.intoto.jsonl` bundle (signed VSA + provenance), plus a `crate-metadata-<sn>.zip` with the SBOM + scan results.

## Your publish job

Publishing happens in your workflow, so two things there are load-bearing — both already wired in the example:

1. **Gate on `should-release`**, so you publish only on release events:

   ```yaml
   publish:
     if: ${{ needs.build.outputs.should-release == 'true' }}
     needs: [build]
   ```

2. **Publish with [`actions/publish-crate`](../../../actions/publish-crate/action.yml)**, and nothing else in the job. It verifies the built `.crate` against wrangle's signed VSA, repackages the same commit to the identical digest before any crates.io token exists, publishes, and then confirms crates.io recorded that digest. Nothing in the job compiles, so no dependency code runs while the token is live.

   ```yaml
   - uses: TomHennen/wrangle/actions/publish-crate@v0.4.2 # zizmor: ignore[unpinned-uses] - immutable
     with:
       dist-artifact-name: ${{ needs.build.outputs.dist-artifact-name }}
       resource-uri: ${{ needs.build.outputs.resource-uri }}
       toolchain: ${{ needs.build.outputs.toolchain }}
       ref: ${{ needs.build.outputs.commit }}
   ```

   Set `dry-run: "true"` to run everything up to the repackaging check and stop before a token is requested.

Re-running is safe: when crates.io already serves the version with the verified digest, the action skips the token and the upload and succeeds; with any other digest it fails without uploading.

If the last check finds crates.io serving a different digest, the version is already published: the action says so and tells you to `cargo yank` it. If it cannot see the version in the index at all, it fails without that advice — re-run the job.

## Good to know

- **Commit your `Cargo.lock`** for reviewable dependency changes. Without one, wrangle resolves a lockfile for the run, skipping versions published in the last 7 days; it is not part of your source, so the provenance does not cover it.
- **Pin your toolchain** in `rust-toolchain.toml`. `.crate` bytes differ between Cargo versions; wrangle records the version that packaged the crate and the publish job uses the same one. The build fails on anything but a released (`X.Y.Z`) toolchain.
- **Workspaces:** `path` is the workspace root (where `Cargo.lock` lives); pick one member with `package`. Each call builds one crate — chain calls in dependency order for a multi-crate release.
- **A dirty tree fails the build.** wrangle never passes `--allow-dirty`, so a file your build generates into the source tree before packaging stops the run instead of silently changing the digest.
- **`release-events`** (default: `non-pull-request`; the example sets `tag-only`) controls when release-time actions run and what `should-release` reports — see [`docs/SPEC.md`](../../../docs/SPEC.md) "Release-events gating".
- **Caches** are used on PR builds and off on release builds.
- **Workflow inputs and outputs** are documented in [`build_and_publish_crate.yml`](../../../.github/workflows/build_and_publish_crate.yml) itself.
- **Enable Dependabot too** — copy [`dependabot.yml`](../../../gh_workflow_examples/dependabot.yml) to `.github/` and add a `cargo` entry.

## Verifying what you shipped

The VSA is posted to your repo's GitHub attestation store, keyed by the `.crate` digest — the `checksum` in a consumer's `Cargo.lock`. A consumer verifies a locked version with no download ([ampel](https://github.com/carabiner-dev/ampel) ≥ v1.3.0):

```bash
ampel verify --subject sha256:<checksum from Cargo.lock> \
  --policy git+https://github.com/TomHennen/wrangle@v0.4.2#policies/wrangle-vsa-consumer-v1.hjson \
  --collector github:<your-org>/<your-repo> \
  --context expectedResourceUri:pkg:cargo/<name>@<version> \
  --context sourceRepo:https://github.com/<your-org>/<your-repo>
```

See the [artifact verification guide](../../../docs/verifying_artifacts.md) for the release-asset path, an equivalent cosign recipe, and the full trust model.

## Further reading

- [`SPEC.md`](./SPEC.md) — the design: job graph, publish gate, SLSA Build L3 evaluation, known limitations.
- [`docs/verifying_artifacts.md`](../../../docs/verifying_artifacts.md) — consumer verification.
- [crates.io Trusted Publishing](https://crates.io/docs/trusted-publishing) — the underlying publish mechanism.
