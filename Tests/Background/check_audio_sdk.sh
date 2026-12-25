#!/bin/bash
# macOS only. Typechecks the audio and location code against the iOS SDK, which the host
# tests replace by doubles, and checks the bundled WAV with Apple's decoder. Plays nothing.
set -euo pipefail
cd "$(dirname "$0")/../.."
xcrun swiftc -typecheck -swift-version 5 -strict-concurrency=complete -warnings-as-errors \
  -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -target arm64-apple-ios17.2 \
  Socks5/BackgroundKeepAlive/{BackgroundKeepAlive,LoopAudioService,PlaybackProgressMonitor,RecoveryExecutionLease}.swift
echo "PASS: audio and location code against the iOS SDK"
xcrun swift Tests/Background/check_silence.swift Socks5/BackgroundKeepAlive/Silence.wav
