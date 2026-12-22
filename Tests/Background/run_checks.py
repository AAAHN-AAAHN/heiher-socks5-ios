#!/usr/bin/env python3
"""Run every host check of the Background feature."""
import argparse
from pathlib import Path
import subprocess
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--core', type=Path, required=True, help='prepared engine source')
parser.add_argument('--out', type=Path, required=True, help='folder for everything the checks write')
options = parser.parse_args()
HERE = Path(__file__).resolve().parent
failed = 0
for command in ([HERE / 'check_audio.py', '--out', options.out / 'audio'],
                [HERE / 'check_udp_echo.py', '--core', options.core, '--out', options.out / 'echo']):
    failed |= subprocess.run([sys.executable, *command]).returncode != 0
sys.exit(failed)
