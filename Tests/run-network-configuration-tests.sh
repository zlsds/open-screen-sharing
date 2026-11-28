#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
swift_test_developer="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
swift_test_output="$(mktemp -d)"
trap 'rm -rf "$swift_test_output"' EXIT

bundle="$swift_test_output/NetworkConfigurationTests.xctest"
mkdir -p "$bundle/Contents/MacOS"
xcrun --sdk macosx swiftc -swift-version 6 -emit-library -module-name NetworkConfigurationTests \
    -F "$swift_test_developer/Library/Frameworks" -I "$swift_test_developer/usr/lib" -L "$swift_test_developer/usr/lib" \
    OpenScreenSharing/Model/ComputerAddress.swift OpenScreenSharing/Model/NetworkConfiguration.swift \
    Tests/NetworkConfigurationTests.swift -o "$bundle/Contents/MacOS/NetworkConfigurationTests"
xcrun xctest "$bundle"
