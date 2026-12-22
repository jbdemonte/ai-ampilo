#!/usr/bin/env python3
"""Reject local build paths and user-state files in a distributable app bundle."""

from pathlib import Path
import sys


def problems(bundle: Path) -> list[str]:
    forbidden_names = {"accounts.json", "settings.json", "cache.json", "auth.json", ".credentials.json", ".DS_Store"}
    local_prefixes = (b"/Users/", b"/private/var/folders/", b"/var/folders/", b"/home/")
    issues = []
    if not (bundle / "Contents/MacOS/AIUsage").is_file():
        return ["Not an AIUsage app bundle"]
    for file in sorted(bundle.rglob("*")):
        relative = file.relative_to(bundle)
        if file.is_symlink():
            issues.append(f"Unexpected symlink: {relative}")
            continue
        if not file.is_file():
            continue
        if (file.name in forbidden_names or file.name.endswith((".jsonl", ".owner.json", ".staged"))
                or not {"demo-data", "screenshots", "history", "statusline"}.isdisjoint(relative.parts)):
            issues.append(f"User-state or screenshot file: {relative}")
        if file.suffix == ".dSYM" or any(part.endswith(".dSYM") for part in relative.parts):
            issues.append(f"Debug symbols: {relative}")
        data = file.read_bytes()
        if any(prefix in data for prefix in local_prefixes):
            # Report only the bundle-relative filename, never the embedded path.
            issues.append(f"Local build path: {relative}")
    return issues


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: scripts/check-release.py /path/to/AIUsage.app")
    issues = problems(Path(sys.argv[1]))
    if issues:
        sys.exit("Release checks failed:\n" + "\n".join(issues))
    print("Release checks passed: no local home paths, user-state files, or debug bundles.")
