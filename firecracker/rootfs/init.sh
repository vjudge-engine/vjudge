#!/bin/sh
# =============================================================================
# MicroVM init script — runs as PID 1 inside the Firecracker guest.
# Starts the vjudge-agent which communicates with the host via vsock.
# =============================================================================
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mount -t tmpfs tmpfs /tmp

# Set hostname
hostname vjudge-vm

# Start the guest agent (listens on vsock CID=3, port=5000)
exec /usr/local/bin/vjudge-agent
