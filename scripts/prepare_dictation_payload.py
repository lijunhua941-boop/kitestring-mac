#!/usr/bin/env python3
"""Remove installer-local metadata from a staged, standalone Python distribution."""
from pathlib import Path
import csv
import os
import sys


def prepare(root):
    root = root.resolve(strict=True)
    python = root / "python"
    site = python / "lib/python3.11/site-packages"
    bindir = python / "bin"
    if not (root / "bin/kite-dictation").is_file() or not (site / "sherpa_onnx").is_dir():
        raise ValueError("Expected a staged dictation runtime")
    for item in (python, bindir, site):
        if item.resolve(strict=True) != item:
            raise ValueError("Unexpected symlink in runtime layout")

    # pip's generated scripts carry the absolute interpreter path. The app imports
    # the packages with the bundled Python and never uses these command line tools.
    removed = {bindir / name for name in ("numpy-config", "f2py", "sherpa-onnx-cli")}
    # PEP 610 records from a local wheel install contain the absolute cache URL.
    removed.update(site.glob("*.dist-info/direct_url.json"))
    # Bytecode stores the source path even for a --no-compile installation when
    # verification imports modules. Never delete the only copy of a module.
    for path in python.rglob("*.pyc"):
        source = path.parent.parent / (path.name.split(".")[0] + ".py")
        if path.parent.name != "__pycache__" or not source.is_file():
            raise ValueError("Unexpected sourceless bytecode")
        removed.add(path)
    records = []
    for record in site.glob("*.dist-info/RECORD"):
        if record.resolve() != record:
            raise ValueError("Unexpected RECORD symlink")
        with record.open(newline="", encoding="utf-8") as stream:
            rows = list(csv.reader(stream))
        kept = [row for row in rows if Path(os.path.normpath(site / row[0])) not in removed]
        if rows != kept:
            records.append((record, kept))
    for path in removed:
        if path.parent.resolve() != path.parent:
            raise ValueError("Unexpected symlink in generated file path")
    for path in removed:
        path.unlink(missing_ok=True)
    for directory in python.rglob("__pycache__"):
        if not directory.is_symlink() and not any(directory.iterdir()):
            directory.rmdir()
    for record, rows in records:
        with record.open("w", newline="", encoding="utf-8") as stream:
            csv.writer(stream).writerows(rows)
    print("Prepared relocatable Python runtime")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: prepare_dictation_payload.py STAGED_RUNTIME")
    prepare(Path(sys.argv[1]))
