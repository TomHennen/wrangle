#!/bin/bash
set -euo pipefail
set -f  # disable globbing — adapter walks adopter-controlled paths

# cargo-lock-check adapter for wrangle.
#
# Usage: adapter.sh <src_dir> <output_dir>
# Exit: 0 = no findings, 1 = findings found, 2 = tool error

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/sarif_adapter_exit.sh
source "$SCRIPT_DIR/../../lib/sarif_adapter_exit.sh" || exit 2

if [[ $# -ne 2 ]]; then
    printf 'Usage: adapter.sh <src_dir> <output_dir>\n' >&2
    exit 2
fi

SRC_DIR="$1"
OUTPUT_DIR="$2"

if [[ ! -d "$SRC_DIR" ]]; then
    printf 'wrangle/cargo-lock-check: source directory does not exist: %s\n' "$SRC_DIR" >&2
    exit 2
fi

if [[ ! -d "$OUTPUT_DIR" ]]; then
    printf 'wrangle/cargo-lock-check: output directory does not exist: %s\n' "$OUTPUT_DIR" >&2
    exit 2
fi

if ! command -v cargo-lock-check >/dev/null 2>&1; then
    printf 'wrangle/cargo-lock-check: cargo-lock-check binary not on PATH (built from tools/go.mod)\n' >&2
    exit 2
fi

SARIF_FILE="${OUTPUT_DIR}/output.sarif"

check_exit=0
cargo-lock-check "$SRC_DIR" "$SARIF_FILE" || check_exit=$?
if [[ "$check_exit" -ne 0 ]]; then
    printf 'wrangle/cargo-lock-check: check failed (exit %d)\n' "$check_exit" >&2
    exit 2
fi

wrangle_sarif_adapter_exit 'wrangle/cargo-lock-check' "$SARIF_FILE"
