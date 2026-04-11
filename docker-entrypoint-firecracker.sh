#!/bin/bash
# Entrypoint wrapper for Firecracker worker containers.
# Fixes /dev/kvm permissions so the vjudge user can launch MicroVMs.
# The KVM device group ID varies across hosts (e.g., 993 on Docker Desktop,
# 108 on Ubuntu), so we must fix it at runtime.

if [ -e /dev/kvm ]; then
  sudo chmod 666 /dev/kvm
fi

# Ensure the persistent snapshot volume is writable by judge0 (UID 1000).
# Docker creates named volumes as root; we fix ownership once at startup.
SNAP_DISK_DIR="${FIRECRACKER_SNAPSHOT_DISK_DIR:-/opt/firecracker/snapshots}"
if [ -d "$SNAP_DISK_DIR" ]; then
  sudo chown -R judge0: "$SNAP_DISK_DIR"
fi

# Ensure the per-VM rootfs volume is writable by judge0 (UID 1000).
VM_ROOTFS_DIR="${FIRECRACKER_VM_ROOTFS_DIR:-/opt/firecracker/vm-rootfs}"
sudo mkdir -p "$VM_ROOTFS_DIR"
sudo chown -R judge0: "$VM_ROOTFS_DIR"

# Pre-warm Firecracker snapshots before starting Resque workers.
# This runs one cold boot per language group and saves a snapshot so that
# every subsequent submission restores in ~150ms instead of 8s.
# Skipped automatically if SANDBOX_BACKEND != firecracker or if /dev/kvm
# is absent (e.g. CI environments without KVM).
source /api/scripts/load-config

if [ "${SANDBOX_BACKEND}" = "firecracker" ] && [ -e /dev/kvm ]; then
  echo "[prewarm] Pre-warming Firecracker snapshots..."
  mkdir -p "${FIRECRACKER_SNAPSHOT_DIR:-/tmp/firecracker-snapshots}"
  mkdir -p "${FIRECRACKER_WORKDIR:-/tmp/firecracker-vms}"

  cd /api && rails runner "
    rootfs_dir = ENV.fetch('FIRECRACKER_ROOTFS_DIR', '/opt/firecracker/rootfs')

    groups = Dir.glob(File.join(rootfs_dir, 'rootfs-*.ext4')).map do |f|
      File.basename(f, '.ext4').sub('rootfs-', '')
    end

    if groups.empty?
      puts '[prewarm] No rootfs images found for configured groups, skipping.'
    else
      groups.each do |group|
        begin
          created = SandboxRunner::Firecracker.create_snapshot(group)
          puts \"[prewarm] #{group}: #{created ? 'snapshot created' : 'already exists'}\"
        rescue => e
          puts \"[prewarm] #{group}: FAILED - #{e.message}\"
          puts e.backtrace.first(3).join(\"\n\")
        end
      end
    end
  "
  echo "[prewarm] Snapshot pre-warm complete."
fi

exec /api/docker-entrypoint.sh "$@"
