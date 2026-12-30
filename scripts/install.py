#!/usr/bin/env python3
"""Install only the selected user-level commands or skills. No sudo, network or login items."""
import argparse
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
HOME = Path.home()
BIN = HOME / '.local/bin'
TARGETS = {'claude': HOME / '.claude/skills', 'codex': HOME / '.agents/skills'}
BOX = ROOT / 'tools/toolbox'

def entries(args):
    if args.tools:
        for name in ['kite', 'macrelay', 'agentlink', 'kite-tools']:
            yield BIN / name, BOX / 'kite'
        for name in ['agentlink-claude', 'claude-rc']:
            yield BIN / name, BOX / name
    if args.browser:
        for name in ['localpass', 'xread']:
            yield BIN / name, BOX / 'kite'
    if args.apple:
        yield BIN / 'apple-release', ROOT / 'tools/apple-release/apple-release'
    if args.machome:
        yield BIN / 'machome', Path(args.machome).expanduser().absolute() / 'Contents/MacOS/HomeBridge'
    for key in TARGETS:
        if args.client == key or args.client == 'both':
            yield TARGETS[key] / 'kitestring', ROOT / 'skills/kitestring'

def plan(items, remove):
    changes = []
    for dest, source in items:
        if dest.is_symlink() and os.readlink(dest) == str(source):
            if remove:
                changes.append((dest,source))
            continue
        if dest.is_symlink() or dest.exists():
            raise RuntimeError('Existing entry left untouched: ' + str(dest))
        if remove:
            continue
        if not ((source.is_file() and os.access(source, os.X_OK)) or
                (source.is_dir() and (source / 'SKILL.md').is_file())):
            raise RuntimeError('Missing executable or skill: ' + source.name)
        changes.append((dest,source))
    return changes

def apply(changes, args):
    added = []
    try:
        for dest, source in changes:
            print('unlink' if args.remove else 'link', dest.relative_to(HOME))
            if args.dry_run:
                continue
            if args.remove:
                if not dest.is_symlink() or os.readlink(dest) != str(source):
                    raise RuntimeError('Entry changed, stopping.')
                dest.unlink()
            else:
                dest.parent.mkdir(parents=True,exist_ok=True)
                dest.symlink_to(source, target_is_directory=source.is_dir())
                added.append((dest,source))
    except BaseException:
        for dest, source in reversed(added):
            if dest.is_symlink() and os.readlink(dest) == str(source):
                dest.unlink()
        raise

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--tools', action='store_true', help='kite, macrelay, agentlink, kite-tools and Claude launchers')
    p.add_argument('--client', choices=['claude','codex','both'], help='install a local Kitestring skill')
    p.add_argument('--machome', metavar='APP', help='path to the Mac Home.app you built and installed')
    p.add_argument('--apple',action='store_true',help='opt-in Xcode archive/export helper')
    p.add_argument('--browser',action='store_true',help='HTTPS link launchers only')
    p.add_argument('--remove',action='store_true',help='remove only matching links from this checkout')
    p.add_argument('--dry-run',action='store_true',help='show intended changes without writing')
    args = p.parse_args()
    items = list(entries(args))
    if not items:
        p.print_help()
        return
    changes = plan(items, args.remove)
    apply(changes,args)
    if not changes:
        print('Already configured as requested.')
    elif not args.remove and not args.dry_run:
        print('Keep this directory in place. Start a new agent session after installing skills.')
        if any(d.parent == BIN for d, _ in items) and str(BIN) not in os.getenv('PATH','').split(':'):
            print('For this shell: export PATH="$HOME/.local/bin:$PATH"')

if __name__ == '__main__':
    try:
        main()
    except (OSError,RuntimeError) as err:
        sys.exit(str(err))
