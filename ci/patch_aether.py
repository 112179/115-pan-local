#!/usr/bin/env python3
"""Work around a Swift 6.2 (Xcode 26.x) type-checker timeout in AetherEngine.

AetherEngine ships a Swift expression in PerFrameBenchmark.keyFramePacket that
Xcode 27's compiler handles but Xcode 26.6 gives up on ("unable to type-check
this expression in reasonable time").  The patch only rewrites that one
expression into an equivalent, explicitly typed form.
"""
import glob
import sys

PATTERN = "checkouts/AetherEngine/Sources/AetherEngine/Diagnostics/PerFrameBenchmark.swift"

OLD = """        return nals.flatMap { nal in
            [UInt8(nal.count >> 24 & 0xFF), UInt8(nal.count >> 16 & 0xFF), UInt8(nal.count >> 8 & 0xFF),
             UInt8(nal.count & 0xFF)] + nal
        }"""

NEW = """        return nals.flatMap { (nal: [UInt8]) -> [UInt8] in
            let length = nal.count
            var out: [UInt8] = [
                UInt8((length >> 24) & 0xFF), UInt8((length >> 16) & 0xFF),
                UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)
            ]
            out.append(contentsOf: nal)
            return out
        }"""


def main() -> int:
    files = glob.glob(f"**/{PATTERN}", recursive=True)
    if not files:
        print("patch_aether: PerFrameBenchmark.swift not found, skipping")
        return 0
    for path in files:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
        if "let out: [UInt8] = [" in text and "out.append(contentsOf: nal)" in text:
            print(f"patch_aether: already patched {path}")
            continue
        if OLD not in text:
            print(f"patch_aether: WARNING pattern not found in {path}")
            continue
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text.replace(OLD, NEW, 1))
        print(f"patch_aether: patched {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
