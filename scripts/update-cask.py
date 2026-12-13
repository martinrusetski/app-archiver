#!/usr/bin/env python3
"""Fills the cask template in Casks/ with a release's version and the DMG's checksum."""
import hashlib
import pathlib
import re
import sys

version, archive, destination = sys.argv[1:]
if not re.fullmatch(r'\d+\.\d+\.\d+', version):
    raise SystemExit('Expected a version such as 0.5.0')
root = pathlib.Path(__file__).resolve().parent.parent
text = (root / 'Casks/app-archiver.rb').read_text()
text = re.sub(r'  version ".*"', f'  version "{version}"', text, count=1)
checksum = hashlib.sha256(pathlib.Path(archive).read_bytes()).hexdigest()
text = re.sub(r'  sha256 ".*"', f'  sha256 "{checksum}"', text, count=1)
pathlib.Path(destination).parent.mkdir(parents=True, exist_ok=True)
pathlib.Path(destination).write_text(text)
