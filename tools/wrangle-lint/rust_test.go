package main

import (
	"strings"
	"testing"
)

const cargoDependabot = cleanConfig + `  - package-ecosystem: "cargo"
    directory: "/"
    cooldown:
      default-days: 7
`

// Assembled so the repo-wide release-pin consistency grep does not read these
// fixtures as adopter-facing pins.
const wrangleWorkflows = "TomHennen/wrangle" + "/.github/workflows/"

const crateCaller = "on: push\njobs:\n  build:\n    uses: " + wrangleWorkflows + "build_and_publish_crate.yml@v1.0.0\n"

// The publish job the Rust build-type spec describes: mint, then upload
// without compiling.
const pavedPublish = crateCaller + `  publish:
    needs: build
    runs-on: ubuntu-latest
    environment: publish
    permissions:
      id-token: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: cargo package --no-verify --locked
      - uses: rust-lang/crates-io-auth-action@3268eb413133e2960fa4ae0e963ca76380c54cd9 # v1.0.6
        id: auth
      - run: cargo publish --no-verify --locked
        env:
          CARGO_REGISTRY_TOKEN: ${{ steps.auth.outputs.token }}
`

func publishJob(steps string) string {
	return "on: push\njobs:\n  publish:\n    runs-on: ubuntu-latest\n    steps:\n" + steps
}

const mint = "      - uses: rust-lang/crates-io-auth-action@v1\n        id: auth\n"

func TestRustRules(t *testing.T) {
	cases := []struct {
		name     string
		config   string
		workflow string
		want     string // comma-joined WL007/WL008 findings expected
	}{
		{name: "paved path is clean", config: cargoDependabot, workflow: pavedPublish},
		{name: "WL007 crate workflow without a cargo entry", config: cleanConfig, workflow: crateCaller, want: "WL007"},
		{name: "WL007 rustbin workflow, SHA-pinned, in a fork", config: cleanConfig,
			workflow: "on: push\njobs:\n  b:\n    uses: fork/" + "wrangle/.github/workflows/build_and_publish_rustbin.yml@3d3c42e5aac5ba805825da76410c181273ba90b1\n",
			want:     "WL007"},
		{name: "WL007 quiet for other wrangle build types", config: cleanConfig,
			workflow: "on: push\njobs:\n  b:\n    uses: " + wrangleWorkflows + "build_and_publish_go.yml@v1.0.0\n"},
		{name: "WL007 suppressible", workflow: crateCaller,
			config: strings.Replace(cleanConfig, "  - package", "  # wrangle-lint: ignore WL007 -- Renovate bumps Cargo.lock\n  - package", 1)},

		{name: "WL008 cargo test beside the auth action", config: cleanConfig,
			workflow: publishJob(mint + "      - run: cargo test --locked\n"), want: "WL008"},
		{name: "WL008 verifying cargo publish", config: cleanConfig,
			workflow: publishJob(mint + "      - run: |\n          set -e\n          cargo publish --locked\n"), want: "WL008"},
		{name: "WL008 token from a repository secret, step env", config: cleanConfig,
			workflow: publishJob("      - run: cargo build --release && cargo publish --no-verify\n        env:\n          CARGO_REGISTRY_TOKEN: ${{ secrets.CRATES_IO }}\n"),
			want:     "WL008"},
		{name: "WL008 secret passed on the command line", config: cleanConfig,
			workflow: publishJob("      - run: cargo +stable clippy\n      - run: cargo publish --no-verify --token ${{ secrets.CARGO_REGISTRY_TOKEN }}\n"),
			want:     "WL008"},
		{name: "WL008 workflow-level token env reaches every job", config: cleanConfig,
			workflow: "on: push\nenv:\n  CARGO_REGISTRY_TOKEN: ${{ secrets.T }}\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: cargo check\n",
			want:     "WL008"},
		{name: "WL008 rust-cache", config: cleanConfig,
			workflow: publishJob(mint + "      - uses: Swatinem/rust-cache@v2\n      - run: cargo publish --no-verify\n"), want: "WL008"},
		{name: "WL008 actions/cache over CARGO_HOME", config: cleanConfig,
			workflow: publishJob(mint + "      - uses: actions/cache@v4\n        with:\n          path: |\n            ~/.cargo/registry\n            target\n          key: k\n"),
			want:     "WL008"},
		{name: "WL008 setup-rust-toolchain caches by default", config: cleanConfig,
			workflow: publishJob(mint + "      - uses: actions-rust-lang/setup-rust-toolchain@v1\n"), want: "WL008"},
		{name: "WL008 one finding per offending step", config: cleanConfig,
			workflow: publishJob(mint + "      - run: cargo build\n      - run: cargo test\n"), want: "WL008,WL008"},
		{name: "WL008 suppressible on the step", config: cleanConfig,
			workflow: publishJob(mint + "      # wrangle-lint: ignore WL008 -- no dependencies\n      - run: cargo test\n")},

		{name: "WL008 cargo package without --no-verify", config: cleanConfig,
			workflow: publishJob(mint + "      - run: cargo package --locked\n"), want: "WL008"},
		{name: "WL008 subcommands outside the allowlist", config: cleanConfig,
			workflow: publishJob(mint + "      - run: cargo install cargo-release\n      - run: cargo run --bin gen\n      - run: cargo doc\n" +
				"      - run: cargo bench\n      - run: cargo nextest run\n      - run: cargo release publish --execute\n      - run: cargo auditable build\n"),
			want: "WL008,WL008,WL008,WL008,WL008,WL008,WL008"},
		{name: "WL008 cargo behind shell syntax", config: cleanConfig,
			workflow: publishJob(mint + "      - run: if cargo build; then echo ok; fi\n      - run: (cd crate && cargo test)\n" +
				"      - run: '! cargo test'\n      - run: true && cargo check\n      - run: out=$(cargo build 2>&1)\n"),
			want: "WL008,WL008,WL008,WL008,WL008"},
		{name: "WL008 cargo in a case arm, sh -c, and rustup run", config: cleanConfig,
			workflow: publishJob(mint + "      - run: |\n          case \"$MODE\" in\n            a) cargo test ;;\n            *) true ;;\n          esac\n" +
				"      - run: bash -c \"cargo test\"\n      - run: sh -euc 'cd crate && cargo build'\n" +
				"      - run: rustup run stable cargo test\n      - run: rustup run --install nightly cargo bench\n"),
			want: "WL008,WL008,WL008,WL008,WL008"},
		{name: "WL008 quiet: allowlisted commands behind the same forms", config: cleanConfig,
			workflow: publishJob(mint + "      - run: |\n          case \"$MODE\" in\n            a) cargo fmt --check ;;\n          esac\n" +
				"          bash -c \"cargo publish --no-verify\"\n          rustup run stable cargo metadata\n          rustup show\n")},
		{name: "WL008 token: --token with the adopter's secret name", config: cleanConfig,
			workflow: publishJob("      - run: cargo test\n      - run: cargo publish --no-verify --token ${{ secrets.CRATES_IO_TOKEN }}\n"),
			want:     "WL008"},
		{name: "WL008 token: cargo login", config: cleanConfig,
			workflow: publishJob("      - run: cargo build\n      - run: cargo login ${{ secrets.CRATES_TOKEN }}\n"), want: "WL008"},
		{name: "WL008 token: a job that publishes", config: cleanConfig,
			workflow: publishJob("      - run: cargo test\n      - run: cargo publish --no-verify\n"), want: "WL008"},
		{name: "WL008 token: CARGO_REGISTRIES_CRATES_IO_TOKEN", config: cleanConfig,
			workflow: publishJob("      - run: cargo test\n        env:\n          CARGO_REGISTRIES_CRATES_IO_TOKEN: ${{ secrets.T }}\n"),
			want:     "WL008"},
		{name: "WL008 token: alternate registry token at job level", config: cleanConfig,
			workflow: "on: push\njobs:\n  publish:\n    runs-on: ubuntu-latest\n    env:\n      CARGO_REGISTRIES_MY_REG_TOKEN: ${{ secrets.T }}\n    steps:\n      - run: cargo test\n",
			want:     "WL008"},
		{name: "WL008 quiet: dry-run publish holds no token", config: cleanConfig,
			workflow: "on: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: cargo test\n      - run: cargo publish --dry-run\n"},
		{name: "WL008 quiet: flag after an expression, version probes", config: cleanConfig,
			workflow: publishJob("      - run: |\n          cargo --version\n          cargo publish --token ${{ secrets.T }} --no-verify\n")},

		{name: "WL008 quiet: compiling in a job without the token", config: cleanConfig,
			workflow: "on: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: Swatinem/rust-cache@v2\n      - run: cargo test\n" +
				"  publish:\n    runs-on: ubuntu-latest\n    steps:\n" + mint + "      - run: cargo publish --no-verify\n"},
		{name: "WL008 quiet: setup-rust-toolchain with cache off", config: cleanConfig,
			workflow: publishJob(mint + "      - uses: actions-rust-lang/setup-rust-toolchain@v1\n        with:\n          cache: false\n")},
		{name: "WL008 quiet: non-compiling cargo commands and comments", config: cleanConfig,
			workflow: publishJob(mint + "      - run: |\n          # cargo test would compile\n          cargo fmt --check\n          cargo metadata --format-version 1\n          echo cargo build\n")},
		{name: "WL008 quiet: unrelated cache", config: cleanConfig,
			workflow: publishJob(mint + "      - uses: actions/cache@v4\n        with:\n          path: ~/.npm\n          key: k\n")},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ids := ruleIDs(t, writeRepo(t, map[string]string{
				".github/dependabot.yml":        tc.config,
				".github/workflows/release.yml": tc.workflow,
			}))
			var got []string
			for _, id := range ids {
				if id == "WL007" || id == "WL008" {
					got = append(got, id)
				}
			}
			if strings.Join(got, ",") != tc.want {
				t.Errorf("got %v, want %q (all findings: %v)", got, tc.want, ids)
			}
		})
	}
}

// WL008 does not depend on a Dependabot config being present.
func TestWL008WithoutDependabot(t *testing.T) {
	ids := ruleIDs(t, writeRepo(t, map[string]string{
		".github/workflows/release.yml": publishJob(mint + "      - run: cargo test\n"),
	}))
	if !has(ids, "WL008") || !has(ids, "WL001") {
		t.Errorf("want WL001 and WL008, got %v", ids)
	}
}
