#!/usr/bin/env python3
"""Work around a Swift 6.2 (Xcode 26.x) type-checker timeout in AetherEngine.

AetherEngine ships a Swift expression in PerFrameBenchmark.keyFramePacket that
Xcode 27's compiler handles but Xcode 26.6 gives up on ("unable to type-check
this expression in reasonable time").  The patch only rewrites that one
expression into an equivalent, explicitly typed form.
"""
import os
import traceback

REL = os.path.join(
    "Sources", "AetherEngine", "Diagnostics", "PerFrameBenchmark.swift"
)
DEFAULT = os.path.join(
    "build", "SourcePackages", "checkouts", "AetherEngine", REL
)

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


def find_targets():
    found = []
    if os.path.isfile(DEFAULT):
        found.append(DEFAULT)
    if found:
        return found
    # Fallback: walk only the package checkouts, not the whole workspace.
    for base in ("build/SourcePackages/checkouts", ".build/checkouts"):
        if not os.path.isdir(base):
            continue
        for dirpath, _dirnames, filenames in os.walk(base):
            if "PerFrameBenchmark.swift" in filenames and "AetherEngine" in dirpath:
                found.append(os.path.join(dirpath, "PerFrameBenchmark.swift"))
    return found


def main():
    print(f"patch_aether: cwd={os.getcwd()}")
    targets = find_targets()
    if not targets:
        print("patch_aether: target PerFrameBenchmark.swift not found, skipping")
        return 0
    for path in targets:
        try:
            os.chmod(path, 0o644)
        except OSError:
            pass
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
        if "out.append(contentsOf: nal)" in text and "let length = nal.count" in text:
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
    try:
        main()
    except Exception:
        traceback.print_exc()
        raise
