#!/bin/bash
# =============================================================================
# Build a minimal rootfs.ext4 for Firecracker MicroVMs
# Exports a Docker container's filesystem into an ext4 image.
#
# Usage:
#   ./build-rootfs.sh <language-group> [size_mb]
#
# Examples:
#   ./build-rootfs.sh base 512
#   ./build-rootfs.sh gcc 1024
#   ./build-rootfs.sh python 768
#   ./build-rootfs.sh jvm 1536
#   ./build-rootfs.sh all 4096
# =============================================================================
set -euo pipefail

LANG_GROUP="${1:?Usage: $0 <language-group> [size_mb]}"
SIZE_MB="${2:-1024}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUTPUT_DIR="${SCRIPT_DIR}/../images"
DOCKERFILE="${SCRIPT_DIR}/Dockerfile.${LANG_GROUP}"
AGENT_DIR="${SCRIPT_DIR}/../guest-agent"

mkdir -p "${OUTPUT_DIR}"

if [ ! -f "${DOCKERFILE}" ]; then
    echo "ERROR: ${DOCKERFILE} not found."
    echo "Available language groups:"
    ls "${SCRIPT_DIR}"/Dockerfile.* 2>/dev/null | sed 's/.*Dockerfile\./  /'
    exit 1
fi

IMAGE_TAG="vjudge-rootfs-${LANG_GROUP}"
ROOTFS_FILE="${OUTPUT_DIR}/rootfs-${LANG_GROUP}.ext4"
AGENT_BINARY=$(mktemp /tmp/vjudge-agent-XXXXXX)
AGENT_GO_VERSION=$(awk '/^go / { print $2; exit }' "${AGENT_DIR}/go.mod")
AGENT_GO_IMAGE_TAG="${AGENT_GO_VERSION%.*}"

cleanup() {
    docker rm -f "${CONTAINER_ID:-}" >/dev/null 2>&1 || true
    sudo umount "${MOUNT_DIR:-}" >/dev/null 2>&1 || true
    if [ -n "${MOUNT_DIR:-}" ]; then
        rmdir "${MOUNT_DIR}" >/dev/null 2>&1 || true
    fi
    sudo rm -f "${BUILD_EXT4:-}" "${AGENT_BINARY:-}" >/dev/null 2>&1 || rm -f "${BUILD_EXT4:-}" "${AGENT_BINARY:-}" || true
}

trap cleanup EXIT

echo "==> Building Docker image: ${IMAGE_TAG}"
docker build \
    -t "${IMAGE_TAG}" \
    -f "${DOCKERFILE}" \
    "${SCRIPT_DIR}"

echo "==> Building guest agent..."
docker run --rm \
    --user "$(id -u):$(id -g)" \
    -v "${AGENT_DIR}:/src" \
    -v "$(dirname "${AGENT_BINARY}"):/out" \
    -w /src \
    -e CGO_ENABLED=0 \
    -e GOOS=linux \
    -e GOARCH=amd64 \
    -e HOME=/tmp \
    -e GOCACHE=/tmp/go-build-cache \
    "golang:${AGENT_GO_IMAGE_TAG}" \
    /usr/local/go/bin/go build -o "/out/$(basename "${AGENT_BINARY}")" .

echo "==> Creating container and exporting filesystem..."
CONTAINER_ID=$(docker create "${IMAGE_TAG}" /bin/true)

echo "==> Creating ext4 image (${SIZE_MB}MB)..."
# Build on native Linux fs (/tmp) to avoid NTFS/WSL ext4 corruption,
# then copy the finished image to the output directory.
BUILD_EXT4=$(mktemp /tmp/rootfs-XXXXXX.ext4)
dd if=/dev/zero of="${BUILD_EXT4}" bs=1M count="${SIZE_MB}"
mkfs.ext4 "${BUILD_EXT4}"

MOUNT_DIR=$(mktemp -d)
sudo mount -o loop "${BUILD_EXT4}" "${MOUNT_DIR}"

echo "==> Extracting container filesystem..."
docker export "${CONTAINER_ID}" | sudo tar -xf - -C "${MOUNT_DIR}"

# Install the vsock guest agent (Go)
echo "==> Installing guest agent..."
if [ -f "${AGENT_BINARY}" ]; then
    sudo cp "${AGENT_BINARY}" "${MOUNT_DIR}/usr/local/bin/vjudge-agent"
    sudo chmod +x "${MOUNT_DIR}/usr/local/bin/vjudge-agent"
fi

# Install the init script
sudo cp "${SCRIPT_DIR}/init.sh" "${MOUNT_DIR}/init"
sudo chmod +x "${MOUNT_DIR}/init"

# Create working directories
sudo mkdir -p "${MOUNT_DIR}/sandbox/box"
sudo mkdir -p "${MOUNT_DIR}/sandbox/tmp"
sudo mkdir -p "${MOUNT_DIR}/sandbox/meta"

sudo umount "${MOUNT_DIR}"
rmdir "${MOUNT_DIR}"
MOUNT_DIR=""

echo "==> Copying to ${ROOTFS_FILE}..."
cp "${BUILD_EXT4}" "${ROOTFS_FILE}"
rm -f "${BUILD_EXT4}"
BUILD_EXT4=""

echo "==> Built rootfs: ${ROOTFS_FILE} (${SIZE_MB}MB)"
echo "==> Done."
