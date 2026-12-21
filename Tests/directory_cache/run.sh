#!/bin/sh
# 在 oracle 上用 Swift 编译器跑目录缓存 / 分页 / 排序的纯逻辑测试
# （不联网、不涉及凭据、不编译 App 目标）
set -e
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SWIFTC="${ORACLE_SWIFTC:-~/swift/usr/bin/swiftc}"
HOST="${ORACLE_HOST:-oracle}"
REMOTE_DIR="/tmp/115-directory-cache"

ssh "$HOST" "rm -rf $REMOTE_DIR && mkdir -p $REMOTE_DIR"
scp -q "$REPO/Sources/DirectoryCache.swift" "$REPO/Tests/directory_cache/main.swift" "$HOST:$REMOTE_DIR/"
ssh "$HOST" "cd $REMOTE_DIR && $SWIFTC -swift-version 5 -Onone -o directory_cache_tests main.swift DirectoryCache.swift && ./directory_cache_tests"
