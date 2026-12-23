#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$(cd .. && pwd)/Macubernetes.app"
if (( $# > 0 )); then app="$1"; shift; fi
[[ "$app" = /*.app ]] || { echo "An absolute output .app path is required"; exit 1; }
if [[ -e "$app" && ! -f "$app/Contents/Helpers/kube-engine" ]]; then echo "Refusing to replace an unrelated app"; exit 1; fi
if [[ -e "$app" ]] && pgrep -f -x "$app/Contents/MacOS/Macubernetes" >/dev/null; then echo "Close the running app or specify another output path"; exit 1; fi
stage=$(mktemp -d "$(dirname "$app")/.kh-build-XXXXXX")
trap 'rm -rf "$stage"' EXIT
dest="$stage/Macubernetes.app"
mkdir -p "$dest/Contents/"{Helpers,MacOS,Resources}
cp packaging/Info.plist "$dest/Contents/"
sdk=$(xcrun --sdk macosx --show-sdk-path)
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
if (( ${sdk_version%%.*} < 26 )); then
    echo "The macOS 26 SDK or newer is required to build the Liquid Glass interface." >&2
    exit 1
fi
# C/C++ __FILE__ strings survive stripping. Map both the source tree and
# SwiftPM's scratch directory, which may live outside the package.
scratch="$PWD/.build"
args=("$@")
for ((i=0; i<$#; i++)); do
    case "${args[i]}" in
        --scratch-path) scratch="${args[i+1]}" ;;
        --scratch-path=*) scratch="${args[i]#*=}" ;;
    esac
done
mkdir -p "$scratch"
scratch=$(cd "$scratch" && pwd -P)
# With Command Line Tools, SwiftBuild can record the deployment target as
# both versions. Pass the actual SDK to ld while keeping macOS 15 support.
build_args=("$@" --sdk "$sdk" -c release
    -Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker "$sdk_version")
for map in "$scratch=SwiftPM" "$(pwd -P)=Macubernetes"; do
    build_args+=(-Xcc "-ffile-prefix-map=$map" -Xcxx "-ffile-prefix-map=$map"
        -Xswiftc -file-prefix-map -Xswiftc "$map")
done
swift build "${build_args[@]}" -j 6 --product Macubernetes
bin=$(swift build "${build_args[@]}" --show-bin-path)
cp "$bin/Macubernetes" "$dest/Contents/MacOS/"
strip -x "$dest/Contents/MacOS/Macubernetes"
for res in "$bin/"*.bundle; do
    if [[ -d "$res" ]]; then cp -R "$res" "$dest/Contents/Resources/"; fi
done
export MACOSX_DEPLOYMENT_TARGET=15.0
(cd engine && go build -trimpath -buildvcs=false -ldflags="-s -w" -o "$dest/Contents/Helpers/kube-engine" .)
(cd lab && go build -trimpath -buildvcs=false -ldflags="-s -w" -o "$dest/Contents/Helpers/kube-lab" .)
cp THIRD_PARTY_NOTICES.txt "$dest/Contents/Resources/"
swift packaging/icon.swift "$dest/Contents/Resources/Macubernetes.icns"
for file in "$dest/Contents/Helpers/"*; do codesign --force --timestamp=none -s - "$file"; done
codesign --force --timestamp=none -s - "$dest"
codesign --verify --deep --strict --verbose=2 "$dest"
# Validate the staged bundle before replacing an installed copy.
if ! otool -l "$dest/Contents/MacOS/Macubernetes" | awk '
    $1 == "minos" && $2 != 15 { invalid = 1 }
    $1 == "sdk" { seen = 1; if ($2 + 0 < 26) invalid = 1 }
    END { exit !seen || invalid }
'; then
    echo "Unexpected macOS SDK or deployment target in the release executable." >&2
    exit 1
fi
if LC_ALL=C grep -aFrl -e '/Users/' -e '/var/folders/' -e "$HOME/" -e "$scratch/" -e "$PWD/" "$dest"; then
    echo "Refusing to package files containing local build paths." >&2
    exit 1
else
    [[ $? == 1 ]] || exit 1
fi
if [[ -d "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$dest" "$app" || { if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi; exit 1; }
echo "$app"
