#!/bin/bash
# Private build cache only. No global installs or external runtime dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .rdp/{src,tools}
root="$PWD/.rdp"
fetch() {
  local url=$1 name=$2 digest=$3 folder=$4
  if [[ ! -f "$root/$name" ]]; then
    curl -fsSL --retry 3 "$url" -o "$root/$name.part"
    mv "$root/$name.part" "$root/$name"
  fi
  echo "$digest  $root/$name" | shasum -a 256 --check
  if [[ ! -d "$root/src/$folder" ]]; then
    tar -xzf "$root/$name" -C "$root/src"
  fi
}
fetch https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz openssl.tar.gz \
  809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03 openssl-3.5.10
fetch https://codeload.github.com/FreeRDP/FreeRDP/tar.gz/refs/tags/3.35.0 freerdp.tar.gz \
  9434c15d96864f2e5693750bf87093c1fba29f89476d4bb61a5702d5955938f8 FreeRDP-3.35.0
cmake="$root/tools/cmake/data/bin/cmake"
if [[ ! -x "$cmake" ]]; then
  python3 -m pip install --disable-pip-version-check --target "$root/tools" 'cmake==3.31.6'
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
for arch in arm64 x86_64; do
  prefix="$root/$arch"
  if [[ ! -s "$prefix/lib/libssl.a" || ! -f "$prefix/include/openssl/ssl.h" ]]; then
    mkdir -p "$root/build-ssl-$arch"
    (cd "$root/build-ssl-$arch" &&
      perl ../src/openssl-3.5.10/Configure "darwin64-$arch-cc" --prefix="$prefix" --libdir=lib \
        no-shared no-tests no-apps no-docs no-module no-engine no-dso &&
      make -j8 build_libs &&
      make install_dev
    ) > "$root/ssl-$arch.log" 2>&1 || { tail -40 "$root/ssl-$arch.log"; exit 1; }
  fi
  if [[ ! -s "$prefix/lib/libfreerdp-client3.a" || ! -f "$prefix/display-control-no-json-v2" || ! -f "$prefix/include/freerdp3/freerdp/settings_keys.h" ]]; then
    # Disable JSON detection to keep Homebrew libraries out of both slices.
    # Only the dynamic channel transport, remote graphics, and display control.
    channels=()
    for config in "$root"/src/FreeRDP-3.35.0/channels/*/ChannelOptions.cmake; do
      name=$(basename "$(dirname "$config")" | tr '[:lower:]' '[:upper:]')
      case "$name" in
        DRDYNVC|RDPGFX|DISP) channels+=("-DCHANNEL_$name=ON") ;;
        *) channels+=("-DCHANNEL_$name=OFF") ;;
      esac
    done
    (cd "$root" &&
      "$cmake" -S src/FreeRDP-3.35.0 -B "build-rdp-$arch" \
       -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_INSTALL_PREFIX="$prefix" \
       -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=ON -DOPENSSL_INCLUDE_DIR="$prefix/include" -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.a" -DOPENSSL_SSL_LIBRARY="$prefix/lib/libssl.a" \
       -DBUILD_SHARED_LIBS=OFF -DWITH_CLIENT=OFF -DWITH_CLIENT_COMMON=ON -DWITH_SERVER=OFF -DWITH_CHANNELS=ON -DWITH_CLIENT_CHANNELS=ON -DWITH_SERVER_CHANNELS=OFF "${channels[@]}" -DWITH_SAMPLE=OFF -DWITH_MANPAGES=OFF \
       -DWITH_WINPR_TOOLS=OFF -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_OPENH264=OFF -DWITH_KRB5=OFF -DWITH_AAD=OFF -DWITH_X11=OFF -DWITH_MACAUDIO=OFF \
       -DWITH_SMARTCARD_EMULATE=OFF -DWITH_SMARTCARD_PCSC=OFF -DWITH_PKCS11=OFF -DWITH_CUPS=OFF -DWITH_ICU=OFF -DWITH_TIMEZONE_ICU=OFF -DWITH_JSON_DISABLED=ON -DWITH_PROXY=OFF -DWITH_DSP_FFMPEG=OFF &&
      "$cmake" --build "build-rdp-$arch" -j 7 --target install
    ) > "$root/$arch.log" 2>&1 || { tail -40 "$root/$arch.log"; exit 1; }
    touch "$prefix/display-control-no-json-v2"
  fi
  bash Scripts/link-rdp.sh "$arch"
done
xcrun lipo -create .rdp/{arm64,x86_64}/YCRemote -output .rdp/YCRemote
codesign --force --sign - .rdp/YCRemote
