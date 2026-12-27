#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: ./scripts/visual_snapshots.sh <output-directory>" >&2
    exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$1"
mkdir -p "${OUT_DIR}"

echo "==> Building VisualSnapshotRunner (using production PureSnipCore HUD views)..."
swift build --package-path "${ROOT_DIR}" -c debug --product VisualSnapshotRunner
BIN_DIR="$(swift build --package-path "${ROOT_DIR}" -c debug --show-bin-path)"
RUNNER="${BIN_DIR}/VisualSnapshotRunner"

echo "==> Running production offscreen visual snapshot & layout audit..."
"${RUNNER}" "${OUT_DIR}"

echo "==> Verifying rendered PNG artifacts in ${OUT_DIR}..."
for f in toolbar-window-light.png toolbar-window-dark.png toolbar-region-light.png scroll-panel-dark.png toast-hud.png layout-audit.json; do
    if [[ ! -s "${OUT_DIR}/${f}" ]]; then
        echo "ERROR: Missing or empty visual artifact: ${OUT_DIR}/${f}" >&2
        exit 1
    fi
done
echo "==> Visual snapshot gate PASSED."
