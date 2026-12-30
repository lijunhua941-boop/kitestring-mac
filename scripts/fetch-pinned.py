#!/usr/bin/env python3
"""Fetch a public HTTPS build input, resume partial ranges, publish only after SHA-256 verification."""
import argparse
import concurrent.futures
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from urllib.parse import urlsplit

CURL = ['/usr/bin/curl','--http1.1','-sfL','--proto','=https','--proto-redir','=https',
        '--connect-timeout','20','--speed-limit','512','--speed-time','45']
BLOCK = 512 * 1024

def digest(path):
    h=hashlib.sha256()
    with path.open('rb') as f:
        for part in iter(lambda:f.read(1024*1024), b''):
            h.update(part)
    return h.hexdigest()

def get_range(url, part, start, end):
    total=end-start+1
    for attempt in range(5):
        have=part.stat().st_size if part.is_file() else 0
        if have==total:
            return
        if have>total:
            part.unlink()
            have=0
        chunk=part.with_suffix('.incoming')
        result=subprocess.run(CURL+['-r',f'{start+have}-{end}','-o',str(chunk),'-w','%{http_code}',url],capture_output=True)
        if result.stdout==b'206' and chunk.is_file() and chunk.stat().st_size<=total-have:
            with part.open('ab') as dst, chunk.open('rb') as src:
                shutil.copyfileobj(src,dst)
        if chunk.exists():
            chunk.unlink()
        if part.is_file() and part.stat().st_size==total:
            return
        if result.stdout==b'200':
            raise ValueError('no ranges')
        time.sleep(min(2**attempt,8))
    raise OSError('Download interrupted. Run the same command to resume.')

def fetch(url, dest, expected):
    parts=urlsplit(url)
    if parts.scheme!='https' or not parts.hostname or parts.username is not None or not re.fullmatch('[a-f0-9]{64}',expected):
        raise ValueError('Use a public HTTPS URL and a fixed SHA-256.')
    if dest.is_file() and digest(dest)==expected:
        return
    dest.parent.mkdir(parents=True,exist_ok=True)
    scratch=dest.parent/('.parts-'+expected)
    scratch.mkdir(exist_ok=True,mode=0o700)
    if scratch.is_symlink() or dest.is_symlink():
        raise ValueError('Refusing a symlinked download destination.')
    tmp=scratch/'joined'
    headers=subprocess.run(CURL+['--head','--max-time','45',url],capture_output=True).stdout.lower()
    last=headers.strip().split(b'\r\n\r\n')[-1]
    size=re.search(rb'content-length:\s*(\d+)',last)
    total=int(size.group(1)) if size else 0
    ranged=b'accept-ranges: bytes' in last and BLOCK<total<=512*1024*1024
    if ranged:
        tasks=[(url,scratch/str(i),i,min(i+BLOCK,total)-1) for i in range(0,total,BLOCK)]
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
                list(pool.map(lambda item:get_range(*item),tasks))
            with tmp.open('wb') as dst:
                for _,part,_,_ in tasks:
                    with part.open('rb') as src:
                        shutil.copyfileobj(src,dst)
        except ValueError:
            ranged=False
    if not ranged:
        subprocess.run(CURL+['--retry','4','--retry-all-errors','--retry-delay','2','-o',str(tmp),url],check=True)
    if digest(tmp)!=expected:
        shutil.rmtree(scratch)
        raise ValueError('SHA-256 mismatch. Build stopped. Partial download discarded.')
    os.replace(tmp,dest)
    shutil.rmtree(scratch)

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('url')
    p.add_argument('dest',type=Path)
    p.add_argument('sha256')
    args=p.parse_args()
    try:
        fetch(args.url,args.dest,args.sha256)
    except (ValueError,OSError,subprocess.CalledProcessError) as e:
        sys.exit(str(e) if not isinstance(e,subprocess.CalledProcessError) else 'Could not download build input. Please retry.')
