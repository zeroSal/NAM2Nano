#!/usr/bin/env bash
# Lint the Swift sources with swift-format (.swift-format). Only the code rules count: layout findings
# (indentation, line breaks, spacing, line length) are ignored, because the code keeps its compact style.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

LAYOUT='\[(Indentation|AddLines|RemoveLine|Spacing|LineLength|TrailingComma|EndOfLineComment)\]'
findings="$(xcrun swift-format lint -r -p BringToNano Tools 2>&1 | grep -vE "$LAYOUT" || true)"
if [ -n "$findings" ]; then
    echo "$findings"
    exit 1
fi
echo "[v] swift-format: no findings"
