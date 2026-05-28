#!/bin/bash
# =============================================================================
# build-all-rootfs.sh — Build all Firecracker rootfs images at once.
#
# Usage:
#   sudo ./build-all-rootfs.sh
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "============================================"
echo "  Building ALL Firecracker rootfs images"
echo "============================================"

"${SCRIPT_DIR}/build-rootfs.sh" base   512
"${SCRIPT_DIR}/build-rootfs.sh" scripting 768
"${SCRIPT_DIR}/build-rootfs.sh" beam   1024
"${SCRIPT_DIR}/build-rootfs.sh" python 768
"${SCRIPT_DIR}/build-rootfs.sh" node   768
"${SCRIPT_DIR}/build-rootfs.sh" gcc    1024
"${SCRIPT_DIR}/build-rootfs.sh" jvm    1536
"${SCRIPT_DIR}/build-rootfs.sh" all    1536

echo ""
echo "============================================"
echo "  All rootfs images built successfully!"
echo "============================================"
ls -lh "${SCRIPT_DIR}/../images/"*.ext4
