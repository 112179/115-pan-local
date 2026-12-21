#!/usr/bin/env python3
"""在 oracle 主机（自带 Swift 工具链）上跑云下载提交逻辑的合成测试。

不编译 App 目标、不发任何网络请求：
  1. 从 Sources/AddTaskView.swift 里抽出 DownloadLinkNormalizer 源文本（原样，不改一个字符）；
  2. 和 Sources/DownloadSubmission.swift、ci/tests/download_submission/DownloadSubmissionOracleTests.swift
     （里面有 DirectTask / API115Error 的最小替身 + 合成用例）一起拷到 oracle 的 ~/dd_tests/；
  3. 先 swiftc -frontend -parse 检查语法（含 Sources/AddTaskView.swift 本身），
     再编译运行测试二进制。

用法：python3 ci/tests/download_submission/run_oracle_tests.py
环境变量 ORACLE_HOST 可覆盖主机名（默认 oracle），ORACLE_SWIFTC 可覆盖 swiftc 路径。
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
HOST = os.environ.get("ORACLE_HOST", "oracle")
SWIFTC = os.environ.get("ORACLE_SWIFTC", "~/swift/usr/bin/swiftc")
REMOTE_DIR = "~/dd_tests"

NORMALIZER_START = "enum DownloadLinkNormalizer {"
NORMALIZER_END = "\nstruct FavoriteFolder"


def run(cmd, **kw):
    print("+", cmd if isinstance(cmd, str) else " ".join(cmd))
    proc = subprocess.run(cmd, shell=isinstance(cmd, str), text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kw)
    sys.stdout.write(proc.stdout or "")
    return proc.returncode, proc.stdout or ""


def extract_normalizer() -> str:
    src = open(os.path.join(REPO, "Sources", "AddTaskView.swift"), encoding="utf-8").read()
    start = src.index(NORMALIZER_START)
    end = src.index(NORMALIZER_END, start)
    block = src[start:end]
    # 简单校验：大括号配平
    if block.count("{") != block.count("}"):
        raise SystemExit("DownloadLinkNormalizer 抽取后大括号不配平，请检查 Sources/AddTaskView.swift")
    return block


def main() -> int:
    stage = tempfile.mkdtemp(prefix="dd_tests_")
    try:
        with open(os.path.join(REPO, "Sources", "DownloadSubmission.swift"), encoding="utf-8") as f:
            submission = f.read()
        with open(os.path.join(stage, "DownloadSubmission.swift"), "w", encoding="utf-8") as f:
            f.write(submission)
        with open(os.path.join(stage, "OracleNormalizer.swift"), "w", encoding="utf-8") as f:
            f.write("import Foundation\n// 自动从 Sources/AddTaskView.swift 抽出（AddTaskView 里靠 SwiftUI 间接拿到 Foundation），请勿手改\n" + extract_normalizer() + "\n")
        shutil.copy(os.path.join(os.path.dirname(__file__), "DownloadSubmissionOracleTests.swift"),
                    os.path.join(stage, "OracleTests.swift"))
        shutil.copy(os.path.join(REPO, "Sources", "AddTaskView.swift"),
                    os.path.join(stage, "AddTaskView.swift"))

        run(["ssh", "-o", "BatchMode=yes", HOST, f"mkdir -p {REMOTE_DIR}"])
        for name in ("DownloadSubmission.swift", "OracleNormalizer.swift", "OracleTests.swift", "AddTaskView.swift"):
            code, _ = run(["scp", "-q", os.path.join(stage, name), f"{HOST}:{REMOTE_DIR}/{name}"])
            if code != 0:
                print(f"scp {name} 失败")
                return code

        # 1) 纯语法检查（SwiftUI 视图也能 parse，不需要 SDK）
        code, _ = run(["ssh", "-o", "BatchMode=yes", HOST,
                       f"{SWIFTC} -frontend -parse {REMOTE_DIR}/AddTaskView.swift {REMOTE_DIR}/DownloadSubmission.swift"])
        if code != 0:
            print("swiftc -frontend -parse 失败")
            return code

        # 2) 合成测试：编译 + 运行
        code, _ = run(["ssh", "-o", "BatchMode=yes", HOST,
                       f"cd {REMOTE_DIR} && {SWIFTC} -swift-version 5 -Onone "
                       f"-o dd_tests_bin DownloadSubmission.swift OracleNormalizer.swift OracleTests.swift"])
        if code != 0:
            print("swiftc 编译测试失败")
            return code
        code, out = run(["ssh", "-o", "BatchMode=yes", HOST, f"cd {REMOTE_DIR} && ./dd_tests_bin"])
        return code
    finally:
        shutil.rmtree(stage, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
