#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./Scripts/build-rdp.sh
bash Scripts/link-rdp.sh "$(uname -m)" Tests/RDP/peer.c .rdp/peer
swift build --product Checks
umask 077
work=$(mktemp -d "$PWD/.rdp/loop.XXXXXX")
trap 'if [[ -n "${peer:-}" ]]; then kill "$peer" 2>/dev/null || true; fi; rm -rf "$work"' EXIT
openssl req -new -newkey rsa:2048 -nodes -x509 -days 1 -subj '/CN=localhost' \
  -keyout "$work/test.key" -out "$work/test.pem" 2>"$work/openssl.log"
# FreeRDP TestSAM.c public test1 fixture, never a macOS or Windows account.
echo 'test1:::1910bd9285a6b8c9344d9f5cc74e0878:::' > "$work/test.sam"
TEST_FINGERPRINT=$(openssl x509 -in "$work/test.pem" -noout -sha256 -fingerprint | cut -d= -f2)
export TEST_FINGERPRINT
for mode in reject bad success compat gfx scroll; do
  unset YC_GFX_TEST YC_SCROLL_TEST
  if [[ "$mode" == gfx ]]; then export YC_GFX_TEST=1; fi
  if [[ "$mode" == scroll ]]; then export YC_SCROLL_TEST=1; fi
  .rdp/peer "$work/test.key" "$work/test.pem" "$work/test.sam" >"$work/$mode.out" 2>"$work/$mode.log" &
  peer=$!
  for ((i=0;i<100;i++)); do
    if grep -q ready "$work/$mode.out"; then break; fi
    sleep .05
  done
  grep -q ready "$work/$mode.out"
  if [[ "$mode" == gfx ]]; then
    .build/debug/Checks --rdp-test success
    grep -q 'AVC420 advertised 1' "$work/gfx.out"
    grep -q 'GFX frame sent' "$work/gfx.out"
    echo "PASS: RDPGFX capability exchange, AVC420 offered and 4K graphics surface"
  else
    .build/debug/Checks --rdp-test "$mode"
  fi
  wait "$peer"
  peer=''
done
grep -q 'desktop 3840 x 2160' "$work/success.out"
grep -q 'mouse' "$work/success.out"
grep -q 'keyboard' "$work/success.out"
echo "PASS: RDP 4K pixels, mouse, keys, disconnect"
