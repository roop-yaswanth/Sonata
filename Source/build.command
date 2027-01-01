#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd .. && pwd)"
old="$root/Sonata.app"
if pgrep -x Sonata >/dev/null && [[ -d "$old" ]]; then
    echo 'Quit Sonata before rebuilding.'
    exit 1
fi
tmp=$(mktemp -d "$root/.build-XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
app="$tmp/Sonata.app"
res="$app/Contents/Resources"
core="$res/Bridge"
driver="$core/PCM/Sonata.driver"
mkdir -p "$app/Contents/MacOS" "$core"/{Libraries,Room,Stream,tools} "$driver/Contents/MacOS" "$tmp/.build/Sonata.iconset" "$tmp/cache"
py=/Library/Frameworks/Python.framework/Versions/3.13/bin/python3.13
test -x "$py"
cp Sources/Info.plist "$app/Contents/"
cp engine.py driver.py "$core/"
cp Room/*.py "$core/Room/"
cp Stream/*.py "$core/Stream/"
libs="${SONATA_LIBRARIES:-$old/Contents/Resources/Bridge/Libraries}"
tools="${SONATA_ENCODER:-$old/Contents/Resources/Bridge/tools}"
if [[ -f "$libs/soco/__init__.py" || -f "$libs/soco/__init__.pyc" ]]; then
    "$py" -IB - "$libs" "$core/Libraries" <<'PY'
import shutil,sys
shutil.copytree(sys.argv[1], sys.argv[2], dirs_exist_ok=True,ignore=shutil.ignore_patterns('__pycache__','tests','test','test_*.py','*.pyi','*.pyx','*.pxd','.DS_Store'))
PY
else
    "$py" -I -m pip install --no-compile --target "$core/Libraries" -r requirements.txt
fi
if [[ ! -x "$tools/jocforge" ]]; then
    archive="$tmp/jocforge.tar.gz"
    curl --fail --location --output "$archive" https://github.com/chyinan/JOCForge/releases/download/v1.3.0/jocforge-1.3.0-macos-arm64.tar.gz
    echo "7198b520e6cda2996dfeb76a0e0302115165c13e8777eceea19794dcd51e6177  $archive" | shasum -a 256 -c -
    mkdir "$tmp/tools"
    tar -xzf "$archive" -C "$tmp/tools"
    tools=$(dirname "$(find "$tmp/tools" -type f -name jocforge | head -1)")
fi
cp "$tools"/{jocforge,LICENSE,THIRD_PARTY_NOTICES.md} "$core/tools/"
echo "691f109972443541726f6a32440a6e28371c0edeaef3f4953cfd02f2adb714e4  $core/tools/jocforge" | shasum -a 256 -c -
cp PCM/Info.plist "$driver/Contents/"
clang -O2 -Wall -Werror -fobjc-arc -framework Foundation -framework CoreAudio PCM/pcm-source.m -o "$core/PCM/pcm-source"
clang -O2 -Wall -Werror -fobjc-arc -framework Foundation -framework CoreAudio -framework AudioToolbox PCM/route.m -o "$core/PCM/route"
if [[ -n "${SONATA_ICON:-}" ]]; then
    cp "$SONATA_ICON" "$res/Sonata.icns"
else
    icon="$PWD/Sources/Icon.tool"
    (cd "$tmp" && swift -module-cache-path "$tmp/cache" "$icon" && iconutil -c icns .build/Sonata.iconset -o "$res/Sonata.icns")
fi
swiftc -swift-version 5 -module-cache-path "${SONATA_CACHE:-$tmp/cache}" -module-name Sonata -O Sources/*.swift -o "$app/Contents/MacOS/Sonata"
clang -Wall -Werror -O2 -std=c11 -fblocks -framework CoreFoundation -framework CoreAudio -bundle -fvisibility=hidden -Wl,-exported_symbol,_SonataFactory PCM/driver.c -o "$driver/Contents/MacOS/Sonata"
codesign --force --sign - "$driver"
"$py" -IB package.py "$core"
# Keep release notices with a standalone copy of the app.
mkdir -p "$res/Notices"
for item in LICENSE README.md CHANGELOG.md SECURITY.md PRIVACY.md; do
    cp "$root/$item" "$res/Notices/"
done
# Repository links include Source, but the offline reader uses Notices/Legal.
cp -R "$root/Source/Legal" "$res/Notices/Legal"
find "$res/Notices/Legal" -name .DS_Store -type f -delete
sed 's|(Source/Legal/|(Legal/|g' "$root/THIRD_PARTY_NOTICES.md" > "$res/Notices/THIRD_PARTY_NOTICES.md"
codesign --force --options runtime --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ -d "$old" ]]; then
    [[ ! -L "$old" ]] && [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$old/Contents/Info.plist")" = 'local.sonata.musicbridge' ]] || exit 2
    mv "$old" "$tmp/old.app"
fi
if ! mv "$app" "$old"; then
    if [[ -d "$tmp/old.app" ]]; then mv "$tmp/old.app" "$old"; fi
    exit 1
fi
echo "Built $old"
