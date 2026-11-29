#!/bin/bash
# Merges the per-target build cells into <dist_dir>: one archive per target
# plus checksums.txt. Extracts each archive's binary into <bins_dir>/<target>/
# for the SBOM. Runs nothing from the cells. Writes dist-files (a JSON array of
# the archive names) to $GITHUB_OUTPUT.
#
# Usage: build/actions/rust/bin/collect/collect.sh <cells_dir> <targets> <shortname> <dist_dir> <bins_dir>

set -euo pipefail
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=build/actions/rust/bin/targets.sh
source "$SCRIPT_DIR/../targets.sh"

# Prints the one regular file directly under <dir> named *<suffix>.
only_file() {
    local dir="$1" suffix="$2" found
    found="$(find "$dir" -maxdepth 1 -type f -name "*$suffix" | sort)" || return 1
    if [[ -z "$found" || "$found" == *$'\n'* ]]; then
        printf 'Error: expected exactly one *%s in %s, found: %s\n' "$suffix" "$dir" "${found:-none}" >&2
        return 1
    fi
    printf '%s\n' "$found"
}

# Writes the archive's single member to <out_dir>/<member> without unpacking
# the archive onto disk.
extract_binary() {
    local archive="$1" out_dir="$2" members listing
    members="$(tar -tzf "$archive")" || return 1
    if [[ ! "$members" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]]; then
        printf 'Error: %s must hold exactly one plainly named file, found: %s\n' "${archive##*/}" "${members:-none}" >&2
        return 1
    fi
    # A symlink or other special member extracts to nothing.
    listing="$(tar -tvzf "$archive")" || return 1
    if [[ "$listing" != -* ]]; then
        printf 'Error: the member of %s is not a regular file\n' "${archive##*/}" >&2
        return 1
    fi
    mkdir -p "$out_dir"
    tar -xzOf "$archive" "$members" > "$out_dir/$members"
    if [[ ! -s "$out_dir/$members" ]]; then
        printf 'Error: the member of %s is empty\n' "${archive##*/}" >&2
        return 1
    fi
}

main() {
    if [[ $# -ne 5 ]]; then
        printf 'Usage: %s <cells_dir> <targets> <shortname> <dist_dir> <bins_dir>\n' "$0" >&2
        exit 1
    fi
    local cells_dir="$1" shortname="$3" dist_dir="$4" bins_dir="$5"
    local -a targets names=()
    read -r -a targets <<<"$2"
    if [[ "${#targets[@]}" -eq 0 ]]; then
        printf 'Error: no targets to collect\n' >&2
        exit 1
    fi

    mkdir -p "$dist_dir"
    local target cell archive name
    for target in "${targets[@]}"; do
        target_runner "$target" >/dev/null
        cell="$cells_dir/$(cell_artifact_name "$shortname" "$target")"
        if [[ ! -d "$cell" ]]; then
            printf 'Error: no build cell for %s at %s\n' "$target" "$cell" >&2
            exit 1
        fi
        archive="$(only_file "$cell" "-$target.tar.gz")"
        name="${archive##*/}"
        if [[ ! "$name" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ || -e "$dist_dir/$name" ]]; then
            printf 'Error: refusing archive name %s\n' "$name" >&2
            exit 1
        fi
        cp "$archive" "$dist_dir/$name"
        extract_binary "$dist_dir/$name" "$bins_dir/$target"
        names+=("$name")
    done

    ( cd "$dist_dir" && sha256sum "${names[@]}" ) > "$dist_dir/checksums.txt"
    printf 'dist-files=%s\n' "$(printf '%s\n' "${names[@]}" | jq -R . | jq -cs .)" >> "$GITHUB_OUTPUT"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
