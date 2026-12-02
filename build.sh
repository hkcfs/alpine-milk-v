#!/bin/bash
set -e
set -o pipefail

# Avoid "dubious ownership" errors when the kernel source is a bind-mounted
# volume owned by a different UID than the container user (e.g. a local
# `docker run` where the host dir was created by a non-root user). CI creates
# the volume as root so this is a no-op there.
git config --global --add safe.directory /project/kernel/linux 2>/dev/null || true
git config --global --add safe.directory /project 2>/dev/null || true

DEFAULT_BOARD=duo256m
DEFAULT_HNAME=milkv-alpine
DEFAULT_PASSWORD=milkv
ALPINE_MIRROR=https://dl-cdn.alpinelinux.org/alpine
ALPINE_VERSION=v3.24
ALPINE_RELEASE=3.24.1
OVERDRIVE=.od

ARCH_TARGET=""
FLAG=""
BOARD=""
KERNEL_ONLY=""

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            cat <<EOF
build.sh - create an Alpine Linux image for the Milk-V Duo 256M (SG2002)

    build.sh [-c | --custom] [-h | --help] [--kernel-only] [--arch ARCH] [BOARD]

    -h | --help       show this help
    -c | --custom     prompt for settings
    --kernel-only     build only the kernel (Image + DTBs + modules): a compile
                      smoke-test that also produces an update bundle; no rootfs/image
    --arch ARCH       target architecture: riscv (default) or arm64
    BOARD             duo256m (only supported board)

default hostname is "$DEFAULT_HNAME" and default root password is "$DEFAULT_PASSWORD"
default target board is "$DEFAULT_BOARD"
EOF
            exit
            ;;
        --arch)
            ARCH_TARGET="$2"
            shift 2
            ;;
        --kernel-only)
            KERNEL_ONLY=1
            shift
            ;;
        -c|--custom)
            FLAG="--custom"
            shift
            ;;
        *)
            BOARD="$1"
            shift
            ;;
    esac
done

if [ "$FLAG" = "--custom" ]; then
    while [ ! "$BOARD" = "duo256m" ]; do
        read -rp "target board (required, must be duo256m): " BOARD
    done
    [ -z "$HNAME" ] && read -rp "hostname (optional, default: $DEFAULT_HNAME): " HNAME
    [ -z "$PASSWORD" ] && { read -rsp "root password (optional, default: $DEFAULT_PASSWORD): " PASSWORD; echo; }
    read -rp 'enable CPU overdrive? y/n (y/n): ' OD
    [ "$OD" = "n" ] && OVERDRIVE=""
fi

[ -z "$BOARD" ] && BOARD=$DEFAULT_BOARD

# Only the Milk-V Duo 256M (SG2002) is supported.
if [ "$BOARD" != "duo256m" ]; then
    echo "ERROR: unsupported board '$BOARD'. Only 'duo256m' is supported." >&2
    exit 1
fi
[ -z "$HNAME" ] && HNAME=$DEFAULT_HNAME
[ -z "$PASSWORD" ] && PASSWORD=$DEFAULT_PASSWORD

# Default to riscv if no arch specified
[ -z "$ARCH_TARGET" ] && ARCH_TARGET=riscv

if [ "$ARCH_TARGET" = "arm64" ]; then
    export ARCH=arm64
    export CROSS_COMPILE=aarch64-linux-gnu-
    ALPINE_ARCH=aarch64
    QEMU_BIN=qemu-aarch64-static
    echo "Architecture: aarch64 (ARM64/Cortex-A53)"
else
    export ARCH=riscv
    export CROSS_COMPILE=riscv64-linux-gnu-
    ALPINE_ARCH=riscv64
    QEMU_BIN=qemu-riscv64-static
    echo "Architecture: riscv64"
fi

# Never read from a terminal/stdin: when run detached (no controlling tty), a
# `make` that hits a missing .config symbol would block waiting for input and
# silently hang the build. Force stdin closed for the whole script.
exec < /dev/null

# ccache: cache compiled objects so kernel version bumps only recompile the
# files that actually changed. We wrap ONLY the compiler via CC=... (never
# CROSS_COMPILE, which is also used for ld/objcopy/etc that ccache can't wrap).
# CCACHE_DIR lives outside the kernel source tree so it survives the source
# wipe that happens on a kernel version change.
KMAKE_CC=""
if command -v ccache >/dev/null 2>&1; then
    export CCACHE_DIR="${CCACHE_DIR:-/project/.ccache}"
    export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-5G}"
    export CCACHE_COMPILERCHECK=content
    mkdir -p "$CCACHE_DIR"
    ccache -M "$CCACHE_MAXSIZE" >/dev/null 2>&1 || true
    # The CC/HOSTCC values must be single tokens (no spaces) so they survive
    # unquoted word-splitting on the make command line. Use tiny wrapper scripts
    # that exec "ccache <compiler>".
    CCACHE_BIN_DIR=/tmp/ccache-wrappers
    mkdir -p "$CCACHE_BIN_DIR"
    printf '#!/bin/sh\nexec ccache %sgcc "$@"\n' "$CROSS_COMPILE" > "$CCACHE_BIN_DIR/target-cc"
    printf '#!/bin/sh\nexec ccache gcc "$@"\n' > "$CCACHE_BIN_DIR/host-cc"
    chmod +x "$CCACHE_BIN_DIR/target-cc" "$CCACHE_BIN_DIR/host-cc"
    KMAKE_CC="CC=$CCACHE_BIN_DIR/target-cc HOSTCC=$CCACHE_BIN_DIR/host-cc"
    echo "ccache enabled: dir=$CCACHE_DIR max=$CCACHE_MAXSIZE"
    ccache -z >/dev/null 2>&1 || true
else
    echo "ccache not found - full compile (install 'ccache' for faster rebuilds)"
fi

if [ "$PASSWORD" = "$DEFAULT_PASSWORD" ]; then
    DISPLAY_PASSWORD="Default ($DEFAULT_PASSWORD)"
else
    DISPLAY_PASSWORD="Changed by user"
fi

PASSWORD_HASH=$(echo -n "$PASSWORD" | openssl passwd -6 -stdin)
[ "$OVERDRIVE" = ".od" ] && DISPLAY_OD="Enabled (1000MHz)" || DISPLAY_OD="Disabled (850MHz)"

cat <<EOF
==== Alpine Linux for Milk-V Duo Boards ====
Selected Configuration:
    Board:          $BOARD
    Architecture:   $ARCH_TARGET ($ALPINE_ARCH)
    Alpine Mirror:  $ALPINE_MIRROR
    Alpine Version: $ALPINE_VERSION
    Hostname:       $HNAME
    Password:       $DISPLAY_PASSWORD
    CPU Overdrive:  $DISPLAY_OD
============================================
EOF

WIRELESS=""

JOBS=$(nproc)

# ============================================
# STEP 1: Build kernel (always latest stable)
# ============================================
echo ""
echo "=== Step 1: Building latest stable Linux kernel ==="

# Fetch latest stable version from kernel.org
echo "Determining latest stable kernel..."
LATEST_STABLE=$(wget -qO- https://cdn.kernel.org/pub/linux/kernel/v7.x/ 2>/dev/null | grep -oP 'linux-7\.\d+\.\d+\.tar' | sed 's/linux-//;s/\.tar//' | sort -V | tail -1)
if [ -z "$LATEST_STABLE" ]; then
    # Try another approach
    LATEST_STABLE=$(wget -qO- https://www.kernel.org 2>/dev/null | grep -oP 'stable:\s+\K[0-9]+\.[0-9]+\.[0-9]+' | head -1)
fi
if [ -z "$LATEST_STABLE" ]; then
    echo "WARNING: Could not fetch latest stable, using 7.1.3"
    LATEST_STABLE="7.1.3"
fi
echo "Latest stable kernel: $LATEST_STABLE"
LATEST_MAJOR=$(echo "$LATEST_STABLE" | cut -d. -f1)

KERNEL_DIR="/project/kernel/linux"

# Select patches, defconfig and kernel source based on architecture.
# Both architectures build the SAME vanilla mainline kernel; only the arch,
# the defconfig and the board DTB differ. arm64 is mainline too: our own SG2002
# arm64 device tree (patch 0058) replaced the vendor scpcom 5.10 tree.
if [ "$ARCH_TARGET" = "arm64" ]; then
    PATCHES_DIR="/project/kernel/patches"
    KERNEL_DEFCONFIG="milkv-${BOARD}-arm64_defconfig"
    KERNEL_MODE="vanilla"
    KERNEL_REF="$LATEST_STABLE"
    KERNEL_DISPLAY="Linux $LATEST_STABLE (arm64)"
else
    PATCHES_DIR="/project/kernel/patches"
    KERNEL_DEFCONFIG="milkv-${BOARD}_defconfig"
    KERNEL_MODE="vanilla"
    KERNEL_REF="$LATEST_STABLE"
    KERNEL_DISPLAY="Linux $LATEST_STABLE"
fi

# Board DTB candidates, most preferred first.
#
#   sg2002-milkv-duo-256m.dtb  ours: the Duo 256M board with every peripheral
#                              enabled (ethernet, PWM, I2C, eFuse, I2S, ...).
#                              riscv: patch 0036. arm64: patch 0058.
#   sg2002-milkv-duo256m.dtb   upstream's own Duo 256M board (no dash). Less
#                              capable (no ethernet; that lives in an overlay),
#                              but it is in mainline, so it is the fallback if
#                              our patch ever stops applying.
#
# Accepting either means a kernel bump that drops our patch cannot silently
# drop the board DTB and fail the image build.
BOARD_DTB_CANDIDATES="sg2002-milkv-duo-256m.dtb sg2002-milkv-duo256m.dtb"
# Where the board .dts sources live in the kernel tree for this arch. Set here
# (not inside the prepare guard) because the DTB build below uses it on
# incremental builds too.
BOARD_DTS_DIR="arch/${ARCH_TARGET}/boot/dts/sophgo"

# Download/clone kernel source into the persistent source volume.
# A single marker (.alpine-milkv-kernel-id) records WHICH kernel is currently in
# the volume so switching arches (vanilla vs scpcom) re-sources the correct tree.
KERNEL_ID=""
case "$KERNEL_MODE" in
    # The arch is part of the id: the same source tree cannot be built as
    # riscv and arm64 in the same volume (different .config, different
    # ARCH=, different DTBs).
    vanilla) KERNEL_ID="vanilla:$LATEST_STABLE:$ARCH_TARGET" ;;
    scpcom)  KERNEL_ID="scpcom:$KERNEL_REF:$ARCH_TARGET" ;;
esac
NEED_SOURCE=1
OLD_ID=$(cat "$KERNEL_DIR/.alpine-milkv-kernel-id" 2>/dev/null || echo "")
if [ -n "$OLD_ID" ] && [ "$OLD_ID" = "$KERNEL_ID" ] && [ -f "$KERNEL_DIR/Makefile" ]; then
    echo "Reusing existing kernel source ($KERNEL_ID, incremental build)"
    NEED_SOURCE=0
elif [ -n "$OLD_ID" ]; then
    echo "Kernel source changed ($OLD_ID -> $KERNEL_ID), re-fetching..."
fi

if [ "$NEED_SOURCE" = "1" ]; then
    # Wipe the persistent source volume contents (keeps the mount point).
    find "$KERNEL_DIR" -mindepth 1 -delete 2>/dev/null || true
    mkdir -p "$KERNEL_DIR"
    if [ "$KERNEL_MODE" = "scpcom" ]; then
        echo "Cloning $KERNEL_REPO ($KERNEL_BRANCH @ $KERNEL_REF) ..."
        # Full clone of the branch (no --depth) so the pinned commit is
        # reachable. --depth 1 would only fetch the branch tip and the
        # pinned commit would be missing.
        git clone --single-branch -b "$KERNEL_BRANCH" "$KERNEL_REPO" "$KERNEL_DIR"
        git -C "$KERNEL_DIR" checkout -q "$KERNEL_REF"
        git -C "$KERNEL_DIR" reset --hard "$KERNEL_REF" >/dev/null 2>&1 || true
    else
        echo "Downloading Linux $LATEST_STABLE..."
        KERN_SRC_URL="https://cdn.kernel.org/pub/linux/kernel/v${LATEST_MAJOR}.x/linux-${LATEST_STABLE}.tar.xz"
        # Download with retries and verify the tarball is complete before
        # extracting - a truncated download leaves a silently broken tree
        # (missing files) that fails far later at `make`.
        for try in 1 2 3; do
            wget -q --tries=3 --timeout=60 -O /tmp/linux.tar.xz "$KERN_SRC_URL" \
                && tar -tf /tmp/linux.tar.xz >/dev/null 2>&1 && break
            echo "  download/verify attempt $try failed, retrying..."
            rm -f /tmp/linux.tar.xz
        done
        # Clear the (persistent, possibly mounted) source volume's CONTENTS
        # without removing the mount point itself.
        find "$KERNEL_DIR" -mindepth 1 -delete 2>/dev/null || true
        mkdir -p "$KERNEL_DIR"
        tar -xf /tmp/linux.tar.xz -C "$KERNEL_DIR" --strip-components=1
        rm -f /tmp/linux.tar.xz
        # Init a git repo so we can use `git apply` (atomic per file) and
        # `git reset --hard HEAD` to restore a pristine tree before patching.
        # exactly the same safe path as the scpcom vendor tree. This avoids the
        # classic `patch` dry-run-vs-apply discrepancy and the new-file-delete
        # corruption that breaks the build on incremental rebuilds.
        git -C "$KERNEL_DIR" init -q
        git -C "$KERNEL_DIR" -c user.email=build@local -c user.name=build add -A
        git -C "$KERNEL_DIR" -c user.email=build@local -c user.name=build commit -qm "base $LATEST_STABLE"
    fi
    echo "$KERNEL_ID" > "$KERNEL_DIR/.alpine-milkv-kernel-id"
fi

cd "$KERNEL_DIR"
echo "MARK1A: KERNEL_OUT=$KERNEL_OUT OUTDIR=$OUTDIR PATCHES_DIR=$PATCHES_DIR"

# Per-architecture output directories so a parallel matrix build (riscv + arm64)
# never clobbers each other's kernel / DTB / image. (Previously both arches
# wrote to images/kernel/Image, so the last build won the shared path.)
KERNEL_OUT="/project/images/kernel-${ARCH_TARGET}"
OUTDIR="/project/images/${ARCH_TARGET}"
ROOTFS_DIR="/project/rootfs-${ARCH_TARGET}"
mkdir -p "$KERNEL_OUT" "$OUTDIR"
PATCH_LOG="/project/images/${ARCH_TARGET}/patch-report.txt"
KBUILD_LOG="/project/images/${ARCH_TARGET}/kernel-build.log"

# Patches must ONLY be applied on a pristine tree. Re-applying on an already
# patched tree corrupts source files. Key the stamp on a hash of the patch set
# AND the defconfig, so changing either one forces a clean re-prepare (and a
# `make mrproper` to drop any build artifacts left over from a previous set,
# e.g. a board DTB that was removed). This keeps the persistent kernel-source
# volume correct across patch edits instead of leaving stale incremental state.
PREPARE_STAMP="$KERNEL_DIR/.alpine-milkv-prepared"
# KERNEL_DEFCONFIG is per-arch (set above), so the same path works for both.
DEFCONFIG_SRC="/project/kernel/${KERNEL_DEFCONFIG}"
PREPARE_HASH=$( ( ls -1 "$PATCHES_DIR"/*.patch 2>/dev/null; cat "$PATCHES_DIR"/*.patch 2>/dev/null; \
                  cat "$DEFCONFIG_SRC" 2>/dev/null ) | md5sum | cut -d' ' -f1 )
echo "MARK1B: PATCHES_DIR=$PATCHES_DIR DEFCONFIG_SRC=$DEFCONFIG_SRC HASH=$PREPARE_HASH"
WANT_PREPARE="${KERNEL_ID}:${BOARD}:${ARCH_TARGET}:${PREPARE_HASH}"
if [ "$(cat "$PREPARE_STAMP" 2>/dev/null)" = "$WANT_PREPARE" ]; then
    echo ""
    echo "=== Source already patched & configured for $WANT_PREPARE (incremental) ==="
    APPLIED=0
    SKIPPED=0
    SKIP_PREPARE=1
else
    SKIP_PREPARE=0
fi
echo "MARK1C: SKIP_PREPARE=$SKIP_PREPARE"

if [ "$SKIP_PREPARE" = "0" ]; then
# Clean any build artifacts left from a previous (different) patch set so a
# removed board DTB or symbol doesn't break the incremental build.
make mrproper </dev/null >/dev/null 2>&1 || true
# Guarantee a pristine source tree before applying patches: a previous run may
# have left deleted/modified tracked files (e.g. Kconfigs a patch removed) in the
# PERSISTENT source volume, which would then break `make` or cause patches to
# mis-apply. Both the scpcom vendor tree and the vanilla tarball (git-initialised
# above) are git repos, so restore from the local git objects and drop untracked
# leftovers.
if [ -d "$KERNEL_DIR/.git" ]; then
    echo "Restoring pristine source tree before patching..."
    git -C "$KERNEL_DIR" reset --hard HEAD >/dev/null 2>&1 || true
    git -C "$KERNEL_DIR" clean -fdq >/dev/null 2>&1 || true
fi
# Apply out-of-tree patches
echo ""
echo "=== Applying patches ==="
APPLIED=0
 SKIPPED=0
 mkdir -p /project/images
echo "Patch report for $KERNEL_DISPLAY" > "$PATCH_LOG"
echo "Generated: $(date -u)" >> "$PATCH_LOG"
echo "=================================" >> "$PATCH_LOG"

if [ -d "$PATCHES_DIR" ] && [ "$(ls -A "$PATCHES_DIR"/*.patch 2>/dev/null)" ]; then
    for patch in "$PATCHES_DIR"/*.patch; do
        name=$(basename "$patch")
        # Both the scpcom vendor tree and the vanilla tarball are git repos, so
        # use `git apply` (atomic per file: a failing hunk leaves the file
        # untouched, so there is no partial-apply corruption) as both the apply
        # test and the apply. Success => APPLIED, failure => SKIPPED (already
        # upstream / does not apply). This avoids the classic `patch`
        # dry-run-vs-apply discrepancy that aborts the whole build.
        if git -C "$KERNEL_DIR" apply "$patch" >/dev/null 2>&1; then
            echo "  APPLIED: $name"
            echo "APPLIED: $name" >> "$PATCH_LOG"
            APPLIED=$((APPLIED + 1))
        else
            echo "  SKIPPED: $name (already upstream or does not apply)"
            echo "SKIPPED: $name" >> "$PATCH_LOG"
            SKIPPED=$((SKIPPED + 1))
        fi
    done
else
    echo "No patches found in $PATCHES_DIR"
fi

echo ""
echo "Patch summary: $APPLIED applied, $SKIPPED skipped"

# For arm64 the board DTS + its .dtsi live in our repo, NOT upstream, but they
# arrive with the shared patch series (patch 0058 adds
# arch/arm64/boot/dts/sophgo/sg2002-milkv-duo-256m.dts + sg2002.dtsi), so
# nothing has to be copied into the kernel tree here. The vendor cvitek/*.dtsi
# includes are NOT needed: that was the scpcom 5.10 tree, which is gone.
if [ "$ARCH_TARGET" = "arm64" ]; then
    echo "Staging Duo 256M arm64 defconfig into kernel tree..."
    mkdir -p arch/arm64/configs
    cp "$DEFCONFIG_SRC" arch/arm64/configs/duo256m_defconfig
fi

# Ensure the board DTBs are registered in the sophgo Makefile for this arch
# (the patch's Makefile hunk may fail to apply across kernel versions). This runs
# for both riscv and arm64 so the Duo 256M DTB is always built. Every candidate
# whose .dts is present in the tree gets registered.
SOPHGO_MK="arch/${ARCH_TARGET}/boot/dts/sophgo/Makefile"
rm -f "${SOPHGO_MK}.rej"
for DTB_NAME in $BOARD_DTB_CANDIDATES; do
    # Only register a DTB we actually have the source for.
    [ -f "$BOARD_DTS_DIR/${DTB_NAME%.dtb}.dts" ] || continue
    if [ -f "$SOPHGO_MK" ] && ! grep -q "$DTB_NAME" "$SOPHGO_MK"; then
        echo "dtb-\$(CONFIG_ARCH_SOPHGO) += $DTB_NAME" >> "$SOPHGO_MK"
        echo "  Registered $DTB_NAME in $SOPHGO_MK"
    fi
done
echo "" >> "$PATCH_LOG"
echo "Summary: $APPLIED applied, $SKIPPED skipped" >> "$PATCH_LOG"

# aic8800 Wi-Fi/BT: NOT shipped. The Milk-V Duo 256M has no WiFi or BT
# radio on board (that is the Duo S), so the driver, its firmware and its
# userspace helpers were removed. The 256M's sdhci1 stays enabled in the
# board DTS for an external SDIO device.

# Use our defconfig
echo ""
echo "Configuring kernel..."
# KERNEL_DEFCONFIG is per-arch (milkv-duo256m_defconfig / milkv-duo256m-arm64_defconfig).
# Both are mainline configs; the arm64 one carries CONFIG_ARCH_SOPHGO=y, which is
# what makes arch/arm64/boot/dts/sophgo/Makefile build our board DTB at all.
cp "/project/kernel/$KERNEL_DEFCONFIG" .config
make olddefconfig 2>/dev/null

# Enable virtio for QEMU testing
sed -i 's/^# CONFIG_VIRTIO_BLK is not set/CONFIG_VIRTIO_BLK=y/' .config
sed -i 's/^# CONFIG_VIRTIO_NET is not set/CONFIG_VIRTIO_NET=y/' .config
sed -i 's/^# CONFIG_VIRTIO_CONSOLE is not set/CONFIG_VIRTIO_CONSOLE=y/' .config
sed -i 's/^# CONFIG_VIRTIO_MENU is not set/CONFIG_VIRTIO_MENU=y/' .config
sed -i 's/^# CONFIG_SCSI_VIRTIO is not set/CONFIG_SCSI_VIRTIO=y/' .config
sed -i 's/^# CONFIG_VIRTIO_FS is not set/CONFIG_VIRTIO_FS=y/' .config
grep -q 'CONFIG_VIRTIO_MMIO=' .config || echo 'CONFIG_VIRTIO_MMIO=y' >> .config
grep -q 'CONFIG_VIRTIO_PCI=' .config || echo 'CONFIG_VIRTIO_PCI=y' >> .config
grep -q 'CONFIG_NET_9P=' .config || echo 'CONFIG_NET_9P=y' >> .config
grep -q 'CONFIG_NET_9P_VIRTIO=' .config || echo 'CONFIG_NET_9P_VIRTIO=y' >> .config
grep -q 'CONFIG_9P_FS=' .config || echo 'CONFIG_9P_FS=y' >> .config
# SG2002 peripherals: CODA980 H.264 + JPEG
# encoders, GC2083 camera sensor. The media options must be =y for the
# coda driver to be built into the image (it is not modular in the vendor
# tree and the .dtso overlay selects it).
grep -q 'CONFIG_MEDIA_SUPPORT=' .config || echo 'CONFIG_MEDIA_SUPPORT=y' >> .config
grep -q 'CONFIG_VIDEO_CODA=' .config || echo 'CONFIG_VIDEO_CODA=y' >> .config
grep -q 'CONFIG_VIDEO_GC2083=' .config || echo 'CONFIG_VIDEO_GC2083=m' >> .config
grep -q 'CONFIG_CRC32=' .config || echo 'CONFIG_CRC32=y' >> .config

echo "$WANT_PREPARE" > "$PREPARE_STAMP"
fi  # end SKIP_PREPARE guard

echo "Building kernel with $JOBS jobs..."
# Build the kernel Image and modules first (these are required).
make -j"$JOBS" $KMAKE_CC Image modules </dev/null > "$KBUILD_LOG" 2>&1 || {
    echo "!!! Kernel Image/modules build FAILED. Last 40 lines:"
    tail -40 "$KBUILD_LOG"
    exit 1
}
# Build the board device tree. We build ONLY the target board DTBs (not the
# full `make dtbs`, which compiles every Sophgo board and aborts on any single
# broken sibling DTS against newer kernels). The board DTB is what ships in the
# image's boot partition; QEMU 'virt' supplies its own DTB for the boot test.
# The DTB make target is the path relative to arch/<arch>/boot/dts/ (e.g.
# sophgo/...). Build every candidate we have the source for; the best one that
# ends up in the output is picked as THE board DTB below.
for DTB_NAME in $BOARD_DTB_CANDIDATES; do
    [ -f "$BOARD_DTS_DIR/${DTB_NAME%.dtb}.dts" ] || continue
    if ! make -j"$JOBS" $KMAKE_CC "sophgo/$DTB_NAME" </dev/null >> "$KBUILD_LOG" 2>&1; then
        echo "  WARNING: board DTB build reported errors (target: sophgo/$DTB_NAME)."
        echo "  WARNING: board DTB build had errors ($DTB_NAME)" >> "$PATCH_LOG"
    fi
done
tail -5 "$KBUILD_LOG"

if command -v ccache >/dev/null 2>&1; then
    echo "--- ccache stats ---"
    ccache -s 2>/dev/null | grep -iE 'hit|miss|cache size' || true
fi

echo "Copying kernel artifacts..."
rm -rf "$KERNEL_OUT/dtb"
mkdir -p "$KERNEL_OUT/dtb/sophgo"
# Only copy the Sophgo board DTBs (not every vendor's DTBs - that overflows
# the 128M boot partition with 1700+ unrelated device trees).
if [ "$ARCH_TARGET" = "arm64" ]; then
    cp arch/arm64/boot/Image "$KERNEL_OUT/"
    find arch/arm64/boot/dts/sophgo -name "*.dtb" -exec cp {} "$KERNEL_OUT/dtb/sophgo/" \; 2>/dev/null || true
else
    cp arch/riscv/boot/Image "$KERNEL_OUT/"
    find arch/riscv/boot/dts/sophgo -name "*.dtb" -exec cp {} "$KERNEL_OUT/dtb/sophgo/" \; 2>/dev/null || true
fi

echo "Kernel built: $(ls -lh "$KERNEL_OUT/Image" | awk '{print $5}')"

# Pick THE board DTB for this build: the most preferred candidate that was
# actually built. Failing here is fatal - without a board DTB the FIT image
# has nothing to boot.
BOARD_DTB=""
for DTB_NAME in $BOARD_DTB_CANDIDATES; do
    if [ -f "$KERNEL_OUT/dtb/sophgo/$DTB_NAME" ]; then
        BOARD_DTB="sophgo/$DTB_NAME"
        break
    fi
done
if [ -z "$BOARD_DTB" ]; then
    echo "!!! No board DTB was built for $ARCH_TARGET." >&2
    echo "    Looked for: $BOARD_DTB_CANDIDATES" >&2
    echo "    in $KERNEL_OUT/dtb/sophgo/" >&2
    tail -40 "$KBUILD_LOG" >&2
    exit 1
fi
echo "Board DTB: $BOARD_DTB"

# ---------------------------------------------------------------------------
# Install kernel modules.
#
# The full-image path used to copy ONLY Image + dtbs. The kernel was built
# with CONFIG_MODULES=y and ~2000 CONFIG_*=m options, but `make modules`
# output was thrown away: the shipped image had no /lib/modules/<kver>/ at
# all, so on real hardware nothing that is `=m` could be loaded -
# CONFIG_SOPHGO_CV1800B_C906L (C906L remoteproc), CONFIG_SOPHGO_CV1800B_ADC
# (SARADC), CONFIG_VIDEO_GC2083, CONFIG_MEDIA_SUPPORT - and `modprobe
# cv181x_tpu` could not find the out-of-tree TPU module either.
#
# QEMU cannot catch this: `qemu-system-* -machine virt` supplies its own
# device tree and only needs built-in virtio, and scripts/hw-selftest.sh
# SKIPs every SG2002 hardware check when it detects QEMU. It boots fine with
# no modules at all.
# ---------------------------------------------------------------------------
KVER=""
MODULES_STAGE=""
if [ -z "$KERNEL_ONLY" ]; then
    KVER=$(make -s kernelrelease 2>/dev/null | tail -1)
    MODULES_STAGE="/project/modules-stage-${ARCH_TARGET}"
    rm -rf "$MODULES_STAGE"
    mkdir -p "$MODULES_STAGE"
    # DEPMOD=true: skip the host depmod (wrong arch); run depmod inside the
    # target chroot once every module (incl. out-of-tree) is in place.
    make $KMAKE_CC INSTALL_MOD_PATH="$MODULES_STAGE" DEPMOD=true modules_install </dev/null >> "$KBUILD_LOG" 2>&1 || {
        echo "!!! Kernel modules_install FAILED. Last 20 lines:"
        tail -20 "$KBUILD_LOG"
        exit 1
    }
    echo "Kernel modules staged for $KVER"
fi
cd /project

# Build out-of-tree module sources: packages/kernel-modules/<name>/ with a
# Makefile (or a BUILD_DIR file pointing at the real build subdir) gets built
# against this kernel; resulting .ko files land beside the kernel for the
# rootfs stage. Warn-only: a failing vendor module must never break the
# whole image.
if [ -d /project/packages/kernel-modules ]; then
    for moddir in /project/packages/kernel-modules/*/; do
        [ -d "$moddir" ] || continue
        buildsubdir=""
        [ -f "$moddir/BUILD_DIR" ] && buildsubdir=$(head -1 "$moddir/BUILD_DIR" | tr -d ' \n')
        [ -n "$buildsubdir" ] && MDIR="$moddir$buildsubdir" || MDIR="$moddir"
        [ -f "$MDIR/Makefile" ] || continue
        echo "Building out-of-tree modules: $(basename "$moddir")..."
        # Drop any stale artifacts first so a previously-built .ko cannot be
        # shipped if this rebuild fails.
        make -C "$KERNEL_DIR" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" M="$MDIR" clean </dev/null >/dev/null 2>&1 || true
        make -C "$KERNEL_DIR" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" M="$MDIR" modules </dev/null >> "$KBUILD_LOG" 2>&1 \
            && echo "  modules OK: $(basename "$moddir")" \
            || echo "  WARNING: module build failed: $(basename "$moddir") (see kernel-build.log)"
    done
fi

# Add any out-of-tree .ko into the staged module tree under extra/. Only .ko
# files produced in THIS run are considered, because anything stale was just
# cleaned above.
if [ -n "$KVER" ] && [ -n "$MODULES_STAGE" ] && [ -d "$MODULES_STAGE/lib/modules/$KVER" ]; then
    EXTRA_DIR="$MODULES_STAGE/lib/modules/$KVER/extra"
    mkdir -p "$EXTRA_DIR"
    find /project/packages/kernel-modules -name '*.ko' 2>/dev/null | while IFS= read -r ko; do
        [ -e "$ko" ] || continue
        cp "$ko" "$EXTRA_DIR/"
    done
fi

# Fetch firmware blobs listed in packages/firmware-manifest ("<url> <dest>").
# Warn-only; missing firmware degrades the peripheral, never the build.
if [ -f /project/packages/firmware-manifest ]; then
    mkdir -p /project/packages/firmware
    while IFS= read -r line _rest; do
        case "$line" in ''|\#*) continue;; esac
        url=${line%% *}; dest=${line#* }
        [ -f "/project/packages/firmware/$dest" ] && continue
        mkdir -p "/project/packages/firmware/$(dirname "$dest")"
        wget -q --tries=2 --timeout=60 -O "/project/packages/firmware/$dest" "$url" 2>/dev/null \
            && echo "  firmware: $dest" \
            || echo "  WARNING: firmware fetch failed: $dest"
    done < /project/packages/firmware-manifest
fi

# ============================================
# Kernel-only mode: stop after the kernel build. Used by the weekly kernel.yml
# CI job as a compile smoke-test, and to produce a self-contained update bundle
# users can apply on top of an existing image.
# ============================================
if [ -n "$KERNEL_ONLY" ]; then
    echo ""
    echo "=== Kernel-only build: installing modules + packaging update ==="
    cd "$KERNEL_DIR"
    KVER=$(make -s kernelrelease 2>/dev/null | tail -1)
    MOD_DIR="$KERNEL_OUT/modules"
    rm -rf "$MOD_DIR"
    mkdir -p "$MOD_DIR"
    # DEPMOD=true: skip the host depmod (wrong arch); the user runs depmod -a on
    # the board after extracting the bundle.
    make $KMAKE_CC INSTALL_MOD_PATH="$MOD_DIR" DEPMOD=true modules_install </dev/null >> "$KBUILD_LOG" 2>&1 || {
        echo "!!! Kernel modules_install FAILED. Last 20 lines:"
        tail -20 "$KBUILD_LOG"
        exit 1
    }
    cd /project

    # Update bundle that extracts at / on a running device:
    #   boot/Image             -> /boot/Image            (vfat boot partition)
    #   boot/dtb/sophgo/*.dtb  -> /boot/dtb/sophgo/      (vfat boot partition)
    #   lib/modules/<kver>/    -> /lib/modules/<kver>/
    BUNDLE="$KERNEL_OUT/alpine-milkv-kernel-${ARCH_TARGET}.tar.gz"
    rm -f "$BUNDLE"
    STAGE=$(mktemp -d)
    mkdir -p "$STAGE/boot/dtb" "$STAGE/lib"
    cp "$KERNEL_OUT/Image" "$STAGE/boot/Image"
    cp -r "$KERNEL_OUT/dtb/sophgo" "$STAGE/boot/dtb/sophgo" 2>/dev/null || true
    cp -r "$MOD_DIR/lib/modules" "$STAGE/lib/modules"
    tar -C "$STAGE" -czf "$BUNDLE" boot lib
    rm -rf "$STAGE"

    echo ""
    echo "============================================"
    echo " KERNEL-ONLY BUILD COMPLETE (compile smoke-test)"
    echo "============================================"
    echo "Kernel: $KERNEL_DISPLAY"
    echo "Arch:   $ARCH_TARGET ($ALPINE_ARCH)"
    echo "Patches: $APPLIED applied, $SKIPPED skipped"
    echo "Image:  $KERNEL_OUT/Image"
    echo "DTBs:   $KERNEL_OUT/dtb/sophgo/"
    echo "Modules: $MOD_DIR/lib/modules/$KVER"
    echo "Update bundle: $BUNDLE"
    echo ""
    echo "Apply on a running board (as root):"
    echo "  tar -xzf $BUNDLE -C /"
    echo "  depmod -a"
    echo "  reboot"
    exit 0
fi

# ============================================
# STEP 2: Build $ROOTFS_DIR
# ============================================
echo ""
echo "=== Step 2: Building Alpine $ROOTFS_DIR ==="

echo "Downloading Alpine minirootfs for $ALPINE_ARCH..."
rm -rf $ROOTFS_DIR
mkdir -p $ROOTFS_DIR
mkdir -p images

wget -q -O /tmp/alpine-minirootfs.tar.gz \
    "$ALPINE_MIRROR/$ALPINE_VERSION/releases/$ALPINE_ARCH/alpine-minirootfs-$ALPINE_RELEASE-$ALPINE_ARCH.tar.gz"

echo "Extracting $ROOTFS_DIR..."
tar -xzf /tmp/alpine-minirootfs.tar.gz -C $ROOTFS_DIR
rm /tmp/alpine-minirootfs.tar.gz

# Copy kernel into $ROOTFS_DIR boot
mkdir -p $ROOTFS_DIR/boot
cp "$KERNEL_OUT/Image" $ROOTFS_DIR/boot/
cp -r "$KERNEL_OUT/dtb" $ROOTFS_DIR/boot/ 2>/dev/null || true

echo "Running second-stage setup..."
cp scripts/second-stage.sh $ROOTFS_DIR/
cp scripts/hw-probe.sh scripts/hw-selftest.sh scripts/apply-overlays.sh $ROOTFS_DIR/ 2>/dev/null || true
cp -r packages $ROOTFS_DIR/packages 2>/dev/null || true

# Install the kernel modules staged in Step 1 into the rootfs.
# /lib/modules/<kver>/kernel/... + extra/; second-stage.sh runs depmod inside
# the chroot afterwards.
if [ -n "$MODULES_STAGE" ] && [ -d "$MODULES_STAGE/lib/modules" ]; then
    mkdir -p $ROOTFS_DIR/lib/modules
    cp -a "$MODULES_STAGE/lib/modules/." $ROOTFS_DIR/lib/modules/
    echo "Installed kernel modules for $KVER into rootfs."
fi

# Mount proc/sys/dev for chroot
mount -t proc proc $ROOTFS_DIR/proc 2>/dev/null || true
mount -t sysfs sysfs $ROOTFS_DIR/sys 2>/dev/null || true
mount -o bind /dev $ROOTFS_DIR/dev 2>/dev/null || true
mount -o bind /dev/pts $ROOTFS_DIR/dev/pts 2>/dev/null || true

# Copy QEMU static into chroot for cross-arch emulation
QEMU_STATIC_PATH=$(which "$QEMU_BIN" 2>/dev/null || echo "")
if [ -n "$QEMU_STATIC_PATH" ]; then
    cp "$QEMU_STATIC_PATH" $ROOTFS_DIR/usr/bin/ 2>/dev/null || true
fi

# Configure DNS for chroot
echo "nameserver 8.8.8.8" > $ROOTFS_DIR/etc/resolv.conf
echo "nameserver 8.8.4.4" >> $ROOTFS_DIR/etc/resolv.conf

chroot $ROOTFS_DIR /bin/sh -e /second-stage.sh "$BOARD" "$HNAME" "$PASSWORD" "$WIRELESS"

# Unmount BEFORE genimage runs
cleanup() {
    umount $ROOTFS_DIR/dev/pts 2>/dev/null || true
    umount $ROOTFS_DIR/dev 2>/dev/null || true
    umount $ROOTFS_DIR/sys 2>/dev/null || true
    umount $ROOTFS_DIR/proc 2>/dev/null || true
}
cleanup

# ============================================
# STEP 3: Build SD card image
# ============================================
echo ""
echo "=== Step 3: Building SD card image ==="

echo -n "Installing Bootloader..."
if [ "$ARCH_TARGET" = "arm64" ]; then
    BOOTLOADER_DIR="milkv-bootloader/$BOARD-arm64"
else
    BOOTLOADER_DIR="milkv-bootloader/$BOARD"
fi
cp $BOOTLOADER_DIR/fip.bin$OVERDRIVE "$OUTDIR/fip.bin" 2>/dev/null || \
    cp $BOOTLOADER_DIR/fip.bin "$OUTDIR/fip.bin"
echo "OK."

# Copy kernel to boot partition for genimage
rm -rf "${OUTDIR:?}/boot"
mkdir -p "$OUTDIR/boot"
cp "$KERNEL_OUT/Image" "$OUTDIR/boot/"
cp -r "$KERNEL_OUT/dtb" "$OUTDIR/boot/" 2>/dev/null || true

# Compile DT overlays (kernel/overlays/*.dts|*.dtso -> boot/overlays/*.dtbo).
if [ -d /project/kernel/overlays ]; then
    mkdir -p "$OUTDIR/boot/overlays"
    for ov in /project/kernel/overlays/*.dts /project/kernel/overlays/*.dtso; do
        [ -e "$ov" ] || continue
        dtc -@ -I dts -O dtb -o "$OUTDIR/boot/overlays/$(basename "$ov" | sed 's/\.[^.]*$//').dtbo" "$ov" 2>/dev/null \
            && echo "Overlay built: $(basename "$ov" | sed 's/\.[^.]*$//').dtbo" \
            || echo "WARNING: overlay failed to compile: $ov"
    done
fi

# Build the FIT image (boot.sd) the board's vendor U-Boot expects:
#   fatload mmc 0 ${uImage_addr} boot.sd && bootm ${uImage_addr}#config-...
# It must be a FIT (mkimage), not a raw Image. Load addresses come from the
# vendor U-Boot env (uImage_addr=0x82000000): kernel 0x80200000, fdt 0x82200000.
#
# bootargs: real Duo 256M UART is ttyS0 (riscv) / ttyAMA0 (arm64) @ 115200, and
# the rootfs is /dev/mmcblk0p2 (boot=1, rootfs=2 after the swap reorder).
if command -v mkimage >/dev/null 2>&1; then
    BOARD_DTB_FILE="$KERNEL_OUT/dtb/sophgo/$(basename "$BOARD_DTB")"
    if [ ! -f "$BOARD_DTB_FILE" ]; then
        echo "ERROR: board DTB not built: $BOARD_DTB_FILE (BOARD_DTB=$BOARD_DTB)"
        echo "Available DTBs:"; find "$KERNEL_OUT/dtb" -name '*.dtb' | head
        exit 1
    fi
    if [ -f "$BOARD_DTB_FILE" ] && [ -f "$KERNEL_OUT/Image" ]; then
        # The Milk-V Duo 256M debug serial is ttyS0 for the RISC-V core and
        # ttyAMA0 for the ARM core; rootfs lives on mmcblk0p2.
        # The board has ONLY 256 MB of DRAM (SG2002 SiP). The vendor DTB/U-Boot
        # describe 512 MB (shared DTS across the 256M/512M family), so we MUST
        # cap Linux to the real 256 MB or it crashes touching absent RAM.
        # cma=32M keeps the vendor camera/NPU reservations from eating it all.
        BOOT_CONSOLE="ttyS0"
        [ "$ARCH_TARGET" = "arm64" ] && BOOT_CONSOLE="ttyAMA0"
        BOOTARGS="console=${BOOT_CONSOLE},115200 earlycon mem=256M cma=32M root=/dev/mmcblk0p2 rootwait rw"
        # The vendor U-Boot (in fip.bin) selects the FIT config by an exact name.
        # From the official Duo 256M SDK image these are:
        #   riscv: config-sg2002_milkv_duo256m_musl_riscv64_sd
        #   arm64: config-sg2002_milkv_duo256m_glibc_arm64_sd
        if [ "$ARCH_TARGET" = "arm64" ]; then
            FIT_CONFIG="config-sg2002_milkv_duo256m_glibc_arm64_sd"
        else
            FIT_CONFIG="config-sg2002_milkv_duo256m_musl_riscv64_sd"
        fi
        sed -e "s|__IMAGE__|$KERNEL_OUT/Image|g" \
            -e "s|__DTB__|$BOARD_DTB_FILE|g" \
            -e "s|__ARCH__|$ARCH_TARGET|g" \
            -e "s|__KERNEL_LOAD__|0x80200000|g" \
            -e "s|__FDT_LOAD__|0x82200000|g" \
            -e "s|__CONFIG_NAME__|$FIT_CONFIG|g" \
            -e "s|__BOOTARGS__|bootargs = \"${BOOTARGS}\";|g" \
            -e "s|__BOOTARGS_CFG__|bootargs = \"${BOOTARGS}\";|g" \
            /project/multi.its.in > "$OUTDIR/multi.its"
        mkimage -f "$OUTDIR/multi.its" "$OUTDIR/boot.sd" >/dev/null 2>&1 && \
            echo "FIT boot.sd built OK." || echo "WARNING: mkimage boot.sd failed"
    else
        echo "WARNING: missing Image/DTB, cannot build boot.sd"
    fi
else
    echo "WARNING: mkimage not found, cannot build boot.sd FIT image"
fi

echo "Setting root password"
sed -i "s|^root:[^:]*:|root:$PASSWORD_HASH:|" "$ROOTFS_DIR/etc/shadow"

echo "Generating SD Card Image..."
IMG_NAME="alpine-milkv-$BOARD-$ARCH_TARGET"
dd if=/dev/zero of="$OUTDIR/swap.img" bs=1M count=256 2>/dev/null
mkswap "$OUTDIR/swap.img" >/dev/null
fakeroot genimage --rootpath "$ROOTFS_DIR" --config ./genimage.cfg --inputpath "$OUTDIR" --outputpath "$OUTDIR"
mv "$OUTDIR/alpine-milkv.img" "$OUTDIR/$IMG_NAME.img"

echo ""
echo "============================================"
echo " BUILD COMPLETE!"
echo "============================================"
echo "Kernel: $KERNEL_DISPLAY"
echo "Arch:   $ARCH_TARGET ($ALPINE_ARCH)"
echo "Patches: $APPLIED applied, $SKIPPED skipped"
echo "Image: $IMG_NAME.img (in outputs/ as alpine-milkv-duo256m-$ARCH_TARGET.img)"
echo "Size:  $(ls -lh "$OUTDIR/$IMG_NAME.img" | awk '{print $5}')"
echo ""
echo "Patch report: $ARCH_TARGET/patch-report.txt"
echo ""
echo "Flash with:"
echo "  sudo dd if=outputs/alpine-milkv-duo256m-$ARCH_TARGET.img of=/dev/sdX bs=4M status=progress"
echo "============================================"
