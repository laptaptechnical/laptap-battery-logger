#!/bin/bash
# mac/bundle/make-app.sh — builds "Laptap Battery Logger.app" (universal: Intel + Apple Silicon), embeds the shared page,
# the logo, the icon (from the real src/laptap.ico artwork) and the Mac video, ad-hoc signs it and zips it with no
# extended attributes or resource forks (so no "._" files break the seal on a FAT/exFAT stick).
#   Output: mac/.build/app/Laptap-Battery-Logger-mac.zip
#   TESTHOOKS=1 builds the test-only variant (local update server, test keys); never released.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
VERSION=$(sed -n 's/^version=//p' VERSION | tr -d '\r\n ')
RELEASE=$(sed -n 's/^release=//p' VERSION | tr -d '\r\n ')
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad VERSION: $VERSION" >&2; exit 1; }
OUT="$ROOT/mac/.build/app"
APP="$OUT/Laptap Battery Logger.app"
ZIP="$OUT/Laptap-Battery-Logger-mac.zip"
FLAGS=(-c release --arch arm64 --arch x86_64)
if [ "${TESTHOOKS:-}" = "1" ]; then FLAGS+=(-Xswiftc -DTESTHOOKS); fi

bash mac/bundle/gen-keys.sh
( cd mac && swift build "${FLAGS[@]}" )
BIN="$(cd mac && swift build "${FLAGS[@]}" --show-bin-path)/LaptapBatteryLogger"

rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web/brand" "$APP/Contents/Resources/media"
cp "$BIN" "$APP/Contents/MacOS/LaptapBatteryLogger"
ARCHS=$(lipo -archs "$APP/Contents/MacOS/LaptapBatteryLogger")
[[ "$ARCHS" == *x86_64* && "$ARCHS" == *arm64* ]] || { echo "not universal: $ARCHS" >&2; exit 1; }

BUILDMS=$(( $(date -u +%s) * 1000 ))
sed -e "s/@VERSION@/$VERSION/g" -e "s/@RELEASE@/$RELEASE/g" -e "s/@BUILDMS@/$BUILDMS/g" mac/bundle/Info.plist.in > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"

# The shared page (the same files as Windows) + brand + the Mac video (never loop.webm).
cp src/web/index.html src/web/logic.js "$APP/Contents/Resources/web/"
cp src/web/brand/logo.svg "$APP/Contents/Resources/web/brand/logo.svg"
cp src/laptap.ico "$APP/Contents/Resources/web/brand/favicon.ico"
cp assets/video/loop-mac.mp4 "$APP/Contents/Resources/media/loop.mp4"
cp mac/.build/update-keys.txt "$APP/Contents/Resources/update-keys.txt"

# Icon: the largest frame of the real laptap.ico (never redrawn) → AppIcon.icns.
ICONSET="$OUT/AppIcon.iconset"; mkdir -p "$ICONSET"
python3 - "$ROOT/src/laptap.ico" "$OUT/icon-src.png" <<'PY'
import struct, sys, subprocess, os
data = open(sys.argv[1], 'rb').read()
_, _, n = struct.unpack('<HHH', data[:6])
best = None
for i in range(n):
    w, h, _, _, _, _, size, off = struct.unpack('<BBBBHHII', data[6 + 16 * i: 22 + 16 * i])
    w = w or 256
    if best is None or w > best[0]: best = (w, size, off)
w, size, off = best
blob = data[off:off + size]
if blob[:8] == b'\x89PNG\r\n\x1a\n':
    open(sys.argv[2], 'wb').write(blob)
else:   # a BMP frame: let sips convert the whole .ico (ImageIO picks the largest frame)
    subprocess.check_call(['sips', '-s', 'format', 'png', sys.argv[1], '--out', sys.argv[2]], stdout=subprocess.DEVNULL)
print('icon frame', w, 'px')
PY
for s in 16 32 128 256 512; do
  sips -z $s $s "$OUT/icon-src.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); sips -z $d $d "$OUT/icon-src.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET" "$OUT/icon-src.png"

# Which commit this is (release.ps1 checks it equals the tag's commit).
{
  echo "commit=$(git rev-parse HEAD)"
  echo "tag=${GITHUB_REF_NAME:-}"
  echo "version=$VERSION"
  echo "release=$RELEASE"
  echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$APP/Contents/Resources/BUILD-INFO.txt"

xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$ZIP"
cp "$APP/Contents/Resources/BUILD-INFO.txt" "$OUT/BUILD-INFO.txt"
ls -l "$ZIP"
echo "built $VERSION (release $RELEASE): $ARCHS"
