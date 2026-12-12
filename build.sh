#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="$ROOT_DIR/bin"
mkdir -p "$BIN_DIR"

echo "Building mac-mosaic native Swift tools..."
swiftc -O "$ROOT_DIR/scripts/extract_tracks.swift" -o "$BIN_DIR/extract_tracks"
swiftc -O "$ROOT_DIR/scripts/render_mosaic.swift" -o "$BIN_DIR/render_mosaic"
swiftc -O "$ROOT_DIR/scripts/ocr_image.swift" -o "$BIN_DIR/ocr_image"

echo "Done! Binaries written to: $BIN_DIR"
ls -lh "$BIN_DIR"
