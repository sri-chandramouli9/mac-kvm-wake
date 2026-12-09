#!/bin/zsh
# Builds build/kvm: a universal (arm64 + x86_64) binary for macOS 13+, ad-hoc signed.
# Needs the Xcode command line tools (xcode-select --install).
set -euo pipefail
cd "${0:A:h}"
mkdir -p build
for a in arm64 x86_64; do
  clang -O2 -Wall -Wextra -target $a-apple-macos13 -c src/kvmusb.c -o build/kvmusb-$a.o
  swiftc -O -target $a-apple-macos13 -import-objc-header src/shim.h src/main.swift build/kvmusb-$a.o \
    -framework IOKit -framework CoreFoundation -framework CoreGraphics -o build/kvm-$a
done
lipo -create build/kvm-arm64 build/kvm-x86_64 -output build/kvm
codesign -s - -f build/kvm 2>/dev/null
print "built build/kvm"
