#!/usr/bin/env python3
"""Archive reviewable source files without build products or local session data."""
from pathlib import Path
import hashlib
import os
import zipfile

root = Path(__file__).resolve().parents[1]
destination = root / "dist" / "GitIdentityBridge-source.zip"
destination.parent.mkdir(exist_ok=True)
excluded = {".git", ".codex", ".agents", ".serena", ".build", ".swiftpm", "build", "dist", "xcuserdata", "__pycache__"}
with zipfile.ZipFile(destination, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    for directory, subdirectories, files in os.walk(root):
        subdirectories[:] = sorted(name for name in subdirectories if name not in excluded and not (Path(directory) / name).is_symlink())
        for name in sorted(files):
            source = Path(directory) / name
            if source.is_symlink() or name == ".DS_Store" or name.endswith((".log", ".xcuserstate")):
                continue
            archive.write(source, "GitIdentityBridge-source/" + str(source.relative_to(root)))
checksums = root / "dist" / "SHA256SUMS.txt"
archives = [root / "dist" / "GitIdentityBridge-arm64.zip", destination]
checksums.write_text(
    "".join(
        f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
        for path in archives if path.is_file()
    ),
    encoding="utf-8",
)
print(destination)
print(checksums)
