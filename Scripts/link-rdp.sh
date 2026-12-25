#!/bin/bash
set -e
arch=$1
dir="$PWD/.rdp/$arch"
extra=()
if [[ "${2:-}" == Tests/RDP/peer.c ]]; then
  gfx="$PWD/.rdp/src/FreeRDP-3.35.0/channels/rdpgfx"
  extra=("-I$gfx" "$gfx/server/rdpgfx_main.c")
fi
xcrun clang -arch "$arch" -mmacosx-version-min=14.0 -O2 -fstack-protector-strong -I"$dir/include/freerdp3" -I"$dir/include/winpr3" -I"$dir/include" "${2:-RDP/client.c}" "${extra[@]}" -L"$dir/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -lssl -lcrypto -lz -liconv -framework CoreFoundation -framework Security -framework SystemConfiguration -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework PCSC -framework Foundation -Wl,-dead_strip -o "${3:-$dir/YCRemote}"
