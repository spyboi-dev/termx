#!/bin/bash
# TermX build: Objective-C UIKit app on the Kernarium Linux runtime, built
# on Linux with clang-18 + ld64.lld-18 against the iOS 26.5 SDK.
#
# The runtime is NOT compiled here: upstream's CMake refuses non-Apple
# hosts and the whole chain needs Xcode. The app dlopen()s the Linux
# flavour runtime framework KRuntime_6_18_4K on Start (see KernEngine
# loadRuntimeWithError:), so the app binary carries NO framework load
# commands: linking it mapped its 53 MB (36 MB kernel inside) at launch
# before anything ran. The framework's own load commands pull in the
# three GPU frameworks it loads (KosmicKrisp, MesaEGL, MesaGallium).
# The Linux framework is NOT in any Kernarium release and NOT in the
# Andarium IPA (that one carries the Android flavour only): it must be
# built on a Mac first, with
#   Kernarium/scripts/package-ios-frameworks.sh --sdk device
# (default --runtimes all), which writes it to
#   .build/kernarium-xcframeworks/
# Copy the device slice KRuntime_6_18_4K.framework into Frameworks/ here
# and re-run this script. The GPU frameworks are already in Frameworks/
# (extracted from Andarium's release IPA; the Linux runtime loads the
# same three). See BUILD-NOTE.md.
#
# Produces build/TermX.ipa: an adhoc-signed IPA. The installer
# (SideStore, or sign-ipa.sh on a Mac) signs the whole bundle at
# install time.
set -euo pipefail
cd "$(dirname "$0")"
SDK="$HOME/workspace/spytube-ios/sdks/iPhoneOS26.5.sdk"
SRC=src
OUT=build
# Absolute: the script cds into $OUT to zip, and the post-build
# verification below still needs this path after the cd.
APP="$(pwd)/$OUT/Payload/TermX.app"
TOOLS="$(pwd)/tools"
ENTITLEMENTS="$(pwd)/TermX.entitlements"
# 27.0 for now: KRuntime declares 26.0 (fork pin e1358dd90), but the
# three GPU frameworks it loads are still 27.0 builds, and dyld would
# reject them on iOS 26 at guest start. The preflight below refuses
# any embedded framework above MIN. Lower to 26.0 once the 26.0 GPU
# frameworks are vendored (framework workflow).
MIN=27.0

# Toolchain preflight: a VM restart wipes the apt tools (clang-18,
# ld64.lld-18 live in /usr/bin, not the workspace), and without this
# the build dies mid-way with a bare "command not found". Fail here,
# with the restore command, instead.
for tool in clang-18 ld64.lld-18 zip; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: $tool is not installed." >&2
    echo "VM restarts wipe the apt tools. Restore with:" >&2
    echo "  sudo apt-get update -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20" >&2
    echo "  sudo apt-get install -y clang-18 lld-18" >&2
    exit 1
  fi
done
if [ ! -d "$SDK" ]; then
  echo "ERROR: iOS SDK not found at $SDK" >&2
  echo "The SDKs live in the sibling spytube-ios checkout, not this repo." >&2
  exit 1
fi

if [ ! -d "Frameworks/KRuntime_6_18_4K.framework" ]; then
  echo "ERROR: Frameworks/KRuntime_6_18_4K.framework is missing." >&2
  echo "The Linux runtime framework is not in any Kernarium release and" >&2
  echo "cannot be built on this Linux VM (upstream CMake refuses" >&2
  echo "non-Apple hosts). Build it on a Mac:" >&2
  echo "  git clone https://github.com/imxieyi/Kernarium" >&2
  echo "  cd Kernarium" >&2
  echo "  Kernarium/scripts/package-ios-frameworks.sh --sdk device" >&2
  echo "then copy .build/kernarium-xcframeworks/.../KRuntime_6_18_4K.framework" >&2
  echo "into Frameworks/ here and re-run this script. See BUILD-NOTE.md." >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$APP/Frameworks"

# Every embedded framework's binary floor must be at or below $MIN:
# dyld refuses a framework whose LC_BUILD_VERSION minos is newer than
# the running OS, so a stale 27.0 GPU framework would break iOS 26
# at guest start even with the app itself at 26.0.
python3 - "$MIN" <<'PYEOF'
import glob, os, struct, sys
limit = tuple(int(x) for x in sys.argv[1].split("."))
bad = []
for fw in sorted(glob.glob("Frameworks/*.framework")):
    name = os.path.basename(fw)[:-len(".framework")]
    path = os.path.join(fw, name)
    if not os.path.exists(path):
        continue
    with open(path, "rb") as f:
        data = f.read(65536)
    magic, = struct.unpack_from("<I", data, 0)
    if magic != 0xfeedfacf:
        continue
    ncmds, = struct.unpack_from("<I", data, 16)
    off = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, off)
        if cmd == 0x32:  # LC_BUILD_VERSION
            _, m, _ = struct.unpack_from("<III", data, off + 8)
            ver = (m >> 16, (m >> 8) & 0xff, m & 0xff)
            if ver > limit + (0,) * (3 - len(limit)):
                bad.append(f"{name} declares minos {ver[0]}.{ver[1]}.{ver[2]}")
            break
        off += size
if bad:
    print("ERROR: embedded framework floor above MIN=" + sys.argv[1] + ":", file=sys.stderr)
    for b in bad:
        print("  " + b, file=sys.stderr)
    print("Rebuild the Kernarium frameworks at the 26.0 floor (fork packaging) and vendor all four.", file=sys.stderr)
    sys.exit(1)
PYEOF

CLANG=clang-18
# The build marker in engine.log: the short commit of the source this
# IPA was built from, so a device log always identifies its build.
COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo nogit)
# The runtime framework's SHA-256, baked in the same way, so the
# About screen can show it without hashing a 53 MB file at runtime.
FWSHA=$(sha256sum Frameworks/KRuntime_6_18_4K.framework/KRuntime_6_18_4K | cut -d' ' -f1)
CFLAGS="-target arm64-apple-ios$MIN -isysroot $SDK -miphoneos-version-min=$MIN -fobjc-arc -O2 -Wno-deprecated-declarations -DTERMX_BUILD_COMMIT=\"$COMMIT\" -DTERMX_FRAMEWORK_SHA256=\"$FWSHA\" -I$SRC -IFrameworks/Ghostty/include -F$SDK/System/Library/SubFrameworks -F$SDK/System/Library/PrivateFrameworks"

echo "== compile"
for f in main AppDelegate TerminalViewController KernEngine GuestInstall TXCrashLog TXLog TXLogViewController TXStartupViewController TXStartupShaderView TXAboutViewController TXGuestFlow TXLocalhostProxy TXGhosttyView TXBackgroundKeepAlive TXStikJITCoordinator TXStikJITTransport TXPairingStore TXLoopbackProbe TXOnDevicePairing TXTerminalSessionManager TXTerminalShortcut TXShortcutsViewController TXSettingsViewController TXJITDetailViewController TXGhosttyConfigViewController TXTerminalTheme TXLocalhostDetailViewController TXOpenURLSheetViewController TXQRCodeViewController TXHaptics TXUSBProbe; do
  echo "   $f.m"
  $CLANG $CFLAGS -c "$SRC/$f.m" -o "$OUT/$f.o"
done
for f in vt; do
  echo "   $f.c"
  $CLANG $CFLAGS -c "$SRC/$f.c" -o "$OUT/$f.o"
done

echo "== link"
# On-device pairing library: the Rust static library built on the
# Mac runner (.github/workflows/build-rppairing.yml, or
# termx/rppairing/build.sh) and dropped here as
# rppairing-artifact/libtx_rppairing.a. TXOnDevicePairing resolves
# its functions with dlsym(RTLD_DEFAULT, ...) at runtime, so no app
# object references them: passed as a plain archive argument the
# linker would drop every member (no undefined symbol pulls them
# in) and pairing would report "not in this build". Each resolved
# function is therefore named with -u, which roots it: the linker
# pulls the archive members that define them (and their transitive
# deps) and fails the link if any is missing. -export_dynamic puts
# the globals in the export trie so dlsym finds them. (Not
# -force_load: the Rust archive carries its own compiler-rt
# builtins, which duplicate libghostty's compiler_rt.o member for
# member.) When the archive is absent the build still links and
# TXOnDevicePairing reports the library missing, so only the file
# import path works.
RPPAIRING_LIB=""
RPPAIRING_ROOTS=""
RPPAIRING_EXPORT=""
if [ -f "rppairing-artifact/libtx_rppairing.a" ]; then
  RPPAIRING_LIB="rppairing-artifact/libtx_rppairing.a"
  RPPAIRING_ROOTS="-u _tx_rppairing_new -u _tx_rppairing_port -u _tx_rppairing_service_name -u _tx_rppairing_txt_count -u _tx_rppairing_txt_key -u _tx_rppairing_txt_value -u _tx_rppairing_accept -u _tx_rppairing_cancel -u _tx_rppairing_free -u _tx_rppairing_bytes_free -u _tx_rppairing_string_free"
  RPPAIRING_EXPORT="-export_dynamic"
  echo "   linking rppairing-artifact/libtx_rppairing.a (11 symbols rooted with -u, exported for dlsym)"
else
  echo "   no rppairing-artifact/libtx_rppairing.a; host-only pairing (file import only)"
fi
ld64.lld-18 -arch arm64 -platform_version ios $MIN 26.5 \
  -syslibroot "$SDK" \
  -F"$SDK/System/Library/Frameworks" \
  -L"$SDK/usr/lib" \
  -adhoc_codesign -ObjC \
  -rpath @executable_path/Frameworks \
  "$OUT"/main.o "$OUT"/AppDelegate.o "$OUT"/TerminalViewController.o \
  "$OUT"/KernEngine.o "$OUT"/GuestInstall.o "$OUT"/TXCrashLog.o \
  "$OUT"/TXLog.o "$OUT"/TXLogViewController.o "$OUT"/TXStartupViewController.o "$OUT"/TXStartupShaderView.o \
  "$OUT"/TXAboutViewController.o "$OUT"/TXGuestFlow.o "$OUT"/TXLocalhostProxy.o \
  "$OUT"/TXGhosttyView.o "$OUT"/TXBackgroundKeepAlive.o \
  "$OUT"/TXStikJITCoordinator.o "$OUT"/TXStikJITTransport.o \
  "$OUT"/TXPairingStore.o "$OUT"/TXLoopbackProbe.o "$OUT"/TXOnDevicePairing.o \
  "$OUT"/TXTerminalSessionManager.o "$OUT"/TXTerminalShortcut.o "$OUT"/TXShortcutsViewController.o "$OUT"/TXSettingsViewController.o \
  "$OUT"/TXJITDetailViewController.o "$OUT"/TXGhosttyConfigViewController.o \
  "$OUT"/TXTerminalTheme.o "$OUT"/TXLocalhostDetailViewController.o \
  "$OUT"/TXOpenURLSheetViewController.o "$OUT"/TXQRCodeViewController.o \
  "$OUT"/TXHaptics.o "$OUT"/TXUSBProbe.o \
  "$OUT"/vt.o \
  Frameworks/Ghostty/libghostty.a \
  $RPPAIRING_ROOTS $RPPAIRING_LIB $RPPAIRING_EXPORT \
  -framework UIKit -framework Foundation -framework CoreGraphics \
  -framework QuartzCore -framework Metal -framework MetalKit \
  -framework CoreText -framework CoreLocation -framework IOSurface \
  -framework CoreImage -framework SafariServices -framework GameController \
  -framework Security -framework BackgroundTasks -framework UserNotifications \
  -framework IOKit \
  -lz -lobjc -lSystem -lc++ \
  -o "$APP/TermX"

# Embed the entitlements in the ad-hoc signature: the installer
# reads them there to decide which capabilities to provision, and
# without Extended Virtual Addressing the standalone process gets
# one free run of a few GiB, too small for the guest's native
# kernel window. lld's ad-hoc signature carries none, so the
# blob is written in here.
echo "== entitlements"
python3 "$TOOLS/embed_entitlements.py" "$APP/TermX" "$ENTITLEMENTS"

cp "$SRC/Info.plist" "$APP/Info.plist"
cp "$SRC"/icons/*.png "$APP/"
printf 'APPL????' > "$APP/PkgInfo"
# Embed the runtime framework and the GPU frameworks it loads.
cp -r Frameworks/KRuntime_6_18_4K.framework "$APP/Frameworks/"
cp -r Frameworks/KosmicKrisp.framework "$APP/Frameworks/"
cp -r Frameworks/MesaEGL.framework "$APP/Frameworks/"
cp -r Frameworks/MesaGallium.framework "$APP/Frameworks/"
# Drop any prebuilt code signature: the installer re-signs everything anyway.
find "$APP/Frameworks" -name _CodeSignature -type d -exec rm -rf {} + 2>/dev/null || true
# Built-in StikJIT helper: the .appex is built unsigned on the Mac
# runner (.github/workflows/build-jithelper.yml) and dropped here as
# helper-artifact/TermXJITHelper.appex. If it is present, embed it
# under PlugIns/; the installer (SideStore) signs the whole bundle,
# including the helper and its nested StikJIT.framework, at install
# time. If it is absent, the build is host-only and the About JIT
# card reports the helper unavailable.
if [ -d "helper-artifact/TermXJITHelper.appex" ]; then
  mkdir -p "$APP/PlugIns"
  cp -r helper-artifact/TermXJITHelper.appex "$APP/PlugIns/"
  find "$APP/PlugIns/TermXJITHelper.appex" -name _CodeSignature -type d -exec rm -rf {} + 2>/dev/null || true
  echo "   embedded PlugIns/TermXJITHelper.appex"
else
  echo "   no helper-artifact/TermXJITHelper.appex; host-only build (no Built-in StikJIT)"
fi

cd "$OUT"
rm -f TermX.ipa
zip -qry TermX.ipa Payload
ls -lh TermX.ipa

# Post-build verification: the build must prove what it made, not
# just zip it. An arm64 binary for the right bundle, with the
# version from Info.plist and the build marker baked in, and the
# runtime framework embedded. Any failure here exits non-zero with
# a named cause, instead of shipping an IPA that looks fine.
echo "== verify"
BIN="$APP/TermX"
ARCH=$(file -b "$BIN")
case "$ARCH" in
  *arm64*) ;;
  *) echo "ERROR: binary is not arm64: $ARCH" >&2; exit 1 ;;
esac
if [ ! -d "$APP/Frameworks/KRuntime_6_18_4K.framework" ]; then
  echo "ERROR: KRuntime_6_18_4K.framework was not embedded in the app." >&2
  exit 1
fi
if [ -d "$APP/PlugIns/TermXJITHelper.appex" ]; then
  HELPER_BIN="$APP/PlugIns/TermXJITHelper.appex/TermXJITHelper"
  HELPER_ARCH=$(file -b "$HELPER_BIN" 2>/dev/null || echo missing)
  case "$HELPER_ARCH" in
    *arm64*) ;;
    *) echo "ERROR: helper binary is not arm64: $HELPER_ARCH" >&2; exit 1 ;;
  esac
  if [ ! -d "$APP/PlugIns/TermXJITHelper.appex/Frameworks/StikJIT.framework" ]; then
    echo "ERROR: StikJIT.framework was not embedded in the helper." >&2
    exit 1
  fi
  echo "   helper PlugIns/TermXJITHelper.appex ($HELPER_ARCH)"
else
  echo "   no helper embedded (host-only build)"
fi
if [ -n "$RPPAIRING_LIB" ]; then
  # Real symbol check, not a string grep: the dlsym names sit in
  # __cstring either way, so a grep passes even when the linker
  # dropped the archive. Every function TXOnDevicePairing resolves
  # must be a defined text symbol AND in the export trie, or
  # dlsym(RTLD_DEFAULT) will not find it at runtime.
  NM=""
  if command -v llvm-nm-18 >/dev/null 2>&1; then NM=llvm-nm-18;
  elif command -v llvm-nm >/dev/null 2>&1; then NM=llvm-nm; fi
  OBJDUMP=""
  if command -v llvm-objdump-18 >/dev/null 2>&1; then OBJDUMP=llvm-objdump-18;
  elif command -v llvm-objdump >/dev/null 2>&1; then OBJDUMP=llvm-objdump; fi
  if [ -z "$NM" ] || [ -z "$OBJDUMP" ]; then
    echo "ERROR: llvm-nm/llvm-objdump not found; cannot verify pairing symbols in the binary." >&2
    exit 1
  fi
  # Grep files, not pipes: under pipefail a grep -q that matches
  # early SIGPIPEs the writer and the pipeline reports failure.
  DEFINED_FILE="$(mktemp)"
  EXPORTED_FILE="$(mktemp)"
  $NM --defined-only "$BIN" > "$DEFINED_FILE"
  $OBJDUMP --macho --exports-trie "$BIN" > "$EXPORTED_FILE"
  for sym in tx_rppairing_new tx_rppairing_port tx_rppairing_service_name \
             tx_rppairing_txt_count tx_rppairing_txt_key tx_rppairing_txt_value \
             tx_rppairing_accept tx_rppairing_cancel tx_rppairing_free \
             tx_rppairing_bytes_free tx_rppairing_string_free; do
    if ! grep -q " T _$sym\$" "$DEFINED_FILE"; then
      echo "ERROR: pairing library linked but _$sym is not a defined text symbol in the binary." >&2
      rm -f "$DEFINED_FILE" "$EXPORTED_FILE"
      exit 1
    fi
    if ! grep -q " _$sym\$" "$EXPORTED_FILE"; then
      echo "ERROR: _$sym is defined but not exported; dlsym(RTLD_DEFAULT) would miss it." >&2
      rm -f "$DEFINED_FILE" "$EXPORTED_FILE"
      exit 1
    fi
  done
  rm -f "$DEFINED_FILE" "$EXPORTED_FILE"
  echo "   on-device pairing library linked (11 tx_rppairing_* symbols defined and exported)"
else
  echo "   on-device pairing library absent (file import only)"
fi
if [ "$COMMIT" = "nogit" ]; then
  echo "ERROR: no git commit — the build marker would be 'nogit' and the IPA unidentifiable." >&2
  echo "Run the build from a git checkout." >&2
  exit 1
fi
if ! grep -a -q "$COMMIT" "$BIN"; then
  echo "ERROR: build marker '$COMMIT' not found in the binary." >&2
  exit 1
fi
if ! python3 "$TOOLS/embed_entitlements.py" --check "$BIN" \
    com.apple.developer.kernel.extended-virtual-addressing \
    com.apple.developer.kernel.increased-memory-limit \
    com.apple.USBCEntitlement \
    com.apple.security.iokit-user-client-class; then
  echo "ERROR: entitlements blob missing or invalid in the binary." >&2
  exit 1
fi
echo "   entitlements EVA + increased-memory-limit + USBC + IOKit USB user-client classes embedded"
python3 - "$APP/Info.plist" <<'EOF'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    info = plistlib.load(f)
bid = info.get('CFBundleIdentifier')
ver = info.get('CFBundleShortVersionString')
build = info.get('CFBundleVersion')
if bid != 'app.termx.ios':
    sys.exit('ERROR: bundle id is %r, expected app.termx.ios' % bid)
if not ver or not build:
    sys.exit('ERROR: Info.plist has no version/build')
print('   bundle %s version %s (%s)' % (bid, ver, build))
EOF
echo "   binary $ARCH"
echo "   marker $COMMIT"
echo "OK: TermX.ipa verified"
