#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo 'Usage: build-tdlib-apple.sh ABSOLUTE_WORK_DIRECTORY NEW_ABSOLUTE_OUTPUT_DIRECTORY [PARALLEL]' >&2
  exit 2
fi
[[ "$(uname -s)" == Darwin ]] || { echo 'A Mac with full Xcode is required.' >&2; exit 1; }
work="$1"
output="$2"
parallel="${3:-2}"
[[ "$work" == /* && "$output" == /* ]] || { echo 'Use absolute build and output paths.' >&2; exit 2; }
[[ "$work$output" != *[[:space:]]* ]] || { echo 'Use paths without whitespace for the upstream native builds.' >&2; exit 2; }
[[ "$parallel" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || { echo 'Parallel jobs must be 1 through 32.' >&2; exit 2; }
[[ ! -e "$output" && ! -L "$output" ]] || { echo 'Choose a new output folder; existing files are never replaced.' >&2; exit 2; }
for program in git cmake make perl gperf xcrun xcodebuild libtool python3; do
  command -v "$program" >/dev/null || { echo "Missing build tool: $program" >&2; exit 1; }
done
xcrun --sdk iphoneos --show-sdk-path >/dev/null
td_revision='d18edaa2992e9caf2968d44b5fb8bec52ebd1e66'
openssl_revision='938b2b47eb2a7c2d12fd0f23aa14b560249883ca'
mkdir -p "$work"
checkout_pinned() {
  local repository="$1" revision="$2" destination="$3"
  if [[ ! -e "$destination" ]]; then
    git clone --filter=blob:none --no-checkout "$repository" "$destination"
    git -C "$destination" fetch --depth 1 origin "$revision"
    git -C "$destination" checkout --detach "$revision"
  fi
  [[ "$(git -C "$destination" rev-parse HEAD)" == "$revision" ]] || { echo 'Dependency revision mismatch.' >&2; exit 1; }
  [[ ! -L "$destination" ]] || { echo 'Dependency checkouts must not be links.' >&2; exit 1; }
  [[ -z "$(git -C "$destination" status --porcelain --untracked-files=normal)" ]] || { echo 'Dependency has local changes; use a clean build folder.' >&2; exit 1; }
}
td_source="$work/tdlib-source"
openssl_source="$work/openssl-source"
checkout_pinned 'https://github.com/tdlib/td.git' "$td_revision" "$td_source"
checkout_pinned 'https://github.com/openssl/openssl.git' "$openssl_revision" "$openssl_source"

# Native build/install caches are isolated per run so a previous architecture,
# SDK or dependency cannot leave stale headers or archives in this payload.
build_root="$(mktemp -d "$work/.tdlib-build-XXXXXXXX")"
# Official TDLib cross-compilation requires generated source files from a host
# build before entering its iOS toolchain. No host OpenSSL is needed for this.
cmake -S "$td_source" -B "$build_root/tdlib-host-generator" -DTD_GENERATE_SOURCE_FILES=ON -DTD_GIT_COMMIT_HASH="$td_revision" -DBUILD_TESTING=OFF
cmake --build "$build_root/tdlib-host-generator" --parallel "$parallel"

xcframework_arguments=()
for variant in device simulator; do
  if [[ "$variant" == device ]]; then
    ssl_target='ios64-xcrun'
    platform='OS'
    sdk='iphoneos'
    minimum_flag='-mios-version-min=17.0'
  else
    ssl_target='iossimulator-arm64-xcrun'
    platform='SIMULATOR'
    sdk='iphonesimulator'
    minimum_flag='-mios-simulator-version-min=17.0'
  fi
  ssl_build="$build_root/openssl-$variant"
  ssl_install="$build_root/openssl-install-$variant"
  mkdir -p "$ssl_build"
  (
    cd "$ssl_build"
    "$openssl_source/Configure" "$ssl_target" no-shared no-tests no-module \
      --prefix="$ssl_install" --libdir=lib "$minimum_flag"
    make -j"$parallel"
    make install_sw
  )
  install="$build_root/tdlib-install-$variant"
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  cmake -S "$td_source" -B "$build_root/tdlib-build-$variant" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$install" -DTD_GIT_COMMIT_HASH="$td_revision" \
    -DCMAKE_TOOLCHAIN_FILE="$td_source/CMake/iOS.cmake" \
    -DIOS_PLATFORM="$platform" -DIOS_ARCH=arm64 -DIOS_DEPLOYMENT_TARGET=17.0 \
    -DTD_INSTALL_STATIC_LIBRARIES=ON -DTD_INSTALL_SHARED_LIBRARIES=OFF -DBUILD_TESTING=OFF \
    -DCMAKE_DISABLE_FIND_PACKAGE_Crc32c=TRUE -DTD_WITH_ABSEIL=OFF \
    -DOPENSSL_FOUND=ON -DOPENSSL_INCLUDE_DIR="$ssl_install/include" \
    -DOPENSSL_CRYPTO_LIBRARY="$ssl_install/lib/libcrypto.a" \
    -DOPENSSL_SSL_LIBRARY="$ssl_install/lib/libssl.a" \
    "-DOPENSSL_LIBRARIES=$ssl_install/lib/libcrypto.a;$ssl_install/lib/libssl.a" \
    -DZLIB_INCLUDE_DIR="$sdk_path/usr/include" -DZLIB_LIBRARY="$sdk_path/usr/lib/libz.tbd"
  cmake --build "$build_root/tdlib-build-$variant" --target install --parallel "$parallel"
  # tdjson_static.a alone is not standalone: its upstream private/static
  # dependency archives and the pinned OpenSSL archives must also be linked.
  combined="$build_root/libTDJson-$variant.a"
  archives=("$install"/lib/*.a)
  [[ -f "${archives[0]}" ]] || { echo 'TDLib produced no static archives.' >&2; exit 1; }
  ZERO_AR_DATE=1 libtool -static -o "$combined" "${archives[@]}" \
    "$ssl_install/lib/libssl.a" "$ssl_install/lib/libcrypto.a"
  xcrun lipo -verify_arch arm64 "$combined"
  headers="$build_root/headers-$variant"
  cp -R "$install/include" "$headers"
  # SwiftPM requires a Clang module for a static-library binary target.
  cat > "$headers/module.modulemap" <<'MODULE'
module TDJson [system] {
  header "td/telegram/td_json_client.h"
  export *
}
MODULE
  xcframework_arguments+=(-library "$combined" -headers "$headers")
done

mkdir -p "$output"
xcodebuild -create-xcframework "${xcframework_arguments[@]}" -output "$output/TDJson.xcframework"
cp "$td_source/LICENSE_1_0.txt" "$output/TDLib-LICENSE.txt"
cp "$openssl_source/LICENSE.txt" "$output/OpenSSL-LICENSE.txt"
python3 - "$output" "$td_revision" "$openssl_revision" <<'PY'
import hashlib,json,pathlib,sys
root=pathlib.Path(sys.argv[1]);files=[]
for f in sorted(root.rglob('*')):
    if f.is_file():
        digest=hashlib.sha256()
        with f.open('rb') as source:
            for chunk in iter(lambda: source.read(1024*1024), b''):
                digest.update(chunk)
        files.append({'path':f.relative_to(root).as_posix(),'bytes':f.stat().st_size,'sha256':digest.hexdigest()})
receipt={'schemaVersion':1,'tdlibVersion':'1.8.71','tdlibRevision':sys.argv[2],
    'opensslVersion':'3.5.10 LTS','opensslRevision':sys.argv[3],
    'architectures':['iOS arm64','iOS Simulator arm64'],'minimumOS':'17.0',
    'nativeBuildExecuted':True,'files':files}
(root/'Build Receipt.json').write_text(json.dumps(receipt,indent=2)+'\n')
PY
echo 'TDLib static XCFramework built. Link it with the documented retained/exported C symbols and system libraries.'
