#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Regenerates Sources/WarpWire from Protos/warp_wire.proto. Needs `protoc` on PATH
# (brew install protobuf); the Swift plugins are built from this package's own dependencies.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product protoc-gen-swift >/dev/null
swift build -c release --product protoc-gen-grpc-swift-2 >/dev/null
BIN="$(swift build -c release --show-bin-path)"
protoc -I Protos \
  --plugin=protoc-gen-swift="$BIN/protoc-gen-swift" \
  --plugin=protoc-gen-grpc-swift="$BIN/protoc-gen-grpc-swift-2" \
  --swift_out=Sources/WarpWire --swift_opt=Visibility=Public \
  --grpc-swift_out=Sources/WarpWire --grpc-swift_opt=Visibility=Public,Client=true,Server=true \
  Protos/warp_wire.proto
echo "Generated:"; ls Sources/WarpWire
