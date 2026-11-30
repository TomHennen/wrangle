#!/bin/bash
# The rustbin target table: each supported target triple and the GitHub-hosted
# runner that builds it natively.
#
# Usage: build/actions/rust/bin/targets.sh matrix <targets>                      writes matrix and targets to $GITHUB_OUTPUT
#        build/actions/rust/bin/targets.sh names <path> <package> <bin>          writes the call's artifact names to $GITHUB_OUTPUT
#        build/actions/rust/bin/targets.sh cell <path> <package> <bin> <target>  writes cell-artifact to $GITHUB_OUTPUT

set -euo pipefail
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/shortname.sh
source "$SCRIPT_DIR/../../../../lib/shortname.sh"

# Linux cells build on the oldest hosted image so binaries need only its glibc.
target_runner() {
    case "$1" in
        x86_64-unknown-linux-gnu)  printf 'ubuntu-22.04\n' ;;
        aarch64-unknown-linux-gnu) printf 'ubuntu-22.04-arm\n' ;;
        aarch64-apple-darwin)      printf 'macos-15\n' ;;
        x86_64-apple-darwin)       printf 'macos-15-intel\n' ;;
        *)
            printf 'Error: unsupported target: %s\n' "$1" >&2
            printf 'Supported: x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu aarch64-apple-darwin x86_64-apple-darwin\n' >&2
            return 1
            ;;
    esac
}

# Namespaces one call's artifacts by its path, package, and bin inputs, so two
# calls on one workspace do not share a name.
rustbin_shortname() {
    local part out=""
    if [[ ! "$2" =~ ^([A-Za-z0-9_][A-Za-z0-9_-]*)?$ || ! "$3" =~ ^([A-Za-z0-9_][A-Za-z0-9_-]*)?$ ]]; then
        printf 'Error: invalid package or bin name: %s %s\n' "$2" "$3" >&2
        return 1
    fi
    for part in "$(derive_shortname "$1")" "$2" "$3"; do
        [[ -z "$part" ]] || out+="${out:+-}$part"
    done
    printf '%s\n' "$out"
}

# The per-cell workflow artifact collect reads back by exact name.
cell_artifact_name() {
    local shortname="$1" target="$2"
    printf '%s-%s\n' "$(artifact_name internal-rustbin-cell "$shortname")" "$target"
}

emit_matrix() {
    local target runner seen=" " include="[]"
    local -a targets
    if [[ ! "$1" =~ ^[a-z0-9_-]+(\ [a-z0-9_-]+)*$ ]]; then
        printf 'Error: targets must be target triples separated by single spaces, got: %s\n' "${1:-<empty>}" >&2
        return 1
    fi
    read -r -a targets <<<"$1"
    for target in "${targets[@]}"; do
        runner="$(target_runner "$target")"
        if [[ "$seen" == *" $target "* ]]; then
            printf 'Error: target listed twice: %s\n' "$target" >&2
            return 1
        fi
        seen+="$target "
        include="$(jq -c --arg t "$target" --arg r "$runner" '. + [{target: $t, runner: $r}]' <<<"$include")"
    done
    {
        printf 'matrix=%s\n' "$(jq -c '{include: .}' <<<"$include")"
        printf 'targets=%s\n' "${targets[*]}"
    } >> "$GITHUB_OUTPUT"
}

main() {
    case "${1:-}" in
        matrix)
            [[ $# -eq 2 ]] || { printf 'Usage: %s matrix <targets>\n' "$0" >&2; exit 1; }
            emit_matrix "$2"
            ;;
        names)
            [[ $# -eq 4 ]] || { printf 'Usage: %s names <path> <package> <bin>\n' "$0" >&2; exit 1; }
            local shortname
            shortname="$(rustbin_shortname "$2" "$3" "$4")"
            "$SCRIPT_DIR/../../../../lib/derive_names.sh" rustbin "$shortname"
            ;;
        cell)
            [[ $# -eq 5 ]] || { printf 'Usage: %s cell <path> <package> <bin> <target>\n' "$0" >&2; exit 1; }
            local shortname
            target_runner "$5" >/dev/null
            shortname="$(rustbin_shortname "$2" "$3" "$4")"
            printf 'cell-artifact=%s\n' "$(cell_artifact_name "$shortname" "$5")" >> "$GITHUB_OUTPUT"
            ;;
        *)
            printf 'Usage: %s <matrix|names|cell> ...\n' "$0" >&2
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
