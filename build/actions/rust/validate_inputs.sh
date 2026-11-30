#!/bin/bash
# Validates the inputs shared by the rust composites.
#
# Usage: build/actions/rust/validate_inputs.sh <path> <package> <cache> [<lockfile: required|optional>]

set -euo pipefail
set -f

if [[ $# -lt 3 || $# -gt 4 ]]; then
    printf 'Usage: %s <path> <package> <cache> [required|optional]\n' "$0" >&2
    exit 1
fi

INPUT_PATH="$1"
INPUT_PACKAGE="$2"
INPUT_CACHE="$3"
LOCKFILE="${4:-required}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ ! "$INPUT_CACHE" =~ ^(enabled|disabled)$ ]]; then
    printf 'Error: invalid cache value: %s (expected "enabled" or "disabled")\n' "$INPUT_CACHE" >&2
    exit 1
fi

"$SCRIPT_DIR/../../../lib/validate_path.sh" "$INPUT_PATH"

if [[ ! "$INPUT_PACKAGE" =~ ^([A-Za-z0-9_][A-Za-z0-9_-]*)?$ ]]; then
    printf 'Error: invalid package name: %s\n' "$INPUT_PACKAGE" >&2
    exit 1
fi

if [[ ! -f "$INPUT_PATH/Cargo.toml" ]]; then
    printf 'Error: no Cargo.toml found in %s\n' "$INPUT_PATH" >&2
    exit 1
fi

# --locked does not fail when Cargo.lock is absent; Cargo resolves a fresh one.
if [[ "$LOCKFILE" == "required" && ! -f "$INPUT_PATH/Cargo.lock" ]]; then
    printf 'Error: no Cargo.lock found in %s\n' "$INPUT_PATH" >&2
    printf 'Hint: path must be the directory holding the workspace Cargo.lock; pick a member with the package input.\n' >&2
    exit 1
fi
