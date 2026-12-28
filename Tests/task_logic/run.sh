#!/bin/sh
# 在 oracle 上用 Swift 编译器跑纯逻辑测试（不联网、不涉及凭据）
set -e
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
ssh oracle "rm -rf /tmp/115-task-logic && mkdir -p /tmp/115-task-logic"
scp "$REPO/Sources/RuntimeEnvironment.swift" "$REPO/Sources/TaskListModel.swift" "$REPO/Sources/TaskAlerts.swift" "$REPO/Tests/task_logic/main.swift" oracle:/tmp/115-task-logic/
ssh oracle "cd /tmp/115-task-logic && ~/swift/usr/bin/swiftc -O -o task_logic_tests main.swift RuntimeEnvironment.swift TaskListModel.swift TaskAlerts.swift && ./task_logic_tests"
