#!/bin/bash
# Usage: Build/build.sh [checks|product|ipa]...      Default: checks, then product on macOS.
#   checks   source, inheritance and documents; the patched engine; native and host tests
#   product  macOS: patched XCFramework, SDK tests and the iOS archive in .build/NAME
#   ipa      macOS: unsigned IPA, symbols, framework, source, history and hashes of that archive
# Tracked files and refs never change. Logs and results are written to artifacts/NAME.
set -euo pipefail
cd "$(dirname "$0")/.."
NAME=$(python3 Build/check.py name)
ROOT=$PWD
OUT=$ROOT/artifacts/$NAME
CORE=$ROOT/.build/core
PRODUCT=$ROOT/.build/$NAME
COMMIT=$(git rev-parse HEAD)
unset MAKEFLAGS CFLAGS LDFLAGS
# A step runs in the background and would outlive the script after Ctrl-C.
trap 'trap - TERM; kill -TERM 0' INT TERM

# Keep the complete output of a step in its log and show the end of the log when the step fails.
step() {
    local name=$1 status=0
    shift
    echo "$(date -u +%H:%M:%S) $name"
    # In the background so that "set -e" also ends a function at its first failing command.
    "$@" > "$OUT/$name.log" 2>&1 &
    wait $! || status=$?
    if [ "$status" -ne 0 ]; then
        tail -n 150 "$OUT/$name.log"
        echo "FAIL: $name (exit $status), see $OUT/$name.log"
        exit "$status"
    fi
}

check() { python3 "$ROOT/Build/check.py" "$@"; }

fetch_engine() {
    local ref
    ref=$(python3 -c 'import json; print(json.load(open("Build/upstream.json"))["sources"]["."])')
    git clone --no-checkout https://github.com/heiher/hev-socks5-server.git "$CORE"
    git -C "$CORE" checkout --detach "$ref"
    git -C "$CORE" submodule update --init --recursive
}

patch_engine() {
    [ -d "$CORE/.git" ] || step engine-source fetch_engine
    step engine-patches check apply "$CORE"
}

build_engine() {
    local splice=0 flags=
    if [ "$1" = splice ]; then splice=1 flags=-DENABLE_IO_SPLICE_SYSCALL; fi
    make -C "$CORE" clean
    make -C "$CORE" -j3 ENABLE_IO_SPLICE_SYSCALL="$splice" CFLAGS="$flags" static exec
}

checks() {
    local mode modes=buffered
    # The app uses buffered transfers. Linux also builds the original splice transfers.
    [ "$(uname -s)" != Linux ] || modes='splice buffered'
    step inheritance check inheritance
    step composition check composition
    step documents python3 Build/check_documentation.py
    step document-contract python3 Tests/documentation_contract.py
    step build-contract python3 Tests/build_contract.py
    step smoke-contract python3 Tests/tcp_smoke_contract.py
    patch_engine
    step engine-format check format "$CORE"
    check run source
    for mode in $modes; do
        step "engine-$mode" build_engine "$mode"
        # Upstream's own tests support only Linux.
        [ "$(uname -s)" != Linux ] || step "upstream-tests-$mode" python3 Tests/upstream_tests.py "$CORE"
        check run native "$mode"
    done
    check run host
    step engine-clean make -C "$CORE" clean
    step engine-restored check reverse "$CORE"
}

build_framework() {
    cd "$CORE"
    # build-apple.sh cleans only behind each library, and objects of a stopped host build would enter the first.
    make clean
    MAKEFLAGS=-j3 ./build-apple.sh
}

copy_source() {
    git archive --format=zip "$COMMIT" -o "$PRODUCT/source.zip"
    unzip -q "$PRODUCT/source.zip" -d "$PRODUCT/source"
    check source "$PRODUCT/source" "$COMMIT"
}

product() {
    rm -rf "$PRODUCT"
    mkdir -p "$PRODUCT"
    patch_engine
    step framework build_framework
    mv "$CORE/HevSocks5Server.xcframework" "$PRODUCT/"
    step engine-restored check reverse "$CORE"
    check run apple
    step product-source copy_source
    rm -rf "$PRODUCT/source/HevSocks5Server.xcframework"
    cp -R "$PRODUCT/HevSocks5Server.xcframework" "$PRODUCT/source/"
    step archive xcodebuild archive -project "$PRODUCT/source/Socks5.xcodeproj" -scheme Socks5 \
        -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
        -derivedDataPath "$PRODUCT/DerivedData" -archivePath "$PRODUCT/Socks5.xcarchive" \
        CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES \
        MARKETING_VERSION=3.0.0 CURRENT_PROJECT_VERSION=1
    rm -rf "$PRODUCT/DerivedData" "$PRODUCT/source"
    step package check package "$PRODUCT/Socks5.xcarchive"
    check run package
    # The product of this commit has passed everything above; ipa and the UI tests accept no other.
    echo "$COMMIT" > "$PRODUCT/commit"
}

pack() {
    local app=$PRODUCT/Socks5.xcarchive/Products/Applications/Socks5.app
    if ! grep -qx "$COMMIT" "$PRODUCT/commit"; then
        echo "The product stage has not passed for $COMMIT"
        return 1
    fi
    rm -rf "$PRODUCT/Payload"
    mkdir "$PRODUCT/Payload"
    ditto "$app" "$PRODUCT/Payload/Socks5.app"
    (cd "$PRODUCT" && zip -qr "$OUT/Socks5-$NAME-unsigned.ipa" Payload)
    check ipa "$OUT/Socks5-$NAME-unsigned.ipa" "$app"
    ditto -c -k --keepParent "$PRODUCT/Socks5.xcarchive/dSYMs/Socks5.app.dSYM" "$OUT/Socks5-$NAME-dSYM.zip"
    ditto -c -k --keepParent "$PRODUCT/HevSocks5Server.xcframework" "$OUT/HevSocks5Server.xcframework.zip"
    cp "$PRODUCT/source.zip" "$OUT/Socks5-$NAME-source.zip"
    git bundle create "$OUT/Socks5-$NAME-history.bundle" HEAD
    check package "$PRODUCT/Socks5.xcarchive" > "$OUT/build-info.txt"
    (cd "$OUT" && shasum -a 256 *.ipa *.zip *.bundle build-info.txt > SHA256SUMS.txt)
}

ipa() {
    rm -f "$OUT"/*.ipa "$OUT"/*.zip "$OUT"/*.bundle "$OUT/build-info.txt" "$OUT/SHA256SUMS.txt"
    step pack pack
}

if [ $# -eq 0 ]; then
    set -- checks
    [ "$(uname -s)" != Darwin ] || set -- checks product
fi
mkdir -p "$OUT" "$ROOT/.build"
step source-before check source "$ROOT" "$COMMIT"
for stage in "$@"; do
    case $stage in
        checks | product | ipa) "$stage" ;;
        *) echo "Unknown stage: $stage" >&2; exit 2 ;;
    esac
done
step source-after check source "$ROOT" "$COMMIT"
echo "PASS: $NAME $COMMIT: $*"
