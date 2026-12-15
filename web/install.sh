#!/bin/zsh
set -euo pipefail

REPO="07rjain/usagebar"
ASSET="UsageBar-macOS-arm64.zip"
BASE_URL="https://github.com/${REPO}/releases/latest/download"
INSTALL_DIR="$HOME/Applications"
APP_NAME="UsageBar.app"

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "Error: UsageBar currently requires macOS 14+ on Apple Silicon (arm64)." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/usagebar-install.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Downloading UsageBar (${ASSET})..."
curl -fsSL "${BASE_URL}/${ASSET}" -o "${TMP_DIR}/${ASSET}"
curl -fsSL "${BASE_URL}/SHA256SUMS.txt" -o "${TMP_DIR}/SHA256SUMS.txt"

echo "==> Verifying SHA-256 checksum..."
EXPECTED="$(grep "${ASSET}" "${TMP_DIR}/SHA256SUMS.txt" | awk '{print $1}')"
ACTUAL="$(shasum -a 256 "${TMP_DIR}/${ASSET}" | awk '{print $1}')"
if [[ -z "$EXPECTED" || "$EXPECTED" != "$ACTUAL" ]]; then
  echo "Error: Checksum mismatch! Expected ${EXPECTED}, got ${ACTUAL}" >&2
  exit 1
fi

echo "==> Extracting ${APP_NAME}..."
ditto -x -k "${TMP_DIR}/${ASSET}" "${TMP_DIR}/extracted"

pkill -x UsageBar 2>/dev/null || true
sleep 0.2

mkdir -p "${INSTALL_DIR}"
rm -rf "${INSTALL_DIR}/${APP_NAME}"
mv "${TMP_DIR}/extracted/${APP_NAME}" "${INSTALL_DIR}/${APP_NAME}"
xattr -dr com.apple.quarantine "${INSTALL_DIR}/${APP_NAME}" 2>/dev/null || true
codesign --verify --deep --strict "${INSTALL_DIR}/${APP_NAME}"

echo "==> Launching UsageBar from ${INSTALL_DIR}/${APP_NAME}..."
open "${INSTALL_DIR}/${APP_NAME}"
echo "Done! Look for the gauge icon in your macOS menu bar."
