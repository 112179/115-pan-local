#!/bin/sh
# 在 oracle 上用 Swift 编译器跑播放列表 / 自动下一集的纯逻辑测试
# （不联网、不涉及凭据、不编译 App 目标；PlaybackPlaylist.swift 里的 SwiftUI 控件被
#  `#if canImport(SwiftUI)` 包住，Linux 上自动排除）
set -e
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SWIFTC="${ORACLE_SWIFTC:-~/swift/usr/bin/swiftc}"
HOST="${ORACLE_HOST:-oracle}"
REMOTE_DIR="/tmp/115-playlist-logic"

ssh "$HOST" "rm -rf $REMOTE_DIR && mkdir -p $REMOTE_DIR"
scp -q "$REPO/Sources/PlaybackPlaylist.swift" \
       "$REPO/Sources/DirectoryCache.swift" \
       "$REPO/Tests/playlist_logic/main.swift" \
       "$HOST:$REMOTE_DIR/"
ssh "$HOST" "cd $REMOTE_DIR && $SWIFTC -swift-version 5 -Onone -o playlist_logic_tests main.swift PlaybackPlaylist.swift DirectoryCache.swift && ./playlist_logic_tests"
