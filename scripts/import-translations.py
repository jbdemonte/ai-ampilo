#!/usr/bin/env python3
"""Merge flat translation files into the String Catalog.

Usage: scripts/import-translations.py translations
Each <code>.json maps every French source key of the catalog to its translation.
"""
import json
from pathlib import Path
import sys

root = Path(__file__).resolve().parent.parent
catalog_path = root / "Sources/AIUsage/Resources/Localizable.xcstrings"
if len(sys.argv) != 2:
    sys.exit("Usage: scripts/import-translations.py <directory>")
raw = catalog_path.read_text()
catalog = json.loads(raw)
strings = catalog["strings"]
files = sorted(Path(sys.argv[1]).glob("*.json"))
if not files:
    sys.exit("No translation file found")
for file in files:
    language = file.stem
    if language == catalog["sourceLanguage"]:
        sys.exit(f"{file.name}: the source language is not imported")
    translations = json.loads(file.read_text())
    unknown = translations.keys() - strings.keys()
    missing = strings.keys() - translations.keys()
    if unknown or missing:
        sys.exit(f"{file.name}: unknown keys {sorted(unknown)!r}, missing keys {sorted(missing)!r}")
    for key, value in translations.items():
        if not isinstance(value, str) or not value.strip():
            sys.exit(f"{file.name}: empty translation for {key!r}")
        strings[key].setdefault("localizations", {})[language] = {"stringUnit": {"state": "translated", "value": value}}
catalog_path.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + ("\n" if raw.endswith("\n") else ""))
print(f"Imported {len(files)} languages: {', '.join(file.stem for file in files)}")
