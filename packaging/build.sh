#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$(cd .. && pwd)/Macubernetes.app"
if (( $# > 0 )); then app="$1"; shift; fi
[[ "$app" = /*.app ]] || { echo "An absolute output .app path is required"; exit 1; }
check_output() {
    if [[ -L "$app" || ( -e "$app" && ! -f "$app/Contents/Helpers/kube-engine" ) ]]; then
        echo "Refusing to replace an unrelated app" >&2; exit 1
    fi
    if [[ -d "$app" ]] && /usr/sbin/lsof -t "$app/Contents/MacOS/Macubernetes" >/dev/null; then
        echo "Close the running app or specify another output path" >&2; exit 1
    fi
}
check_output
stage=$(mktemp -d "$(dirname "$app")/.kh-build-XXXXXX")
trap 'rm -rf "$stage"' EXIT
dest="$stage/Macubernetes.app"
mkdir -p "$dest/Contents/"{Helpers,MacOS,Resources}
cp packaging/Info.plist "$dest/Contents/"
ditto Themes "$dest/Contents/Resources/Themes"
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
arch=${MACUBERNETES_ARCH:-$(uname -m)}
case "$arch" in
    arm64) goarch=arm64 ;;
    x86_64) goarch=amd64 ;;
    *) echo "Unsupported macOS architecture: $arch" >&2; exit 1 ;;
esac
sed -i '' "s/appcast-ARCH.xml/appcast-$arch.xml/" "$dest/Contents/Info.plist"
# Swift Build compiles SwiftTerm's build-time generator for the destination.
# On an ARM Mac without Rosetta it cannot run an Intel host tool. SwiftPM's
# native builder keeps the generator on the host and cross-compiles the app.
if [[ "$arch" = x86_64 && "$(uname -m)" = arm64 ]] &&
   ! /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
    explicit_builder=0
    for arg in "$@"; do
        case "$arg" in --build-system|--build-system=*) explicit_builder=1 ;; esac
    done
    if [[ "$explicit_builder" = 0 ]]; then set -- "$@" --build-system native; fi
fi
build_args=("$@" --arch "$arch" --sdk "$sdk" -c release
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks
    -Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker "$sdk_version")
if [[ "$arch" == x86_64 ]]; then
    # SwiftPM dependencies targeting pre-15 macOS may request Swift 5.6
    # back-deployment libraries. CLT 27 ships those only for ARM, and the
    # app's minimum OS already includes the corresponding runtime.
    # Native SwiftPM also needs the C++ runtime for the gRPC dependencies.
    build_args+=(-Xswiftc -disable-autolinking-runtime-compatibility -Xlinker -lc++)
fi
for map in "$scratch=SwiftPM" "$(pwd -P)=Macubernetes"; do
    build_args+=(-Xcc "-ffile-prefix-map=$map" -Xcxx "-ffile-prefix-map=$map"
        -Xswiftc -file-prefix-map -Xswiftc "$map")
done
swift build "${build_args[@]}" -j 6 --product Macubernetes
bin=$(swift build "${build_args[@]}" --show-bin-path)
mkdir -p "$dest/Contents/Frameworks"
ditto "$bin/Sparkle.framework" "$dest/Contents/Frameworks/Sparkle.framework"
cp "$bin/Macubernetes" "$dest/Contents/MacOS/"
strip -x "$dest/Contents/MacOS/Macubernetes"
for res in "$bin/"*.bundle; do
    if [[ -d "$res" ]]; then cp -R "$res" "$dest/Contents/Resources/"; fi
done
export MACOSX_DEPLOYMENT_TARGET=15.0
for module in engine lab; do
    (cd "$module" && GOOS=darwin GOARCH="$goarch" CGO_ENABLED=1 CC="xcrun clang -arch $arch" \
        go build -trimpath -buildvcs=false -ldflags="-s -w" -o "$dest/Contents/Helpers/kube-$module" .)
done
cp "$scratch"/artifacts/*/Sparkle/LICENSE "$dest/Contents/Resources/Sparkle-LICENSE.txt"
cp THIRD_PARTY_NOTICES.txt "$dest/Contents/Resources/"
swift packaging/icon.swift "$dest/Contents/Resources/Macubernetes.icns"
for file in "$dest/Contents/Helpers/"*; do codesign --force --timestamp=none -s - "$file"; done
codesign --force --timestamp=none -s - "$dest"
codesign --verify --deep --strict --verbose=2 "$dest"
# Validate the staged bundle before replacing an installed copy.
for file in "$dest/Contents/MacOS/Macubernetes" "$dest/Contents/Helpers/"*; do
    if [[ "$(lipo -archs "$file")" != "$arch" ]]; then
        echo "Expected only $arch in $file" >&2; exit 1
    fi
done
if ! otool -arch all -l "$dest/Contents/MacOS/Macubernetes" | awk '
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
