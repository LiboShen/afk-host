#!/bin/bash
# Builds/runs the permission-free native SCK capture tests against the pinned SDK.
set -euo pipefail
macos_dir="$(cd "$(dirname "$0")/.." && pwd)"
frameworks="$macos_dir/Pods/WebRTC-SDK/WebRTC.xcframework/macos-arm64_x86_64"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/afk-capture-tests.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT
extra_flags=(-g -fno-omit-frame-pointer)
if [[ -n "${AFK_CAPTURE_SANITIZER:-}" ]]; then
  extra_flags+=("-fsanitize=$AFK_CAPTURE_SANITIZER")
fi
# Runtime-swizzle C callbacks retain their existing unannotated nullability.
xcrun clang -fobjc-arc -fmodules -Wall -Wextra -Wno-unused-parameter \
  -Wno-nullability-completeness "${extra_flags[@]}" \
  -mmacosx-version-min=13.0 -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
  -F "$frameworks" -framework WebRTC -framework Cocoa -framework ScreenCaptureKit \
  -framework CoreMedia -framework CoreVideo -framework AudioToolbox -framework IOKit \
  -Wl,-rpath,"$frameworks" \
  "$macos_dir/RunnerTests/ScreenCaptureCadenceTests.m" \
  "$macos_dir/Runner/SystemAudioDevice.m" -o "$build_dir/capture-tests"
"$build_dir/capture-tests"
