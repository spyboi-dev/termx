#!/bin/bash
# Patch the live slim rootfs tree for fix11: DNS hardening and the
# USB passthrough client tooling. Every step here mirrors
# configure-rootfs-slim.sh exactly — that script is the source of
# truth, this patch is the iterative shortcut for the live tree
# (see rebuild-image.sh).
#
# DNS: /etc/resolv.conf lists the runtime's SLiRP nameserver
# (10.0.2.3) first with public resolvers behind it, systemd-resolved
# is masked, DHCP carries no DNS, and a tmpfiles.d rule re-asserts
# the file's content and mode 0644 at every boot (an overlay copy
# at mode 640 shadowed the shipped file across image updates and
# broke guest DNS on device 2026-12-12).
#
# USB: usbip, usbutils, adb and fastboot are installed; the termx
# user joins plugdev and dialout; a udev rule makes passed-through
# USB devices openable through plugdev; tx-usbip-attach polls the
# host app's USB/IP export list (10.0.2.2:3240) and attaches every
# exported device to the guest's virtual host controller.
#
# Usage: ./patch-rootfs-fix11.sh   (run from rootfs-build/)
# SPDX-License-Identifier: GPL-2.0-or-later
set -e
cd "$(dirname "$0")"
ROOTFS="$PWD/rootfs-slim"
LOG="$PWD/patch-fix11.log"
exec > >(tee -a "$LOG") 2>&1
echo "=== TermX slim rootfs fix11 patch started $(date -u +%FT%TZ) ==="

[ -d "$ROOTFS" ] || { echo "FATAL: live tree $ROOTFS is missing" >&2; exit 1; }

cleanup_mounts() {
  umount "$ROOTFS/dev/pts" 2>/dev/null || true
  umount "$ROOTFS/dev" 2>/dev/null || true
  umount "$ROOTFS/sys" 2>/dev/null || true
  umount "$ROOTFS/proc" 2>/dev/null || true
}

# Restore the real chown/chgrp only if the diversion is active
# (the .real file exists); otherwise rm would delete the real binary.
restore_chown() {
  for tool in chown chgrp; do
    if [ -f "$ROOTFS/usr/bin/$tool.real" ]; then
      rm -f "$ROOTFS/usr/bin/$tool"
      chroot "$ROOTFS" /usr/bin/dpkg-divert --remove --rename "/usr/bin/$tool" >/dev/null 2>&1 || true
    fi
  done
}

full_cleanup() {
  restore_chown
  rm -f "$ROOTFS/usr/bin/qemu-aarch64-static"
  cleanup_mounts
}
trap full_cleanup EXIT

# 1. binfmt qemu-aarch64 (same as build-rootfs-slim.sh setup_binfmt).
mkdir -p /proc/sys/fs/binfmt_misc
mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  cat /usr/lib/binfmt.d/qemu-aarch64.conf > /proc/sys/fs/binfmt_misc/register
fi
cp /usr/bin/qemu-aarch64-static "$ROOTFS/usr/bin/"
chroot "$ROOTFS" /bin/uname -m | grep -q aarch64 || { echo "FATAL: qemu-aarch64 binfmt is not working" >&2; exit 1; }
echo "   binfmt qemu-aarch64 OK (chroot uname -m = aarch64)"

# 2. chown/chgrp diversion (the VM sandbox denies chown; see build-rootfs-slim.sh).
for tool in chown chgrp; do
  chroot "$ROOTFS" /usr/bin/dpkg-divert --add --rename --divert "/usr/bin/$tool.real" "/usr/bin/$tool" >/dev/null 2>&1 || true
  printf '#!/bin/sh\n# No-op: the build sandbox denies chown/chgrp (see build-rootfs-slim.sh).\nexit 0\n' > "$ROOTFS/usr/bin/$tool"
  chmod +x "$ROOTFS/usr/bin/$tool"
done
echo "   chown/chgrp diverted to no-op shims"

# 3. mounts + resolv.conf (same as build-rootfs-slim.sh). The host
# resolv.conf serves apt during this patch only; the guest file is
# written in step 7, after apt is done.
mount -t proc proc "$ROOTFS/proc" 2>/dev/null || true
mount -t sysfs sys "$ROOTFS/sys" 2>/dev/null || true
mount --bind /dev "$ROOTFS/dev" 2>/dev/null || true
mount -t devpts devpts "$ROOTFS/dev/pts" 2>/dev/null || true
rm -f "$ROOTFS/etc/resolv.conf"
cp /etc/resolv.conf "$ROOTFS/etc/resolv.conf"

# 4. Proxy: pin the chroot's apt to the IPv6 literal (same as build-rootfs-slim.sh).
PROXY6=$(getent ahosts hatch-egress-proxy 2>/dev/null | awk '$1 ~ /:/ {print $1; exit}')
if [ -z "$PROXY6" ]; then
  PROXY6=$(awk '$1 == "nameserver" && $2 ~ /:/ {print $2; exit}' /etc/resolv.conf)
fi
if [ -n "$PROXY6" ] && [ -n "$http_proxy" ]; then
  PROXY6URL="${http_proxy/hatch-egress-proxy/[$PROXY6]}"
  export http_proxy="$PROXY6URL" https_proxy="$PROXY6URL" \
    HTTP_PROXY="$PROXY6URL" HTTPS_PROXY="$PROXY6URL" \
    ALL_PROXY="$PROXY6URL" all_proxy="$PROXY6URL"
  echo "   chroot proxy pinned to IPv6 literal [$PROXY6]"
fi

# 5. apt update + install the USB tooling (same retry shape and
# flags as configure-rootfs-slim.sh: only the main trixie index
# matters, install up to 3 times).
echo "== apt-get update (inside chroot)"
for i in 1 2 3 4 5; do
  out=$(TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/apt-get update -o Acquire::Queue-Mode=access 2>&1) || true
  echo "$out" | grep "Failed to fetch" || true
  echo "$out" | tail -2
  if ! echo "$out" | grep -q "Failed to fetch http://deb.debian.org/debian/dists/trixie/InRelease"; then
    echo "   apt-get update OK"
    break
  fi
  echo "   apt-get update failed to fetch the main trixie index (attempt $i/5), retrying in 15s..."
  [ "$i" = 5 ] && { echo "FATAL: apt-get update still failing after 5 attempts" >&2; exit 1; }
  sleep 15
done

echo "== apt-get install usbip usbutils adb fastboot (inside chroot)"
for i in 1 2 3; do
  if TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/apt-get install -o Acquire::Queue-Mode=access -y --no-install-recommends usbip usbutils adb fastboot; then
    echo "   apt-get install usbip usbutils adb fastboot OK"
    break
  fi
  echo "   apt-get install failed (attempt $i/3), retrying in 15s..."
  [ "$i" = 3 ] && { echo "FATAL: apt-get install usbip usbutils adb fastboot still failing after 3 attempts" >&2; exit 1; }
  sleep 15
done

# 6. Verify the USB tools are really in the tree and run.
echo "== verify USB tools"
for pkg in usbip usbutils adb fastboot; do
  grep -q "^Package: $pkg$" "$ROOTFS/var/lib/dpkg/status" || { echo "FATAL: $pkg not in dpkg status" >&2; exit 1; }
done
USBIP_BIN=""
[ -x "$ROOTFS/usr/sbin/usbip" ] && USBIP_BIN=/usr/sbin/usbip
[ -x "$ROOTFS/usr/bin/usbip" ] && USBIP_BIN=/usr/bin/usbip
[ -n "$USBIP_BIN" ] || { echo "FATAL: usbip binary missing from the tree" >&2; exit 1; }
[ -x "$ROOTFS/usr/bin/lsusb" ] || { echo "FATAL: /usr/bin/lsusb missing from the tree" >&2; exit 1; }
[ -x "$ROOTFS/usr/bin/adb" ] || { echo "FATAL: /usr/bin/adb missing from the tree" >&2; exit 1; }
[ -x "$ROOTFS/usr/bin/fastboot" ] || { echo "FATAL: /usr/bin/fastboot missing from the tree" >&2; exit 1; }
TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/lsusb --version >/dev/null || { echo "FATAL: lsusb --version failed under qemu" >&2; exit 1; }
TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/adb version >/dev/null || { echo "FATAL: adb version failed under qemu" >&2; exit 1; }
TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/fastboot --version >/dev/null || { echo "FATAL: fastboot --version failed under qemu" >&2; exit 1; }
# usbip exits 1 on usage and on `port` without vhci_hcd loaded, so
# the runnable proof is its usage text, not a zero exit code.
TMPDIR=/tmp chroot "$ROOTFS" "$USBIP_BIN" 2>&1 | grep -qi "^usage: usbip" || { echo "FATAL: usbip did not print usage under qemu (binary not runnable)" >&2; exit 1; }
echo "   usbip ($USBIP_BIN), lsusb, adb, fastboot installed and run under qemu"

# apt cache cleanup (mirrors the cleanup section of
# configure-rootfs-slim.sh: downloaded .debs do not ship).
chroot "$ROOTFS" /usr/bin/apt-get clean
rm -f "$ROOTFS"/var/cache/apt/archives/*.deb

# 7. DNS hardening (mirrors the networking section of
# configure-rootfs-slim.sh). The guest resolv.conf is written now
# that apt no longer needs the host one.
echo "== DNS hardening"
cat > "$ROOTFS/etc/systemd/network/10-eth0.network" <<'EOF'
[Match]
Name=eth0
[Network]
DHCP=yes
[DHCPv4]
UseDNS=false
UseDomains=false
EOF
# Mask resolved and drop its enable symlink: a fresh build never
# enables it, and the mask alone would leave the wants symlink
# behind as dead weight.
chroot "$ROOTFS" /usr/bin/systemctl mask systemd-resolved.service
rm -f "$ROOTFS/etc/systemd/system/sysinit.target.wants/systemd-resolved.service" \
      "$ROOTFS/etc/systemd/system/multi-user.target.wants/systemd-resolved.service"
[ -L "$ROOTFS/etc/systemd/system/systemd-resolved.service" ] \
  && [ "$(readlink "$ROOTFS/etc/systemd/system/systemd-resolved.service")" = "/dev/null" ] \
  || { echo "FATAL: systemd-resolved is not masked" >&2; exit 1; }
rm -f "$ROOTFS/etc/resolv.conf"
cat > "$ROOTFS/etc/resolv.conf" <<'EOF'
# TermX: SLiRP DNS first (10.0.2.3); public resolvers answer when it fails.
nameserver 10.0.2.3
nameserver 1.1.1.1
nameserver 8.8.8.8
options timeout:2 attempts:2
EOF
mkdir -p "$ROOTFS/etc/tmpfiles.d"
cat > "$ROOTFS/etc/tmpfiles.d/termx-resolv.conf" <<'EOF'
f+ /etc/resolv.conf 0644 root root - # TermX: SLiRP DNS first (10.0.2.3); public resolvers answer when it fails.\nnameserver 10.0.2.3\nnameserver 1.1.1.1\nnameserver 8.8.8.8\noptions timeout:2 attempts:2\n
EOF
grep -q "^nameserver 10.0.2.3$" "$ROOTFS/etc/resolv.conf" || { echo "FATAL: guest resolv.conf not written" >&2; exit 1; }
echo "   resolv.conf (10.0.2.3 + fallbacks), tmpfiles re-assert, resolved masked, DHCP UseDNS=false"

# 8. USB passthrough client files (mirror configure-rootfs-slim.sh).
echo "== USB passthrough client"
mkdir -p "$ROOTFS/etc/udev/rules.d"
cat > "$ROOTFS/etc/udev/rules.d/99-termx-usb.rules" <<'EOF'
# TermX USB passthrough: every passed-through USB device is openable by
# the termx user (adb, fastboot, lsusb, libusb tools) through plugdev.
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", GROUP="plugdev", MODE="0660"
EOF
cat > "$ROOTFS/etc/default/tx-usbip" <<'EOF'
# Host the TermX app exports USB devices from (USB/IP, TCP 3240).
TX_USBIP_HOST=10.0.2.2
EOF
cat > "$ROOTFS/usr/local/bin/tx-usbip-attach" <<'EOF'
#!/bin/bash
# TermX USB passthrough client: attach every USB device the host app
# exports over USB/IP so guest tools see it as a local USB device.
set -u
TX_USBIP_HOST=10.0.2.2
[ -r /etc/default/tx-usbip ] && . /etc/default/tx-usbip
# vhci is built into the TermX kernel; modprobe only covers kernels
# that ship it as a module.
modprobe vhci-hcd 2>/dev/null || true
if [ ! -d /sys/devices/platform/vhci ]; then
  echo "tx-usbip-attach: kernel has no USB/IP virtual host controller (CONFIG_USBIP_VHCI_HCD); USB passthrough unavailable" >&2
  while [ ! -d /sys/devices/platform/vhci ]; do sleep 30; done
fi
while true; do
  exported=$(usbip list -r "$TX_USBIP_HOST" 2>/dev/null | sed -n 's/^[[:space:]]*\([0-9][0-9]*-[0-9][0-9.]*\):.*/\1/p')
  attached=$(usbip port 2>/dev/null | sed -n 's|.*usbip://[^/]*/\([0-9][0-9.-]*\).*|\1|p')
  for busid in $exported; do
    case " $attached " in
      *" $busid "*) ;;
      *) usbip attach -r "$TX_USBIP_HOST" -b "$busid" ;;
    esac
  done
  sleep 2
done
EOF
chmod 755 "$ROOTFS/usr/local/bin/tx-usbip-attach"
cat > "$ROOTFS/etc/systemd/system/tx-usbip-attach.service" <<'EOF'
[Unit]
Description=TermX USB passthrough client (USB/IP attach loop)
Documentation=https://github.com/spyboi-dev/termx
After=network.target systemd-udevd.service

[Service]
Type=simple
ExecStart=/usr/local/bin/tx-usbip-attach
Restart=always
RestartSec=2
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$ROOTFS/etc/systemd/system/tx-usbip-attach.service"
chroot "$ROOTFS" /usr/bin/systemctl enable tx-usbip-attach.service
[ -L "$ROOTFS/etc/systemd/system/multi-user.target.wants/tx-usbip-attach.service" ] \
  || { echo "FATAL: tx-usbip-attach enable symlink missing" >&2; exit 1; }
echo "   udev rule, /etc/default/tx-usbip, tx-usbip-attach + service (enabled)"

# 9. termx joins plugdev and dialout (configure-rootfs-slim.sh puts
# them in useradd -G for fresh builds; the live user exists, so
# usermod is the mirror).
echo "== termx groups"
chroot "$ROOTFS" /usr/sbin/usermod -aG plugdev,dialout termx
grep -q "^plugdev:.*termx" "$ROOTFS/etc/group" || { echo "FATAL: termx not in plugdev" >&2; exit 1; }
grep -q "^dialout:.*termx" "$ROOTFS/etc/group" || { echo "FATAL: termx not in dialout" >&2; exit 1; }
echo "   termx in sudo, plugdev, dialout"

# 10. /etc/hosts gains the host alias (mirror configure-rootfs-slim.sh).
cat > "$ROOTFS/etc/hosts" <<'EOF'
127.0.0.1 localhost
127.0.1.1 iphone
10.0.2.2 termx-host
::1 localhost ip6-localhost ip6-loopback
EOF

# 11. Config file permissions (the fix11 additions to the chmod 644
# list in configure-rootfs-slim.sh; the rest of the list is already
# 644 in the tree).
chmod 644 "$ROOTFS/etc/systemd/system/tx-usbip-attach.service" \
  "$ROOTFS/etc/udev/rules.d/99-termx-usb.rules" "$ROOTFS/etc/default/tx-usbip" \
  "$ROOTFS/etc/systemd/network/10-eth0.network" "$ROOTFS/etc/resolv.conf" \
  "$ROOTFS/etc/tmpfiles.d/termx-resolv.conf" "$ROOTFS/etc/hosts"
[ "$(stat -c%a "$ROOTFS/etc/resolv.conf")" = "644" ] || { echo "FATAL: resolv.conf is not mode 644" >&2; exit 1; }
echo "   fix11 config files at mode 644"

# 12. The localhost bridge stays v3 (fix10); fix11 does not touch it.
strings "$ROOTFS/usr/local/bin/tx-vsock-bridge" | grep -q "winsize: open /dev/ttyS0" \
  || { echo "FATAL: tx-vsock-bridge lost the v3 winsize handler" >&2; exit 1; }
echo "   tx-vsock-bridge still v3 (winsize handler present)"

# 13. Units parse (same non-fatal verify as configure-rootfs-slim.sh).
chroot "$ROOTFS" /usr/bin/systemd-analyze verify default.target multi-user.target serial-getty@ttyS0.service systemd-networkd.service tx-vsock-bridge.service tx-usbip-attach.service || echo "systemd-analyze verify reported issues (see above)"

# 14. Restore real chown/chgrp, verify, remove qemu, unmount.
restore_chown
chroot "$ROOTFS" /usr/bin/chown --version | head -1 || { echo "FATAL: real chown was not restored" >&2; exit 1; }
echo "   real chown/chgrp restored"
rm -f "$ROOTFS/usr/bin/qemu-aarch64-static"
cleanup_mounts
trap - EXIT

echo "=== TermX slim rootfs fix11 patch finished $(date -u +%FT%TZ) ==="
