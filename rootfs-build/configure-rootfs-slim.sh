#!/bin/bash
# Runs INSIDE the arm64 Debian chroot (under qemu-aarch64-static).
# Configures the MINIMAL Debian trixie rootfs for TermX: systemd booting to
# multi-user.target, a serial getty with autologin on ttyS0 (the console the
# Kernarium runtime mirrors to the terminal view), user "termx" with
# passwordless sudo, DHCP networking via systemd-networkd, and nothing more
# than the essentials: working apt, curl/wget, nano, openssh-client.
# Users apt-install what they need after boot (python3, git, nodejs, ...).
# No Docker, no python, no node, no git, no build tools bundled.
# SPDX-License-Identifier: GPL-2.0-or-later
set -e
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
# Config files must be world-readable (644): on 2026-11-23 the image
# shipped /etc/resolv.conf and /etc/systemd/network/10-eth0.network at
# 660, so systemd-networkd could not read the .network file (eth0 stayed
# unmanaged, no DHCP, no IPv4, no route) and the termx user could not
# read resolv.conf (DNS failed for everyone but root). The chroot had a
# restrictive umask; force 022 here and chmod the files explicitly below.
umask 022

# The VM egress proxy (hatch-egress-proxy) resolves to an IPv6 address that
# works and an IPv4 pool that is dead from inside this chroot: apt under
# qemu picks IPv4 (Connection failed [IP: 198.18.19.77 3128]) while host
# tools pick IPv6 and succeed. Pin the hostname to its IPv6 address so apt
# always uses the working backend. The hostname section below overwrites
# /etc/hosts with the clean guest entries, so the pin never ships in the
# image. The IPv6 address is the cell gateway address, stable across boots.
PROXY6=$(getent ahosts hatch-egress-proxy 2>/dev/null | awk '$1 ~ /:/ {print $1; exit}')
if [ -z "$PROXY6" ]; then
  PROXY6=$(awk '$1 == "nameserver" && $2 ~ /:/ {print $2; exit}' /etc/resolv.conf)
fi
if [ -n "$PROXY6" ] && ! grep -q hatch-egress-proxy /etc/hosts; then
  echo "$PROXY6 hatch-egress-proxy" >> /etc/hosts
  echo "pinned hatch-egress-proxy to $PROXY6 in /etc/hosts"
fi

echo "== apt sources"
cat > /etc/apt/sources.list <<'EOF'
deb http://deb.debian.org/debian trixie main contrib non-free-firmware
deb http://deb.debian.org/debian-security trixie-security main contrib non-free-firmware
deb http://deb.debian.org/debian trixie-updates main contrib non-free-firmware
EOF

# The VM's egress proxy fails in bursts (Connection failed [IP:
# 198.18.3.1 3128]); a single apt failure must not kill the build.
# systemd-resolved is a separate package in trixie; it is installed so
# the unit exists to be masked below (the guest's DNS is the static
# /etc/resolv.conf; see the networking section).
# Retry update until no index fetch fails, and install up to 3 times.
apt_update_retry() {
  local i out
  for i in 1 2 3 4 5; do
    echo "apt-get update (attempt $i/5)"
    out=$(apt-get update -o Acquire::Queue-Mode=access 2>&1) || true
    echo "$out" | grep "Failed to fetch" || true
    echo "$out" | tail -2
    # Only the main trixie repo matters for this build: every package
    # installed here comes from main. trixie-security / trixie-updates
    # failing through the VM proxy is a warning, not a build failure
    # (the guest re-runs apt update on its own network later).
    if ! echo "$out" | grep -q "Failed to fetch http://deb.debian.org/debian/dists/trixie/InRelease"; then return 0; fi
    echo "apt-get update failed to fetch the main trixie index, retrying in 15s..."
    sleep 15
  done
  echo "apt-get update still failing after 5 attempts" >&2
  return 1
}

apt_install_retry() {
  local i
  for i in 1 2 3; do
    echo "apt-get install (attempt $i/3)"
    if apt-get install -o Acquire::Queue-Mode=access -y --no-install-recommends \
      systemd systemd-sysv systemd-resolved udev dbus \
      bash coreutils util-linux mount procps psmisc \
      apt dpkg ca-certificates debian-archive-keyring gnupg \
      sudo passwd adduser \
      iproute2 iputils-ping curl wget nano less tmux \
      openssh-client tar gzip xz-utils file \
      locales tzdata kmod bash-completion ncurses-base \
      systemd-timesyncd fastfetch \
      usbip usbutils adb fastboot \
      iptables; then
      return 0
    fi
    echo "apt-get install failed (attempt $i/3), retrying in 15s..."
    sleep 15
  done
  echo "apt-get install still failing after 3 attempts" >&2
  return 1
}

echo "== apt update"
apt_update_retry

echo "== install tools"
apt_install_retry

echo "== user termx (autologin on the console, passwordless sudo)"
useradd -m -s /bin/bash -G sudo,plugdev,dialout termx || true
echo 'termx:termx' | chpasswd
mkdir -p /etc/sudoers.d
echo 'termx ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/termx
chmod 440 /etc/sudoers.d/termx
passwd -l root || true

echo "== hostname"
echo 'iphone' > /etc/hostname
cat > /etc/hosts <<'EOF'
127.0.0.1 localhost
127.0.1.1 iphone
10.0.2.2 termx-host
::1 localhost ip6-localhost ip6-loopback
EOF

echo "== timezone + locale"
ln -sf /usr/share/zoneinfo/Asia/Kolkata /etc/localtime
echo 'Asia/Kolkata' > /etc/timezone
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen en_US.UTF-8
update-locale LANG=en_US.UTF-8

echo "== boot target: text multi-user, no GUI"
systemctl set-default multi-user.target

echo "== serial getty on ttyS0 with autologin"
systemctl enable serial-getty@ttyS0.service
mkdir -p /etc/systemd/system/serial-getty@ttyS0.service.d
cat > /etc/systemd/system/serial-getty@ttyS0.service.d/autologin.conf <<'EOF'
[Service]
# The terminal speaks xterm-256color (what the TermX view emulates).
Environment=TERM=xterm-256color
ExecStart=
ExecStart=-/sbin/agetty --autologin termx --noclear %I $TERM
EOF
# Belt and braces: the login shell exports the same TERM.
echo 'export TERM=xterm-256color' >> /home/termx/.bashrc
# Prompt shows the real user and host: termx@iphone normally,
# root@iphone after sudo su (bash turns \$ into # for root).
# Appended last in .bashrc so it wins over the default PS1 assignment,
# and also in /etc/bash.bashrc as a fallback.
echo "PS1='\\u@\\h:\\w\\\$ '" >> /home/termx/.bashrc
echo "PS1='\\u@\\h:\\w\\\$ '" >> /etc/bash.bashrc
# PATH: pip --user installs scripts to ~/.local/bin; put it on PATH by
# default so e.g. `igtools` works after `pip install --user`.
# Guarded so sourcing .bashrc twice does not keep prepending it.
echo '# TermX: pip --user installs scripts to ~/.local/bin; put it on PATH.' >> /home/termx/.bashrc
echo 'case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac' >> /home/termx/.bashrc
echo '# TermX: pip --user installs scripts to ~/.local/bin; put it on PATH.' >> /etc/bash.bashrc
echo 'case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac' >> /etc/bash.bashrc
# Useful aliases, so the first shell feels finished rather than bare.
# Appended to both bashrc files, like PS1 and PATH above.
echo '# TermX: a few useful aliases (ll, la, .., ff for fastfetch).' >> /home/termx/.bashrc
echo "alias ll='ls -alF'" >> /home/termx/.bashrc
echo "alias la='ls -A'" >> /home/termx/.bashrc
echo "alias ..='cd ..'" >> /home/termx/.bashrc
echo "alias ff='fastfetch'" >> /home/termx/.bashrc
echo '# TermX: a few useful aliases (ll, la, .., ff for fastfetch).' >> /etc/bash.bashrc
echo "alias ll='ls -alF'" >> /etc/bash.bashrc
echo "alias la='ls -A'" >> /etc/bash.bashrc
echo "alias ..='cd ..'" >> /etc/bash.bashrc
echo "alias ff='fastfetch'" >> /etc/bash.bashrc
# Terminal width: the terminal shows 48 columns (14 pt font on this
# iPhone), but the guest lays out for 80 by default, so long lines are
# cut at the right edge (fastfetch was the visible case). Set the tty
# width at login so programs wrap at the visible edge. Guarded to a
# real terminal; COLUMNS is the fallback for programs that read the
# variable instead of the winsize. Appended last, after PS1 and PATH.
#
# Honest limit (fix6): 48 is FIXED. It does not follow the phone's
# orientation or the terminal's pinch zoom, because the guest has no
# way to learn the terminal size: there is no winsize channel from
# the app to the guest (the runtime boot struct carries no terminal
# size for the shell), and the app never types a command into the
# terminal at boot, so nothing can re-run stty when the size
# changes. A login shell re-reads this at every login, so rotating
# the phone and opening a new shell still gets 48; landscape just
# wastes the extra width. Fixing it properly needs a runtime
# winsize channel, not a bashrc trick — do not fake one here. The
# same note is appended into the bashrc files below, so the limit is
# visible to anyone reading them.
echo '# TermX: the terminal shows 48 columns; set the tty width at login so programs wrap at the visible edge.' >> /home/termx/.bashrc
echo '# Fixed at 48: it does not follow the phone orientation or pinch zoom — the guest has no winsize channel from the app.' >> /home/termx/.bashrc
echo 'if [ -t 0 ]; then stty cols 48 2>/dev/null; export COLUMNS=48; fi' >> /home/termx/.bashrc
echo '# TermX: the terminal shows 48 columns; set the tty width at login so programs wrap at the visible edge.' >> /etc/bash.bashrc
echo '# Fixed at 48: it does not follow the phone orientation or pinch zoom — the guest has no winsize channel from the app.' >> /etc/bash.bashrc
echo 'if [ -t 0 ]; then stty cols 48 2>/dev/null; export COLUMNS=48; fi' >> /etc/bash.bashrc

echo "== networking: DHCP on eth0 via systemd-networkd"
mkdir -p /etc/systemd/network
cat > /etc/systemd/network/10-eth0.network <<'EOF'
[Match]
Name=eth0
[Network]
DHCP=yes
[DHCPv4]
UseDNS=false
UseDomains=false
EOF
systemctl enable systemd-networkd.service
# DNS: /etc/resolv.conf is the guest's DNS configuration. The runtime's
# SLiRP nameserver (10.0.2.3) is first; the public resolvers after it
# answer when it fails (SERVFAIL or timeout), so a stale host-side
# resolver cannot take guest DNS down with it. systemd-resolved is
# masked and DHCP carries no DNS, so nothing replaces the file; the
# resolved stub resolv.conf broke resolution on device ("Temporary
# failure resolving 'deb.debian.org'").
systemctl mask systemd-resolved.service
rm -f /etc/resolv.conf
cat > /etc/resolv.conf <<'EOF'
# TermX: SLiRP DNS first (10.0.2.3); public resolvers answer when it fails.
nameserver 10.0.2.3
nameserver 1.1.1.1
nameserver 8.8.8.8
options timeout:2 attempts:2
EOF
# Re-assert the file at every boot: the persistent overlay can shadow
# the shipped copy across image updates (an overlay resolv.conf at
# mode 640, unreadable by the termx user, broke guest DNS on device
# 2026-12-12 while eth0 and routing were healthy).
mkdir -p /etc/tmpfiles.d
cat > /etc/tmpfiles.d/termx-resolv.conf <<'EOF'
f+ /etc/resolv.conf 0644 root root - # TermX: SLiRP DNS first (10.0.2.3); public resolvers answer when it fails.\nnameserver 10.0.2.3\nnameserver 1.1.1.1\nnameserver 8.8.8.8\noptions timeout:2 attempts:2\n
EOF

echo "== localhost bridge: vsock to guest loopback (native localhost)"
# A service on guest 127.0.0.1:PORT is not reachable from the iPhone:
# the guest sits behind slirp NAT, outbound only, and the runtime's
# public API has no port-forward call. The runtime does expose a
# vsock stream to the guest, so tx-vsock-bridge listens on vsock
# 5999; the TermX app listens on the iPhone's 127.0.0.1:PORT and
# proxies each connection here, and the bridge forwards it to guest
# 127.0.0.1:PORT. The result is that a guest localhost service
# answers at the iPhone's localhost, the way it would on a native
# OS — for any port, any tool, any agent. The bridge also answers
# a port-0 control request with the guest's listening TCP ports
# (sock_diag, falling back to /proc/net/tcp), so the app mirrors
# them automatically with no per-port configuration. The binary is
# staged at /root/tx-vsock-bridge by the build (see
# build-rootfs-slim.sh); it is a static aarch64 binary built from
# rootfs-build/tx-vsock-bridge.c.
cp /root/tx-vsock-bridge /usr/local/bin/tx-vsock-bridge
chmod 755 /usr/local/bin/tx-vsock-bridge
cat > /etc/systemd/system/tx-vsock-bridge.service <<'EOF'
[Unit]
Description=TermX localhost bridge (vsock to guest loopback)
Documentation=https://github.com/spyboi-dev/termx

[Service]
Type=simple
ExecStart=/usr/local/bin/tx-vsock-bridge
Restart=always
RestartSec=2
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
chmod 644 /etc/systemd/system/tx-vsock-bridge.service
systemctl enable tx-vsock-bridge.service

echo "== USB passthrough client: USB/IP attach loop"
# The TermX app exports real USB devices plugged into the phone over
# USB/IP; the guest kernel's virtual host controller (vhci, built in)
# enumerates them as local USB devices, so adb, fastboot, lsusb,
# storage and serial tools work on them unchanged. tx-usbip-attach
# polls the app's export list and attaches every exported device;
# when the app drops a device's connection (unplug, app exit), vhci
# disconnects the virtual device itself, so no detach handling is
# needed here. The app listens behind the slirp gateway address
# 10.0.2.2:3240 (a guest forward in the runtime); /etc/default/tx-usbip
# overrides the host for other transports.
mkdir -p /etc/udev/rules.d
cat > /etc/udev/rules.d/99-termx-usb.rules <<'EOF'
# TermX USB passthrough: every passed-through USB device is openable by
# the termx user (adb, fastboot, lsusb, libusb tools) through plugdev.
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", GROUP="plugdev", MODE="0660"
EOF
cat > /etc/default/tx-usbip <<'EOF'
# Host the TermX app exports USB devices from (USB/IP, TCP 3240).
TX_USBIP_HOST=10.0.2.2
EOF
cat > /usr/local/bin/tx-usbip-attach <<'EOF'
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
chmod 755 /usr/local/bin/tx-usbip-attach
cat > /etc/systemd/system/tx-usbip-attach.service <<'EOF'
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
chmod 644 /etc/systemd/system/tx-usbip-attach.service
systemctl enable tx-usbip-attach.service

echo "== console: hide kernel suspend/resume chatter"
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/99-termx.conf <<'EOF'
# TermX: keep kernel power-management (suspend/resume) chatter off the
# console. Boot messages print before systemd-sysctl applies this, so
# they still show; later suspend/resume lines are hidden.
kernel.printk = 3 4 1 3
EOF

echo "== minimal fstab (root is mounted by the boot initrd; systemd mounts the API filesystems)"
cat > /etc/fstab <<'EOF'
# termx: root comes from the Kernarium boot ramdisk; nothing else to mount.
tmpfs /tmp tmpfs defaults,nosuid,nodev 0 0
EOF

echo "== motd"
cat > /etc/motd <<'EOF'
TermX — minimal Debian trixie on a real Linux kernel, inside iOS.
You are user "termx" (passwordless sudo). apt works, fastfetch is
installed (try "fastfetch"), and Docker runs too once installed:
"sudo apt install docker.io", then "sudo docker run hello-world".
Pinch to zoom the terminal; your files and installs live on the
data disk and survive reboots. A service on guest localhost
(127.0.0.1) is reachable from the iPhone at the same address.
EOF

echo "== pip: allow system-wide installs like TermX (PEP 668 off)"
# Debian trixie ships python3 with EXTERNALLY-MANAGED, so `pip3 install`
# refuses system-wide installs. This guest is a Termux-style single-user
# environment: pip installs are allowed by default. Note the marker file
# itself is not in this image (python3 is not bundled); it arrives with
# the python3 package when the user apt-installs it, so the fix is a
# pip config default, not deleting a file that is not here.
cat > /etc/pip.conf <<'EOF'
# TermX: Debian trixie blocks system-wide pip installs with PEP 668
# ("externally-managed-environment"). This guest is a Termux-style
# single-user environment, so pip installs are allowed by default and
# `pip3 install <pkg>` just works, like Termux. The venv/pipx route is
# still available for anyone who wants isolation.
[global]
break-system-packages = true
EOF

echo "== fastfetch: real hardware, not the virtual machine"
# The guest kernel does not know what phone it runs on, so fastfetch
# reports CPU "Unknown", Host "Virtual Machine" and a Kernarium virtual
# GPU. The config below reads ~/.config/termx/host, cpu and gpu with
# "command" modules — those files are written by older app builds only:
# since build d1e4491 the app writes nothing at boot (it never types a
# command into the terminal after boot, and the runtime boot struct has
# no kernel command line field to pass the device through), so on a
# fresh install the files do not exist and the value falls back to
# "Unknown" instead of a wrong device. A phone that ran an older build
# keeps its old values on its data disk. Everything else (OS, kernel,
# memory, disk, ...) stays auto-detected. The terminal is 48 columns
# wide, so line wrapping is on (fastfetch defaults it off) and long
# lines wrap at the edge instead of running off the right. The default
# Debian logo and module set are kept. fastfetch itself is installed
# by the apt list above (fix6) — the config used to ship without the
# binary, so out-of-box `fastfetch` was "command not found".
mkdir -p /home/termx/.config/fastfetch
cat > /home/termx/.config/fastfetch/config.jsonc <<'EOF'
{
  "$schema": "https://github.com/fastfetch-cli/fastfetch/raw/dev/doc/json_schema.json",
  // TermX: the guest kernel does not know what phone it runs on, so
  // fastfetch reports CPU "Unknown", Host "Virtual Machine" and a
  // Kernarium virtual GPU. The command modules below read
  // ~/.config/termx/host, cpu and gpu — files written by older app
  // builds only. Since app build d1e4491 the app writes nothing at
  // boot (it never types a command into the terminal, and the runtime
  // has no channel to pass the device model to the guest), so on a
  // fresh install the files do not exist and the value falls back to
  // "Unknown" instead of a wrong device. Everything else is
  // auto-detected.
  "display": {
    // The terminal is 48 columns wide (stty cols 48 at login). Wrap
    // long lines at the terminal width instead of letting them run
    // off the right edge.
    "disableLinewrap": false
  },
  "modules": [
    "title",
    "separator",
    "os",
    {
      "type": "command",
      "key": "Host",
      "text": "cat $HOME/.config/termx/host 2>/dev/null || echo Unknown"
    },
    "kernel",
    "uptime",
    "packages",
    "shell",
    "display",
    "terminal",
    {
      "type": "command",
      "key": "CPU",
      "text": "cat $HOME/.config/termx/cpu 2>/dev/null || echo Unknown"
    },
    {
      "type": "command",
      "key": "GPU",
      "text": "cat $HOME/.config/termx/gpu 2>/dev/null || echo Unknown"
    },
    "memory",
    "swap",
    "disk",
    "localip",
    "locale",
    "break",
    "colors"
  ]
}
EOF
chown -R termx:termx /home/termx/.config
chmod 644 /home/termx/.config/fastfetch/config.jsonc

echo "== config file permissions (644; sudoers stays 440)"
# Belt and braces for the umask above: every plain config file this
# script creates must be world-readable, or the service / user that
# needs it cannot read it (see the 2026-11-23 660 breakage above).
chmod 644 /etc/hosts /etc/timezone \
  /etc/systemd/system/serial-getty@ttyS0.service.d/autologin.conf \
  /etc/systemd/system/tx-vsock-bridge.service \
  /etc/systemd/system/tx-usbip-attach.service \
  /etc/udev/rules.d/99-termx-usb.rules /etc/default/tx-usbip \
  /etc/systemd/network/10-eth0.network /etc/resolv.conf \
  /etc/tmpfiles.d/termx-resolv.conf \
  /etc/sysctl.d/99-termx.conf /etc/fstab /etc/motd \
  /etc/apt/sources.list /etc/hostname /etc/pip.conf \
  /home/termx/.config/fastfetch/config.jsonc

echo "== verify the units parse"
systemd-analyze verify default.target multi-user.target serial-getty@ttyS0.service systemd-networkd.service tx-vsock-bridge.service tx-usbip-attach.service || echo "systemd-analyze verify reported issues (see above)"

echo "== versions"
/usr/lib/systemd/systemd --version | head -1  # no /usr/bin/systemd in Debian
apt-get --version | head -1
bash --version | head -1

echo "== cleanup"
apt-get clean
rm -rf /var/cache/apt/archives/*.deb
rm -rf /debootstrap
rm -f /.termx-second-stage-done
rm -f /usr/bin/qemu-aarch64-static
: > /etc/machine-id
rm -f /etc/ssh/ssh_host_* 2>/dev/null || true
echo "CONFIGURE DONE"
