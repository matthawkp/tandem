#!/bin/zsh
# Builds build/airplaycheck, Tandem's AirPlay speaker on its own (universal, macOS 11+).
# Then run build/airplaycheck [name], here or copied to another Mac.
set -e
cd "${0:A:h}/.."
mkdir -p build
for arch in arm64 x86_64; do
  swiftc -O -target $arch-apple-macos11.0 Receiver/AirPlay/*.swift Tools/AirPlayCheck/main.swift -o build/airplaycheck-$arch
done
lipo -create build/airplaycheck-arm64 build/airplaycheck-x86_64 -output build/airplaycheck
rm build/airplaycheck-arm64 build/airplaycheck-x86_64
echo "Done: build/airplaycheck"
