#!/bin/bash

echo "Starting Sandbox (direct NsJail, no microVM) on port 2000..."

ROOTFS="${SANDBOX_ROOTFS:-/sandbox-rootfs}"

mkdir -p /sandbox_api /pkgs

if mount -o remount,rw /sys/fs/cgroup 2>/dev/null; then
    echo "[sandbox] Remounted cgroupfs as rw"
else
    echo "[sandbox] WARNING: could not remount cgroupfs rw - NsJail cgroup isolation may fail"
fi

mkdir -p /sys/fs/cgroup/init
echo "[sandbox] Draining root cgroup ($(wc -w < /sys/fs/cgroup/cgroup.procs 2>/dev/null || echo '?') procs) into init/..."
_root_procs=$(cat /sys/fs/cgroup/cgroup.procs 2>/dev/null || true)
for _pid in $_root_procs; do
    echo "$_pid" > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || true
done
_remaining=$(wc -w < /sys/fs/cgroup/cgroup.procs 2>/dev/null || echo "?")
echo "[sandbox] Root cgroup procs after drain: $_remaining"

if echo "+memory +pids" > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null; then
    echo "[sandbox] Enabled +memory +pids on root cgroup.subtree_control"
else
    echo "[sandbox] WARNING: could not enable controllers on root ($_remaining procs remain)"
fi

PROC_SUBMOUNTS=$(awk '$5 ~ /^\/proc\/./ {print $5}' /proc/self/mountinfo 2>/dev/null | sort -r)
if [ -n "$PROC_SUBMOUNTS" ]; then
    echo "[sandbox] Removing $(echo "$PROC_SUBMOUNTS" | wc -l) /proc submounts for fresh procfs support..."
    for mnt in $PROC_SUBMOUNTS; do
        umount "$mnt" 2>/dev/null || true
    done
    REMAINING=$(awk '$5 ~ /^\/proc\/./ {print $5}' /proc/self/mountinfo 2>/dev/null | wc -l)
    if [ "$REMAINING" -eq 0 ]; then
        echo "[sandbox] All /proc submounts removed"
    else
        echo "[sandbox] WARNING: $REMAINING /proc submounts remain"
    fi
else
    echo "[sandbox] No /proc submounts to remove"
fi

export SANDBOX_ROOTFS="$ROOTFS"

# VI-548 (fifthseason fork): stash a mount binary OUTSIDE /usr before entering
# the mount namespace. On Fedora /usr/sbin is a symlink to bin, so the first
# bind over "$ROOTFS/usr/sbin" also covers /usr/bin and mount vanishes from both
# -- every later bind then fails with "No such file or directory". A copy under
# /run survives the binds.
SANDBOX_MOUNT_BIN=/run/sandbox-mount
if cp "$(command -v mount)" "$SANDBOX_MOUNT_BIN" 2>/dev/null; then
    chmod 0755 "$SANDBOX_MOUNT_BIN"
    export SANDBOX_MOUNT_BIN
    echo "[sandbox] mount helper staged at $SANDBOX_MOUNT_BIN"
else
    echo "[sandbox] WARNING: could not stage mount helper; falling back to PATH"
    unset SANDBOX_MOUNT_BIN
fi

exec unshare --mount bash -c '
    ROOTFS="${SANDBOX_ROOTFS:-/sandbox-rootfs}"

    # VI-548 (fifthseason fork): resolve the mount binary BEFORE any bind, and
    # keep using that absolute path. The first bind replaces /usr/sbin with the
    # sandbox rootfs, which is Debian-based and ships mount only in /usr/bin --
    # so the shell loses /usr/sbin/mount and every later bind dies with
    # "No such file or directory". /usr/bin is bound last, so a path resolved
    # there stays valid for the whole sequence.
    MOUNT="${SANDBOX_MOUNT_BIN:-$(command -v mount)}"
    [ -x "$MOUNT" ] || { echo "FATAL: no mount binary at $MOUNT"; exit 1; }

    "$MOUNT" -o bind,ro "$ROOTFS/usr/sbin"     /usr/sbin    || { echo "FATAL: cannot bind /usr/sbin"; exit 1; }
    "$MOUNT" -o bind,ro "$ROOTFS/usr/lib"      /usr/lib     || { echo "FATAL: cannot bind /usr/lib"; exit 1; }

    if [ -d "$ROOTFS/usr/lib64" ] && ! [ -L "$ROOTFS/usr/lib64" ]; then
        "$MOUNT" -o bind,ro "$ROOTFS/usr/lib64" /usr/lib64 2>/dev/null || \
            echo "[sandbox] WARNING: could not bind /usr/lib64 - sandboxed binaries may fail to exec"
    fi

    "$MOUNT" -o bind,ro "$ROOTFS/usr/local"    /usr/local   || { echo "FATAL: cannot bind /usr/local"; exit 1; }
    "$MOUNT" -o bind,ro "$ROOTFS/sandbox_api"  /sandbox_api || { echo "FATAL: cannot bind /sandbox_api"; exit 1; }
    "$MOUNT" -o bind,ro "$ROOTFS/pkgs"       /pkgs      || { echo "FATAL: cannot bind /pkgs"; exit 1; }

    # VI-548 (fifthseason fork): only let the host mount win when it actually has
    # packages. The Dockerfile creates /host-packages empty, so the bare -d test
    # is always true and it shadowed the /pkgs tree we bake into the rootfs,
    # leaving the sandbox with no runtimes ("python-3.x.y runtime is unknown").
    # Host-mount deployments keep working; empty mounts no longer clobber.
    if [ -d /host-packages ] && [ -n "$(ls -A /host-packages 2>/dev/null)" ]; then
        "$MOUNT" --bind /host-packages /pkgs 2>/dev/null || \
            echo "WARNING: could not bind /host-packages - sandbox will run without packages"
    fi

    "$MOUNT" -o bind,ro "$ROOTFS/usr/bin" /usr/bin || { echo "FATAL: cannot bind /usr/bin"; exit 1; }

    multiarch_libdir=$(find /usr/lib -maxdepth 1 -type d -name "*-linux-gnu" -print -quit)
    if [ -n "$multiarch_libdir" ]; then
        export LD_LIBRARY_PATH="$multiarch_libdir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    fi

    export PATH="/root/.bun/bin:$PATH"

    exec /sandbox_api/entrypoint.sh
'
