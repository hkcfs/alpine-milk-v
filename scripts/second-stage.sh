#!/bin/sh
set -e

BOARD=$1
HNAME=$2
PASSWORD=$3
# $4 (WIRELESS) is accepted for interface compatibility with build.sh but is
# unused: the Milk-V Duo 256M has no WiFi/BT radio on board.
# shellcheck disable=SC2034
WIRELESS=$4

[ -z "$BOARD" ] && { echo "No board!"; exit 1; }
[ -z "$HNAME" ] && { echo "No hostname!"; exit 1; }

ALPINE_MIRROR=https://dl-cdn.alpinelinux.org/alpine
ALPINE_VERSION=v3.24

echo "Configuring APK repositories..."
mkdir -p /etc/apk
cat > /etc/apk/repositories <<EOF
$ALPINE_MIRROR/$ALPINE_VERSION/main
$ALPINE_MIRROR/$ALPINE_VERSION/community
EOF

echo "Updating package index..."
apk update

echo "Installing base packages..."
apk add --no-cache \
    musl \
    musl-utils \
    openssh-server \
    openssh-client \
    sudo \
    curl \
    wget \
    e2fsprogs \
    dosfstools \
    parted \
    util-linux \
    chrony \
    openrc \
    eudev

echo "Installing network packages..."
apk add --no-cache \
    iproute2 \
    iptables \
    ethtool

echo "Installing tools..."
apk add --no-cache \
    vim \
    nano \
    htop \
    kmod

# Install custom out-of-tree packages from the repo's packages/ tree.
# packages/userspace/*.apk are installed into the rootfs; packages/kernel-modules
# holds out-of-tree kernel modules. The kernel modules themselves are installed
# by build.sh into /lib/modules/<kver>/ (kernel + extra/); do not re-copy them
# here - `uname -r` inside a chroot returns the HOST kernel, so KVER can never
# match the target one. A depmod run happens after kmod is installed.
if [ -d /packages ]; then
    echo "Installing custom userspace packages..."
    for apk_pkg in /packages/userspace/*.apk; do
        [ -e "$apk_pkg" ] || continue
        apk add --allow-untrusted --no-cache "$apk_pkg"
    done

    echo "Installing packaged firmware..."
    if [ -d /packages/firmware ]; then
        mkdir -p /lib/firmware
        cp -r /packages/firmware/* /lib/firmware/ 2>/dev/null || true
    fi
fi

# Helper scripts shipped as source (packages/userspace-src/<tool>/<files>).
if [ -d /packages/userspace-src ]; then
    echo "Installing userspace helper scripts..."
    mkdir -p /usr/local/bin
    for tool in /packages/userspace-src/*/; do
        [ -d "$tool" ] || continue
        for f in "$tool"*; do
            [ -f "$f" ] || continue
            case "$(basename "$f")" in
                *-init) : ;;  # openrc service, handled below
                *) cp "$f" /usr/local/bin/; chmod +x "/usr/local/bin/$(basename "$f")" ;;
            esac
        done
        svc=$(ls "$tool"*-init 2>/dev/null | head -1)
        if [ -n "$svc" ]; then
            cp "$svc" /etc/init.d/ 2>/dev/null || true
            chmod +x "/etc/init.d/$(basename "$svc")" 2>/dev/null || true
            rc-update add "$(basename "$svc")" default 2>/dev/null || true
        fi
    done
    [ -f /etc/milkv-usb-mode ] || echo ncm > /etc/milkv-usb-mode
fi

# Evidence + overlay helpers (phases 01-06).
mkdir -p /usr/local/bin
for helper in hw-probe.sh hw-selftest.sh apply-overlays.sh; do
    if [ -f "/$helper" ]; then
        cp "/$helper" /usr/local/bin/
        chmod +x "/usr/local/bin/$helper"
    fi
done

# Regenerate modules.dep / modules.*.map for every installed kernel version.
# build.sh has already placed /lib/modules/<kver>/... in this rootfs. Run the
# target kmod INSIDE the chroot - host `depmod` would write the wrong format
# for a different architecture - and note that `uname -r` inside a chroot
# returns the HOST kernel, so use the directory name instead.
# kmod was installed above.
echo "Running depmod for installed kernel modules..."
for kv in /lib/modules/*; do
    [ -d "$kv" ] || continue
    depmod "$(basename "$kv")" 2>/dev/null \
        || echo "  WARNING: depmod failed for $(basename "$kv")"
done

# DT overlays: enable the H.264 encoder + JPEG unit by default (the
# video-codec overlay), and offer the rest commented out. The overlay is
# what turns the CODA980 node on; without it the encoder never probes.
if [ ! -f /etc/overlays.conf ]; then
    {
        echo "# One overlay per line: the .dtbo name from /boot/overlays."
        echo "video-codec"
        echo "#usb-device"
        echo "#i2c1"
        echo "#i2c4"
        echo "#pwm0"
        echo "#pwm1"
        echo "#spi3"
        echo "#uart1"
        echo "#uart2"
        echo "#c906l"
    } > /etc/overlays.conf
fi

echo "Configuring system..."

# Set hostname
echo "$HNAME" > /etc/hostname

# Set root password
echo "root:$PASSWORD" | chpasswd

# Configure networking
cat > /etc/network/interfaces <<EOF
# Loopback
auto lo
iface lo inet loopback

# Ethernet
auto eth0
iface eth0 inet dhcp
EOF

# Enable services
rc-update add eudev boot 2>/dev/null || true
rc-update add hwclock boot 2>/dev/null || true
rc-update add sshd default 2>/dev/null || true
rc-update add networking default 2>/dev/null || true
rc-update add chronyd default 2>/dev/null || true

# Configure fstab
cat > /etc/fstab <<EOF
# <file system>	<mount pt>	<type>	<options>	<dump>	<pass>
/dev/root	/		ext4	rw,noatime	0	1
proc		/proc		proc	defaults	0	0
devpts		/dev/pts	devpts	defaults,gid=5,mode=620,ptmxmode=0666	0	0
tmpfs		/dev/shm	tmpfs	mode=0777	0	0
tmpfs		/tmp		tmpfs	mode=1777	0	0
tmpfs		/run		tmpfs	mode=0755,nosuid,nodev,size=64M	0	0
sysfs		/sys		sysfs	defaults	0	0
EOF

# Enable SSH root login
mkdir -p /etc/ssh
cat > /etc/ssh/sshd_config <<EOF
PermitRootLogin yes
PasswordAuthentication yes
EOF

# Ensure a login prompt (getty) on the serial console. The Milk-V Duo console
# and QEMU 'virt' both use ttyS0 @ 115200. Without this, boot completes but no
# login: prompt ever appears on the serial line.
touch /etc/inittab
if ! grep -q "^ttyS0:" /etc/inittab; then
    echo "ttyS0::respawn:/sbin/getty -L 115200 ttyS0 vt100" >> /etc/inittab
fi

# Create first-boot script
mkdir -p /usr/libexec/milkv
cat > /usr/libexec/milkv/first-boot.sh <<'BOOTEOF'
#!/bin/sh
echo "First Boot: Expanding root partition..."
parted -s -a opt /dev/mmcblk0 "resizepart 2 100%"
resize2fs /dev/mmcblk0p2 2>/dev/null || true

echo "First Boot: Generating SSH keys..."
ssh-keygen -A

echo "First Boot: Running hardware self-test..."
/usr/local/bin/hw-selftest.sh || echo "First Boot: self-test reported failures (see /var/log/hw-selftest.log)"

echo "First Boot: Done"
rc-update del milkv-first-boot default 2>/dev/null || true
rm -f /etc/runlevels/default/milkv-first-boot
BOOTEOF
chmod +x /usr/libexec/milkv/first-boot.sh

# OpenRC service that applies the DT overlays at boot (configfs). The
# video-codec overlay is what enables the CODA980 H.264 encoder and the
# JPEG unit; without it they never probe.
cat > /etc/init.d/milkv-overlays <<'OVEREOF'
#!/sbin/openrc-run
# shellcheck shell=sh disable=SC2034
description="Apply Milk-V device tree overlays"
depend() {
    need localmount
    after modules devfs
}
start() {
    ebegin "Applying DT overlays"
    /usr/local/bin/apply-overlays.sh >/dev/null 2>&1
    eend 0
}
OVEREOF
chmod +x /etc/init.d/milkv-overlays
rc-update add milkv-overlays default 2>/dev/null || true

# Create OpenRC init script for first boot
cat > /etc/init.d/milkv-first-boot <<'INITEOF'
#!/sbin/openrc-run

description="Milk-V Duo First Boot Setup"

depend() {
    need localmount
    before basic.services
}

start() {
    if [ ! -f /var/lib/milkv/first-boot-done ]; then
        /usr/libexec/milkv/first-boot.sh
        mkdir -p /var/lib/milkv
        touch /var/lib/milkv/first-boot-done
    fi
}
INITEOF
chmod +x /etc/init.d/milkv-first-boot
rc-update add milkv-first-boot default 2>/dev/null || true

# Configure sysctl
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/99-milkv.conf <<EOF
vm.swappiness=10
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF

# Set timezone
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
echo "UTC" > /etc/timezone

# Clean up
rm -f /second-stage.sh /first-boot.sh
rm -rf /packages   # sources/blobs already installed above; keep the image lean
apk cache clean 2>/dev/null || true
rm -rf /tmp/*

echo "Second stage rootfs setup complete."
