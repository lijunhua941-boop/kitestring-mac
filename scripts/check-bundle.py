#!/usr/bin/env python3
"""Block local state and private build paths in distributions."""
from pathlib import Path
import re
import sys
root = Path(sys.argv[1]).resolve(strict=True)
bad = 0
for path in root.rglob('*'):
    if path.is_symlink():
        try:
            path.resolve(strict=True).relative_to(root)
        except (ValueError, RuntimeError, OSError):
            bad += 1
        continue
    if not path.is_file():
        continue
    if path.suffix.lower() in ('.p8', '.key', '.p12', '.sqlite', '.sqlite3', '.db', '.log', '.pyc', '.pyo') or path.name in ('direct_url.json', 'config.json', 'machines.json', 'aliases.json', '.env', 'state.json'):
        bad += 1
        continue
    if path.name in ('dictate.mjs', 'server.py', 'Kitestring', 'vibe-host', 'HomeBridge', 'MacHome', 'DictationMenu', 'whisper-server', 'kite-dictation'):
        data = path.read_bytes()
        if re.search(rb'/Users/(?!demo/)\w[\w.\-]*/|-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----', data):
            bad += 1
if bad:
    sys.exit(f'Bundle check failed in {bad} file(s). Inspect your local build before sharing.')
print('Bundle check passed')
