#!/usr/bin/env python3
"""Preview or remove stale Xcode caches owned by this checkout."""
import argparse
import plistlib
import shutil
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KEEP = {"Debug", "Release", "DesktopGUIRegression", "Distribution", "Reports", "dmg-tools"}
CACHES = ("Build/Intermediates.noindex", "CompilationCache.noindex", "Index.noindex",
          "ModuleCache.noindex", "SDKExplicitPrecompiledModules", "SDKStatCaches.noindex")


def candidates(root, cutoff):
    build = root / ".build"
    if build.is_symlink() or not build.is_dir():
        return
    for folder in sorted(build.iterdir()):
        if folder.name in KEEP or folder.is_symlink() or not folder.is_dir():
            continue
        info = folder / "info.plist"
        if not info.is_file() or info.is_symlink() or info.stat().st_mtime >= cutoff:
            continue
        try:
            metadata = plistlib.loads(info.read_bytes())
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue
        if not isinstance(metadata, dict) or metadata.get("WorkspacePath") != str(root / "LEODeck.xcodeproj"):
            continue
        for name in CACHES:
            cache = folder / name
            if cache.is_dir() and cache.resolve() == cache and cache.stat().st_mtime < cutoff:
                yield cache


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--days", type=int, default=7, help="minimum idle days (default 7)")
    parser.add_argument("--apply", action="store_true", help="delete only the listed cache directories")
    args = parser.parse_args()
    if args.days < 1:
        parser.error("--days must be at least 1")
    cutoff = time.time() - args.days * 86400
    paths = list(candidates(ROOT, cutoff))
    if paths:
        subprocess.run(["du", "-chd", "0", *paths], check=True)
    print(f"{len(paths)} cache directories. " + ("Removing." if args.apply else "Dry run."))
    if args.apply:
        for cache in paths:
            if cache.resolve() == cache:
                shutil.rmtree(cache)


if __name__ == "__main__":
    main()
