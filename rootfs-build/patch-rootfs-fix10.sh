#!/bin/bash
# Patch the live slim rootfs tree for fix10: install the localhost
# bridge (tx-vsock-bridge) v3 with the live winsize push. The bridge
# gains the port-1 control request: the TermX app sends the
# terminal's live rows and cols over vsock (port 1, then rows and
# cols as big-endian uint16_t), and the bridge applies TIOCSWINSZ
# to /dev/ttyS0 and SIGWINCHes the foreground process group, so the
# shell and the app in front reflow to the terminal's live size (a
# pinch zoom, a rotation, the keyboard showing). On fix9 and older
# the bridge treats port 1 as a TCP forward to 127.0.0.1:1, fails,
# and closes cleanly — harmless, the size simply is not applied
# until the image is updated.
#
# The bridge is rebuilt from rootfs-build/tx-vsock-bridge.c with
# the cross compiler (aarch64-linux-gnu-gcc -static -O2), the same
# command the header comment documents. If the cross compiler is
# not installed, the script falls back to a prebuilt binary at
# rootfs-build/tx-vsock-bridge (the fix8 pattern) — but only if
# that binary carries the fix10 handler (checked with strings).
# The systemd unit is unchanged from fix8 (same ExecStart, same
# Restart=always), so it is not rewritten here.
#
# Usage: ./patch-rootfs-fix10.sh   (run from rootfs-build/)
# SPDX-License-Identifier: GPL-2.0-or-later
set -e
cd "$(dirname "$0")"
ROOTFS="$PWD/rootfs-slim"
LOG="$PWD/patch-fix10.log"
exec > >(tee -a "$LOG") 2>&1
echo "=== TermX slim rootfs fix10 patch started $(date -u +%FT%TZ) ==="

[ -d "$ROOTFS" ] || { echo "FATAL: live tree $ROOTFS is missing" >&2; exit 1; }
[ -f tx-vsock-bridge.c ] || { echo "FATAL: tx-vsock-bridge.c is missing" >&2; exit 1; }

echo "== localhost bridge binary (v3, port-1 winsize)"
if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
  aarch64-linux-gnu-gcc -static -O2 -o tx-vsock-bridge tx-vsock-bridge.c
  echo "   built from tx-vsock-bridge.c with aarch64-linux-gnu-gcc"
else
  echo "   cross compiler not installed; using a prebuilt binary"
  [ -f tx-vsock-bridge ] || { echo "FATAL: no aarch64-linux-gnu-gcc and no prebuilt tx-vsock-bridge binary — install gcc-aarch64-linux-gnu, or build the binary elsewhere (aarch64-linux-gnu-gcc -static -O2 -o tx-vsock-bridge tx-vsock-bridge.c) and place it here" >&2; exit 1; }
fi
# The fix10 handler must be in the binary: the winsize log string
# only exists in the v3 source.
strings tx-vsock-bridge | grep -q "winsize: open /dev/ttyS0" || { echo "FATAL: tx-vsock-bridge binary does not carry the fix10 winsize handler — rebuild it from the current tx-vsock-bridge.c" >&2; exit 1; }
file tx-vsock-bridge | grep -q "ARM aarch64" || { echo "FATAL: bridge is not an aarch64 binary" >&2; exit 1; }
cp tx-vsock-bridge "$ROOTFS/usr/local/bin/tx-vsock-bridge"
chmod 755 "$ROOTFS/usr/local/bin/tx-vsock-bridge"
file "$ROOTFS/usr/local/bin/tx-vsock-bridge" | grep -q "ARM aarch64" || { echo "FATAL: installed bridge is not an aarch64 binary" >&2; exit 1; }
echo "   /usr/local/bin/tx-vsock-bridge installed ($(stat -c%s "$ROOTFS/usr/local/bin/tx-vsock-bridge") bytes, aarch64, static, v3 winsize)"

echo "== verify the bridge unit is still enabled"
[ -L "$ROOTFS/etc/systemd/system/multi-user.target.wants/tx-vsock-bridge.service" ] \
  && echo "   unit: enabled (symlink present)" || { echo "FATAL: enable symlink missing" >&2; exit 1; }
grep -q "^ExecStart=/usr/local/bin/tx-vsock-bridge$" "$ROOTFS/etc/systemd/system/tx-vsock-bridge.service" \
  && echo "   unit: ExecStart unchanged" || { echo "FATAL: unit ExecStart drifted" >&2; exit 1; }

echo "=== TermX slim rootfs fix10 patch finished $(date -u +%FT%TZ) ==="
